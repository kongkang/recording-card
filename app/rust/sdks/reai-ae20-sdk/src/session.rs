//! 公模 `0xAE20` 录音卡 BLE GATT 会话实现（`RecorderSdkDriver` / `RecorderDevice`）。

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use btleplug::api::{CharPropFlags, Characteristic, Peripheral as _, WriteType};
use btleplug::platform::Peripheral;
use chrono::Local;
use futures::StreamExt;
use reai_ext_sdk::audio::{
    ogg_opus_to_wav_16k_mono, raw_opus_packets_to_wav_16k_mono, wav_to_16k_mono, OpusLiveDecoder,
};
use reai_ext_sdk::{
    RecorderDevice, RecorderSdkDriver, SdkAudioChunk, SdkBattery, SdkCapabilities, SdkDeviceEvent,
    SdkError, SdkFileEntry, SdkRecordStatus, SdkSavedFile, SdkSnapshot, SdkStorage,
};
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc, oneshot, Mutex as AsyncMutex};
use uuid::Uuid;

use crate::protocol::{
    candidate_download_names, encode_ack_frame, encode_cmd_frame, encode_delete_one_params,
    encode_download_request_frame, encode_sync_time_params, matches_ae20_advertisement,
    parse_file_list_payload, parse_timestamp_from_filename, split_raw_opus_frames, Ae20FileEntry,
    Frame, FrameAssembler, AUDIO_DATA, AUDIO_START, AUDIO_STATE_EVT, AUDIO_STOP,
    CHAR_KEY_NOTIFY_UUID, CHAR_NOTIFY_UUID, CHAR_WRITE_UUID, CTRL_BATTERY_RSP, CTRL_CAPACITY_RSP,
    CTRL_GET_BATTERY, CTRL_GET_CAPACITY, CTRL_GET_MAC, CTRL_GET_VERSION, CTRL_MAC_RSP,
    CTRL_SYNC_TIME, CTRL_VERSION_RSP, FILE_DELETE_ONE_REQ, FILE_DELETE_ONE_RSP,
    FILE_DOWNLOAD_ABORT, FILE_DOWNLOAD_ALL_END, FILE_DOWNLOAD_DATA, FILE_DOWNLOAD_END,
    FILE_DOWNLOAD_START, FILE_LIST_DONE, FILE_LIST_REQ, FILE_LIST_RSP, KEY_EVT_PAUSE,
    KEY_EVT_RESUME, KEY_EVT_START, KEY_EVT_STOP, KEY_GET_REC_STATE, KEY_REC_STATE_RSP, TYPE_AUDIO,
    TYPE_CTRL, TYPE_FILE, TYPE_KEY_OR_ACK,
};

const CMD_TIMEOUT: Duration = Duration::from_secs(6);
const LIST_IDLE_TIMEOUT: Duration = Duration::from_millis(1200);
const DOWNLOAD_IDLE_TIMEOUT: Duration = Duration::from_secs(12);

pub struct Ae20SdkDriver;

fn capabilities() -> SdkCapabilities {
    SdkCapabilities {
        device_kind: "ae20_card",
        display_model: "公模录音卡",
        realtime_audio: true,
        has_onboard_storage: true,
        has_file_sync: true,
        has_wifi_config: false,
        has_camera_media: false,
        has_physical_record_toggle: true,
        has_remote_record_control: true,
        has_voice_key: false,
        has_mark_button: false,
        has_configurable_buttons: false,
        ota_mode: "none",
    }
}

#[async_trait]
impl RecorderSdkDriver for Ae20SdkDriver {
    fn device_kind(&self) -> &'static str {
        "ae20_card"
    }

    fn display_model(&self) -> &'static str {
        "公模录音卡"
    }

    fn default_capabilities(&self) -> SdkCapabilities {
        capabilities()
    }

    fn matches_advertisement(
        &self,
        local_name: Option<&str>,
        services: &[Uuid],
        manufacturer_data: &HashMap<u16, Vec<u8>>,
    ) -> bool {
        matches_ae20_advertisement(local_name, services, manufacturer_data)
    }

    fn fallback_ble_name(&self, peripheral_id: &str) -> String {
        let compact: String = peripheral_id
            .chars()
            .filter(|c| c.is_ascii_alphanumeric())
            .rev()
            .take(4)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .collect();
        let suffix = if compact.is_empty() {
            "0000".to_string()
        } else {
            compact.to_ascii_uppercase()
        };
        format!("CB08-{suffix}")
    }

    async fn connect(
        &self,
        peripheral: Peripheral,
        ble_name: String,
    ) -> Result<Arc<dyn RecorderDevice>, SdkError> {
        if !peripheral
            .is_connected()
            .await
            .map_err(|e| SdkError::Ble(format!("检查公模录音卡连接失败: {e}")))?
        {
            match tokio::time::timeout(Duration::from_secs(18), peripheral.connect()).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => return Err(SdkError::Ble(format!("连接公模录音卡失败: {e}"))),
                Err(_) => {
                    let _ =
                        tokio::time::timeout(Duration::from_secs(2), peripheral.disconnect()).await;
                    return Err(SdkError::Timeout("公模录音卡蓝牙建连超时".into()));
                }
            }
        }

        let opened = async {
            tokio::time::timeout(Duration::from_secs(15), peripheral.discover_services())
                .await
                .map_err(|_| SdkError::Timeout("发现公模录音卡 GATT 服务超时".into()))?
                .map_err(|e| SdkError::Ble(format!("发现 GATT 服务失败: {e}")))?;

            let chars = peripheral.characteristics();
            let write_char = chars
                .iter()
                .find(|c| c.uuid == CHAR_WRITE_UUID)
                .cloned()
                .ok_or_else(|| SdkError::Protocol("公模录音卡缺少写特征 0xAE21".into()))?;
            let notify_char = chars
                .iter()
                .find(|c| c.uuid == CHAR_NOTIFY_UUID)
                .cloned()
                .ok_or_else(|| SdkError::Protocol("公模录音卡缺少通知特征 0xAE22".into()))?;
            let key_char = chars
                .iter()
                .find(|c| c.uuid == CHAR_KEY_NOTIFY_UUID)
                .cloned();

            peripheral
                .subscribe(&notify_char)
                .await
                .map_err(|e| SdkError::Ble(format!("订阅 0xAE22 失败: {e}")))?;
            if let Some(ref kc) = key_char {
                let _ = peripheral.subscribe(kc).await;
            }
            let stream = peripheral
                .notifications()
                .await
                .map_err(|e| SdkError::Ble(format!("打开通知流失败: {e}")))?;
            Ok::<_, SdkError>((write_char, notify_char, key_char, stream))
        }
        .await;

        let (write_char, notify_char, key_char, stream) = match opened {
            Ok(v) => v,
            Err(err) => {
                let _ = tokio::time::timeout(Duration::from_secs(2), peripheral.disconnect()).await;
                return Err(err);
            }
        };

        let write_type = if write_char
            .properties
            .contains(CharPropFlags::WRITE_WITHOUT_RESPONSE)
        {
            WriteType::WithoutResponse
        } else {
            WriteType::WithResponse
        };

        let (events_tx, _) = broadcast::channel(64);
        let (audio_tx, _) = broadcast::channel(128);
        let pending_cmd: Arc<Mutex<Option<((u8, u8), oneshot::Sender<Frame>)>>> =
            Arc::new(Mutex::new(None));
        let list_tx: Arc<Mutex<Option<mpsc::UnboundedSender<Frame>>>> = Arc::new(Mutex::new(None));
        let dl_tx: Arc<Mutex<Option<mpsc::UnboundedSender<Frame>>>> = Arc::new(Mutex::new(None));
        let recording = Arc::new(AtomicBool::new(false));
        let realtime_enabled = Arc::new(AtomicBool::new(false));

        let pump_peripheral = peripheral.clone();
        let pump_write = write_char.clone();
        let pump_events = events_tx.clone();
        let pump_audio = audio_tx.clone();
        let pump_pending = pending_cmd.clone();
        let pump_list = list_tx.clone();
        let pump_dl = dl_tx.clone();
        let pump_recording = recording.clone();
        let pump_realtime = realtime_enabled.clone();

        let pump_task = tokio::spawn(async move {
            let mut stream = stream;
            let mut asm_ae22 = FrameAssembler::new();
            let mut asm_ae23 = FrameAssembler::new();
            let mut opus_dec = OpusLiveDecoder::new_16k_mono().ok();

            while let Some(notif) = stream.next().await {
                let frames = if notif.uuid == CHAR_NOTIFY_UUID {
                    asm_ae22.feed(&notif.value)
                } else if notif.uuid == CHAR_KEY_NOTIFY_UUID {
                    asm_ae23.feed(&notif.value)
                } else {
                    continue;
                };

                for frame in frames {
                    if !frame.is_ack() {
                        let ack = encode_ack_frame(frame.seq);
                        let _ = pump_peripheral.write(&pump_write, &ack, write_type).await;
                    } else {
                        continue;
                    }

                    // 实时音频帧（TYPE=1 CMD=1）
                    if frame.data_type == TYPE_AUDIO && frame.cmd == Some(AUDIO_DATA) {
                        if pump_realtime.load(Ordering::Relaxed)
                            || pump_recording.load(Ordering::Relaxed)
                        {
                            if let Some(dec) = opus_dec.as_mut() {
                                let mut pcm_all = Vec::new();
                                for pkt in split_raw_opus_frames(&frame.params) {
                                    if let Ok(samples) = dec.decode_packet(pkt) {
                                        pcm_all.extend_from_slice(&samples);
                                    }
                                }
                                if !pcm_all.is_empty() {
                                    let _ = pump_audio.send(SdkAudioChunk {
                                        samples: pcm_all,
                                        sample_rate: 16_000,
                                        channels: 1,
                                        discontinuous: false,
                                    });
                                }
                            }
                        }
                        continue;
                    }

                    // 设备主动录音状态变化（TYPE=1 CMD=4）
                    if frame.data_type == TYPE_AUDIO && frame.cmd == Some(AUDIO_STATE_EVT) {
                        let flag = frame.params.first().copied().unwrap_or(2);
                        let is_rec = flag == 0;
                        pump_recording.store(is_rec, Ordering::Relaxed);
                        let _ = pump_events.send(SdkDeviceEvent::RecordStatus(SdkRecordStatus {
                            is_recording: is_rec,
                            realtime_enabled: pump_realtime.load(Ordering::Relaxed),
                            session: None,
                            error: None,
                            reason: None,
                        }));
                        continue;
                    }

                    // 物理按键通道（TYPE=3 CMD=1/3/5/7）
                    if frame.data_type == TYPE_KEY_OR_ACK
                        && matches!(
                            frame.cmd,
                            Some(KEY_EVT_START | KEY_EVT_STOP | KEY_EVT_PAUSE | KEY_EVT_RESUME)
                        )
                    {
                        match frame.cmd {
                            Some(KEY_EVT_START | KEY_EVT_RESUME) => {
                                pump_recording.store(true, Ordering::Relaxed);
                                let _ = pump_events.send(SdkDeviceEvent::RecordStatus(
                                    SdkRecordStatus {
                                        is_recording: true,
                                        realtime_enabled: pump_realtime.load(Ordering::Relaxed),
                                        session: None,
                                        error: None,
                                        reason: None,
                                    },
                                ));
                            }
                            Some(KEY_EVT_STOP | KEY_EVT_PAUSE) => {
                                pump_recording.store(false, Ordering::Relaxed);
                                let _ = pump_events.send(SdkDeviceEvent::RecordStatus(
                                    SdkRecordStatus {
                                        is_recording: false,
                                        realtime_enabled: pump_realtime.load(Ordering::Relaxed),
                                        session: None,
                                        error: None,
                                        reason: None,
                                    },
                                ));
                            }
                            _ => {}
                        }
                        continue;
                    }

                    // 文件列表流（2-1 / 2-18）
                    if frame.data_type == TYPE_FILE
                        && matches!(frame.cmd, Some(FILE_LIST_RSP | FILE_LIST_DONE))
                    {
                        if let Ok(guard) = pump_list.lock() {
                            if let Some(tx) = guard.as_ref() {
                                let _ = tx.send(frame.clone());
                            }
                        }
                        continue;
                    }

                    // 文件下载流（2-3 / 2-4 / 2-5 / 2-6）
                    if frame.data_type == TYPE_FILE
                        && matches!(
                            frame.cmd,
                            Some(
                                FILE_DOWNLOAD_START
                                    | FILE_DOWNLOAD_DATA
                                    | FILE_DOWNLOAD_END
                                    | FILE_DOWNLOAD_ALL_END
                            )
                        )
                    {
                        if let Ok(guard) = pump_dl.lock() {
                            if let Some(tx) = guard.as_ref() {
                                let _ = tx.send(frame.clone());
                            }
                        }
                        continue;
                    }

                    // 单次请求应答匹配
                    if let Some(cmd) = frame.cmd {
                        let waiter = pump_pending.lock().ok().and_then(|mut slot| {
                            if slot
                                .as_ref()
                                .is_some_and(|((t, c), _)| *t == frame.data_type && *c == cmd)
                            {
                                slot.take().map(|(_, tx)| tx)
                            } else {
                                None
                            }
                        });
                        if let Some(tx) = waiter {
                            let _ = tx.send(frame);
                        }
                    }
                }
            }
            let _ = pump_events.send(SdkDeviceEvent::Disconnected);
        });

        let device = Arc::new(Ae20Device {
            ble_name,
            peripheral,
            write_char,
            notify_char,
            key_char,
            write_type,
            seq: AtomicU8::new(1),
            recording,
            realtime_enabled,
            events_tx,
            audio_tx,
            pending_cmd,
            list_tx,
            dl_tx,
            op_lock: AsyncMutex::new(()),
            file_cache: Mutex::new(HashMap::new()),
            pump_task: Mutex::new(Some(pump_task)),
        });

        let _ = device.sync_time().await;
        Ok(device)
    }
}

pub struct Ae20Device {
    ble_name: String,
    peripheral: Peripheral,
    write_char: Characteristic,
    notify_char: Characteristic,
    key_char: Option<Characteristic>,
    write_type: WriteType,
    seq: AtomicU8,
    recording: Arc<AtomicBool>,
    realtime_enabled: Arc<AtomicBool>,
    events_tx: broadcast::Sender<SdkDeviceEvent>,
    audio_tx: broadcast::Sender<SdkAudioChunk>,
    pending_cmd: Arc<Mutex<Option<((u8, u8), oneshot::Sender<Frame>)>>>,
    list_tx: Arc<Mutex<Option<mpsc::UnboundedSender<Frame>>>>,
    dl_tx: Arc<Mutex<Option<mpsc::UnboundedSender<Frame>>>>,
    op_lock: AsyncMutex<()>,
    file_cache: Mutex<HashMap<String, Ae20FileEntry>>,
    pump_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl Ae20Device {
    fn next_seq(&self) -> u8 {
        self.seq.fetch_add(1, Ordering::Relaxed)
    }

    async fn write_raw(&self, frame: &[u8]) -> Result<(), SdkError> {
        self.peripheral
            .write(&self.write_char, frame, self.write_type)
            .await
            .map_err(|e| SdkError::Ble(format!("写入公模录音卡 0xAE21 失败: {e}")))
    }

    async fn exchange(
        &self,
        data_type: u8,
        cmd: u8,
        params: &[u8],
        expect: (u8, u8),
    ) -> Result<Frame, SdkError> {
        let (tx, rx) = oneshot::channel();
        {
            let mut slot = self
                .pending_cmd
                .lock()
                .map_err(|_| SdkError::Protocol("命令等待锁异常".into()))?;
            *slot = Some((expect, tx));
        }
        let frame = encode_cmd_frame(self.next_seq(), data_type, cmd, params);
        if let Err(err) = self.write_raw(&frame).await {
            if let Ok(mut slot) = self.pending_cmd.lock() {
                slot.take();
            }
            return Err(err);
        }
        match tokio::time::timeout(CMD_TIMEOUT, rx).await {
            Ok(Ok(rsp)) => Ok(rsp),
            Ok(Err(_)) => Err(SdkError::Disconnected),
            Err(_) => {
                if let Ok(mut slot) = self.pending_cmd.lock() {
                    slot.take();
                }
                Err(SdkError::Timeout(format!(
                    "公模录音卡命令 {data_type}-{cmd} 响应超时"
                )))
            }
        }
    }

    async fn download_candidate(&self, candidate: &str) -> Result<(Vec<u8>, u8), SdkError> {
        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .dl_tx
                .lock()
                .map_err(|_| SdkError::Protocol("下载通道锁异常".into()))?;
            *slot = Some(tx);
        }

        // 2-2 原子 36 字节帧，必须单次 GATT 写入 AE21
        let frame = encode_download_request_frame(self.next_seq(), 0, candidate);
        if let Err(err) = self.write_raw(&frame).await {
            if let Ok(mut slot) = self.dl_tx.lock() {
                slot.take();
            }
            return Err(err);
        }

        let mut data = Vec::new();
        let end_code: u8;
        loop {
            match tokio::time::timeout(DOWNLOAD_IDLE_TIMEOUT, rx.recv()).await {
                Ok(Some(f)) => match f.cmd {
                    Some(FILE_DOWNLOAD_START) => continue,
                    Some(FILE_DOWNLOAD_DATA) => {
                        data.extend_from_slice(&f.params);
                    }
                    Some(FILE_DOWNLOAD_END) => {
                        end_code = f.params.first().copied().unwrap_or(0);
                        break;
                    }
                    Some(FILE_DOWNLOAD_ALL_END) => {
                        end_code = 0;
                        break;
                    }
                    _ => {}
                },
                Ok(None) => {
                    end_code = 3;
                    break;
                }
                Err(_) => {
                    let abort =
                        encode_cmd_frame(self.next_seq(), TYPE_FILE, FILE_DOWNLOAD_ABORT, &[]);
                    let _ = self.write_raw(&abort).await;
                    if let Ok(mut slot) = self.dl_tx.lock() {
                        slot.take();
                    }
                    return Err(SdkError::Timeout(format!(
                        "下载 {candidate} 数据流空闲超时"
                    )));
                }
            }
        }

        if let Ok(mut slot) = self.dl_tx.lock() {
            slot.take();
        }
        Ok((data, end_code))
    }
}

#[async_trait]
impl RecorderDevice for Ae20Device {
    fn device_name(&self) -> &str {
        &self.ble_name
    }

    fn capabilities(&self) -> SdkCapabilities {
        capabilities()
    }

    fn subscribe_events(&self) -> broadcast::Receiver<SdkDeviceEvent> {
        self.events_tx.subscribe()
    }

    fn subscribe_audio(&self) -> broadcast::Receiver<SdkAudioChunk> {
        self.audio_tx.subscribe()
    }

    async fn snapshot(&self) -> Result<SdkSnapshot, SdkError> {
        let _guard = self.op_lock.lock().await;

        let battery = match self
            .exchange(TYPE_CTRL, CTRL_GET_BATTERY, &[], (TYPE_CTRL, CTRL_BATTERY_RSP))
            .await
        {
            Ok(f) => {
                let raw = f.params.first().copied().unwrap_or(0);
                if raw == 110 {
                    SdkBattery {
                        level: Some(100),
                        is_charging: true,
                    }
                } else {
                    SdkBattery {
                        level: Some(raw.min(100)),
                        is_charging: false,
                    }
                }
            }
            Err(_) => SdkBattery::default(),
        };

        let storage = match self
            .exchange(
                TYPE_CTRL,
                CTRL_GET_CAPACITY,
                &[],
                (TYPE_CTRL, CTRL_CAPACITY_RSP),
            )
            .await
        {
            Ok(f) if f.params.len() >= 8 => {
                let free_kb = u32::from_le_bytes([f.params[0], f.params[1], f.params[2], f.params[3]]);
                let total_kb =
                    u32::from_le_bytes([f.params[4], f.params[5], f.params[6], f.params[7]]);
                let total_mb = u64::from(total_kb) / 1024;
                let free_mb = u64::from(free_kb) / 1024;
                Some(SdkStorage {
                    total_mb,
                    free_mb,
                    used_mb: total_mb.saturating_sub(free_mb),
                })
            }
            _ => None,
        };

        let fw_version = match self
            .exchange(TYPE_CTRL, CTRL_GET_VERSION, &[], (TYPE_CTRL, CTRL_VERSION_RSP))
            .await
        {
            Ok(f) => String::from_utf8_lossy(&f.params)
                .trim_matches(|c: char| c == '\0' || c.is_whitespace())
                .to_string(),
            Err(_) => String::new(),
        };

        let device_id = match self
            .exchange(TYPE_CTRL, CTRL_GET_MAC, &[], (TYPE_CTRL, CTRL_MAC_RSP))
            .await
        {
            Ok(f) => {
                let raw = String::from_utf8_lossy(&f.params)
                    .trim_matches(|c: char| c == '\0' || c.is_whitespace())
                    .to_string();
                if raw.is_empty() {
                    self.ble_name.clone()
                } else {
                    raw
                }
            }
            Err(_) => self.ble_name.clone(),
        };

        if let Ok(f) = self
            .exchange(
                TYPE_KEY_OR_ACK,
                KEY_GET_REC_STATE,
                &[],
                (TYPE_KEY_OR_ACK, KEY_REC_STATE_RSP),
            )
            .await
        {
            let state = f.params.first().copied().unwrap_or(2);
            self.recording.store(state == 1, Ordering::Relaxed);
        }

        Ok(SdkSnapshot {
            capabilities: capabilities(),
            device_name: self.ble_name.clone(),
            device_id,
            fw_version,
            battery,
            storage,
            record: SdkRecordStatus {
                is_recording: self.recording.load(Ordering::Relaxed),
                realtime_enabled: self.realtime_enabled.load(Ordering::Relaxed),
                session: None,
                error: None,
                reason: None,
            },
        })
    }

    async fn sync_time(&self) -> Result<Value, SdkError> {
        let _guard = self.op_lock.lock().await;
        let params = encode_sync_time_params(Local::now());
        let frame = encode_cmd_frame(self.next_seq(), TYPE_CTRL, CTRL_SYNC_TIME, &params);
        self.write_raw(&frame).await?;
        Ok(json!({ "synced": true }))
    }

    async fn start_record(&self, _duration_secs: Option<u32>) -> Result<SdkRecordStatus, SdkError> {
        let _guard = self.op_lock.lock().await;
        let frame = encode_cmd_frame(self.next_seq(), TYPE_AUDIO, AUDIO_START, &[]);
        self.write_raw(&frame).await?;
        self.recording.store(true, Ordering::Relaxed);
        self.realtime_enabled.store(true, Ordering::Relaxed);
        let status = SdkRecordStatus {
            is_recording: true,
            realtime_enabled: true,
            session: None,
            error: None,
            reason: None,
        };
        let _ = self.events_tx.send(SdkDeviceEvent::RecordStatus(status.clone()));
        Ok(status)
    }

    async fn stop_record(&self) -> Result<SdkRecordStatus, SdkError> {
        let _guard = self.op_lock.lock().await;
        // 按声云规格连发两次 `01 02` 确保到达
        for _ in 0..2 {
            let frame = encode_cmd_frame(self.next_seq(), TYPE_AUDIO, AUDIO_STOP, &[]);
            self.write_raw(&frame).await?;
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
        self.recording.store(false, Ordering::Relaxed);
        let status = SdkRecordStatus {
            is_recording: false,
            realtime_enabled: self.realtime_enabled.load(Ordering::Relaxed),
            session: None,
            error: None,
            reason: None,
        };
        let _ = self.events_tx.send(SdkDeviceEvent::RecordStatus(status.clone()));
        Ok(status)
    }

    async fn set_realtime_enabled(&self, enabled: bool) -> Result<(), SdkError> {
        self.realtime_enabled.store(enabled, Ordering::Relaxed);
        Ok(())
    }

    async fn list_files(&self) -> Result<Vec<SdkFileEntry>, SdkError> {
        let _guard = self.op_lock.lock().await;
        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .list_tx
                .lock()
                .map_err(|_| SdkError::Protocol("列表通道锁异常".into()))?;
            *slot = Some(tx);
        }

        let req = encode_cmd_frame(self.next_seq(), TYPE_FILE, FILE_LIST_REQ, &[]);
        if let Err(err) = self.write_raw(&req).await {
            if let Ok(mut slot) = self.list_tx.lock() {
                slot.take();
            }
            return Err(err);
        }

        let mut collected = Vec::new();
        let mut got_any = false;
        loop {
            let wait = if got_any { LIST_IDLE_TIMEOUT } else { CMD_TIMEOUT };
            match tokio::time::timeout(wait, rx.recv()).await {
                Ok(Some(f)) => match f.cmd {
                    Some(FILE_LIST_RSP) => {
                        got_any = true;
                        collected.extend(parse_file_list_payload(&f.params));
                    }
                    Some(FILE_LIST_DONE) => break,
                    _ => {}
                },
                Ok(None) => break,
                Err(_) => break,
            }
        }
        if let Ok(mut slot) = self.list_tx.lock() {
            slot.take();
        }

        if let Ok(mut cache) = self.file_cache.lock() {
            cache.clear();
            for item in &collected {
                cache.insert(item.display_name.clone(), item.clone());
            }
        }

        Ok(collected
            .into_iter()
            .enumerate()
            .map(|(idx, item)| {
                let start_at = parse_timestamp_from_filename(&item.display_name);
                SdkFileEntry {
                    name: item.display_name,
                    size: u64::from(item.size),
                    index: Some(idx as u32),
                    created_at: start_at,
                    session: None,
                    seq: None,
                    start_at,
                    synced: Some(false),
                }
            })
            .collect())
    }

    async fn download_file(&self, name: &str, dir: &str) -> Result<SdkSavedFile, SdkError> {
        let _guard = self.op_lock.lock().await;
        let cached = self
            .file_cache
            .lock()
            .ok()
            .and_then(|map| map.get(name).cloned());
        let seed_name = cached
            .as_ref()
            .map(|e| e.raw_name.as_str())
            .unwrap_or(name);
        let candidates = candidate_download_names(seed_name);
        if candidates.is_empty() {
            return Err(SdkError::Protocol("无效的文件名".into()));
        }

        let mut downloaded: Option<(String, Vec<u8>)> = None;
        for cand in &candidates {
            let (bytes, code) = self.download_candidate(cand).await?;
            if code == 0 && !bytes.is_empty() {
                downloaded = Some((cand.clone(), bytes));
                break;
            }
            if code == 1 && bytes.is_empty() {
                continue;
            }
            if !bytes.is_empty() {
                downloaded = Some((cand.clone(), bytes));
                break;
            }
        }

        let (matched_name, raw_bytes) = downloaded
            .ok_or_else(|| SdkError::Protocol(format!("公模录音卡未找到文件: {name}")))?;

        let out_dir = PathBuf::from(dir);
        std::fs::create_dir_all(&out_dir)?;
        let stem = name
            .trim_end_matches(".wav")
            .trim_end_matches(".opus")
            .trim_end_matches('.');
        let raw_path = out_dir.join(format!("{stem}.raw"));
        let wav_path = out_dir.join(format!("{stem}.wav"));
        std::fs::write(&raw_path, &raw_bytes)?;

        let transcode = if raw_bytes.len() >= 12
            && &raw_bytes[0..4] == b"RIFF"
            && &raw_bytes[8..12] == b"WAVE"
        {
            wav_to_16k_mono(&raw_path, &wav_path)
        } else if raw_bytes.len() >= 4 && &raw_bytes[0..4] == b"OggS" {
            ogg_opus_to_wav_16k_mono(&raw_path, &wav_path)
        } else {
            let frames = split_raw_opus_frames(&raw_bytes);
            raw_opus_packets_to_wav_16k_mono(&frames, &wav_path)
        };
        let _ = std::fs::remove_file(&raw_path);
        let report = transcode?;

        let start_at = parse_timestamp_from_filename(&matched_name)
            .or_else(|| parse_timestamp_from_filename(name));
        let bytes_written = std::fs::metadata(&wav_path)
            .map(|m| m.len())
            .unwrap_or((report.samples as u64) * 2 + 44);

        Ok(SdkSavedFile {
            path: wav_path,
            bytes_written,
            original_name: name.to_string(),
            device_name: Some(self.ble_name.clone()),
            start_at,
            time_synced: Some(start_at.is_some()),
            parts: Vec::new(),
        })
    }

    async fn delete_file(&self, name: &str) -> Result<(), SdkError> {
        let _guard = self.op_lock.lock().await;
        let cached = self
            .file_cache
            .lock()
            .ok()
            .and_then(|map| map.get(name).cloned());
        let params = encode_delete_one_params(
            cached.as_ref().and_then(|e| e.raw_entry_28),
            cached.as_ref().map(|e| e.raw_name.as_str()).unwrap_or(name),
        );
        // 旧固件删除可能不发 `2-13` 应答，超时不判失败但确认帧已送达
        match self
            .exchange(
                TYPE_FILE,
                FILE_DELETE_ONE_REQ,
                &params,
                (TYPE_FILE, FILE_DELETE_ONE_RSP),
            )
            .await
        {
            Ok(f) => {
                if f.params.first().copied().unwrap_or(0) != 0 {
                    return Err(SdkError::Protocol(format!("删除公模录音卡文件失败: {name}")));
                }
                Ok(())
            }
            Err(SdkError::Timeout(_)) => Ok(()),
            Err(err) => Err(err),
        }
    }

    async fn disconnect(&self) -> Result<(), SdkError> {
        if let Ok(mut slot) = self.pump_task.lock() {
            if let Some(handle) = slot.take() {
                handle.abort();
            }
        }
        let _ = self.peripheral.unsubscribe(&self.notify_char).await;
        if let Some(ref kc) = self.key_char {
            let _ = self.peripheral.unsubscribe(kc).await;
        }
        let _ = tokio::time::timeout(Duration::from_secs(3), self.peripheral.disconnect()).await;
        Ok(())
    }
}
