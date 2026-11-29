//! Hey Pocket AI (`PKT01`) BLE GATT 会话实现（`RecorderSdkDriver` / `RecorderDevice`）。

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use btleplug::api::{CharPropFlags, Characteristic, Peripheral as _, WriteType};
use btleplug::platform::Peripheral;
use chrono::Utc;
use futures::StreamExt;
use reai_ext_sdk::audio::{mp3_bytes_to_pcm_16k_mono, mp3_file_to_wav_16k_mono};
use reai_ext_sdk::{
    RecorderDevice, RecorderSdkDriver, SdkAudioChunk, SdkBattery, SdkCapabilities, SdkDeviceEvent,
    SdkError, SdkFileEntry, SdkRecordStatus, SdkSavedFile, SdkSnapshot, SdkStorage,
};
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc, Mutex as AsyncMutex};
use uuid::Uuid;

use crate::protocol::{
    matches_pocket_advertisement, parse_battery_reply, parse_dir_entry, parse_dirs_sum,
    parse_file_entry, parse_fw_reply, parse_list_count, parse_mcu_line, parse_space_reply,
    parse_start_at_from_name, parse_state_reply, parse_transfer_size, resolve_session_key,
    split_complete_mp3_bytes, split_file_key, PocketFileMeta, AUDIO_DATA_CHAR_UUID,
    CMD_META_CHAR_UUID, CMD_WRITE_ALT_CHAR_UUID,
};

const CMD_TIMEOUT: Duration = Duration::from_secs(8);
const LIST_TIMEOUT: Duration = Duration::from_secs(12);
const DOWNLOAD_IDLE_TIMEOUT: Duration = Duration::from_secs(15);

static SESSION_KEYS: OnceLock<Mutex<HashMap<String, String>>> = OnceLock::new();

fn key_registry() -> &'static Mutex<HashMap<String, String>> {
    SESSION_KEYS.get_or_init(|| Mutex::new(HashMap::new()))
}

/// 供 `card_bridge` 注入或清除指定设备 ID 的 16 字符 Pocket Session Key。
pub fn set_session_key_override(device_id: &str, key: Option<String>) {
    if let Ok(mut map) = key_registry().lock() {
        match key.map(|s| s.trim().to_string()).filter(|s| s.len() >= 16) {
            Some(v) => {
                map.insert(device_id.to_string(), v);
            }
            None => {
                map.remove(device_id);
            }
        }
    }
}

fn lookup_session_key(device_id: &str, ble_name: &str) -> String {
    let override_key = key_registry().lock().ok().and_then(|map| {
        map.get(device_id)
            .cloned()
            .or_else(|| map.get(ble_name).cloned())
    });
    resolve_session_key(override_key.as_deref(), ble_name, device_id)
}

pub struct PocketSdkDriver;

fn capabilities() -> SdkCapabilities {
    SdkCapabilities {
        device_kind: "pocket_pkt01",
        display_model: "Pocket AI 录音卡",
        realtime_audio: true,
        has_onboard_storage: true,
        has_file_sync: true,
        has_wifi_config: false,
        has_camera_media: false,
        has_physical_record_toggle: true,
        has_remote_record_control: false,
        has_voice_key: false,
        has_mark_button: false,
        has_configurable_buttons: false,
        ota_mode: "none",
    }
}

#[async_trait]
impl RecorderSdkDriver for PocketSdkDriver {
    fn device_kind(&self) -> &'static str {
        "pocket_pkt01"
    }

    fn display_model(&self) -> &'static str {
        "Pocket AI 录音卡"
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
        matches_pocket_advertisement(local_name, services, manufacturer_data)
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
        format!("PKT01-{suffix}")
    }

    async fn connect(
        &self,
        peripheral: Peripheral,
        ble_name: String,
    ) -> Result<Arc<dyn RecorderDevice>, SdkError> {
        let device_id = peripheral.id().to_string();
        let session_key = lookup_session_key(&device_id, &ble_name);

        let device = connect_and_auth(&peripheral, &ble_name, &device_id, &session_key).await?;
        let _ = device.sync_time().await;
        Ok(device)
    }
}

async fn open_gatt_and_auth_once(
    peripheral: &Peripheral,
    session_key: &str,
) -> Result<
    (
        Characteristic,
        Characteristic,
        Characteristic,
        futures::stream::BoxStream<'static, btleplug::api::ValueNotification>,
        bool,
    ),
    SdkError,
> {
    if !peripheral
        .is_connected()
        .await
        .map_err(|e| SdkError::Ble(format!("检查 Pocket AI 连接状态失败: {e}")))?
    {
        match tokio::time::timeout(Duration::from_secs(18), peripheral.connect()).await {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return Err(SdkError::Ble(format!("连接 Pocket AI 失败: {e}"))),
            Err(_) => {
                let _ = tokio::time::timeout(Duration::from_secs(2), peripheral.disconnect()).await;
                return Err(SdkError::Timeout("Pocket AI 蓝牙建连超时".into()));
            }
        }
    }

    let opened = async {
        tokio::time::timeout(Duration::from_secs(15), peripheral.discover_services())
            .await
            .map_err(|_| SdkError::Timeout("发现 Pocket AI GATT 服务超时".into()))?
            .map_err(|e| SdkError::Ble(format!("发现 Pocket AI GATT 服务失败: {e}")))?;

        let chars = peripheral.characteristics();
        let meta_char = chars
            .iter()
            .find(|c| c.uuid == CMD_META_CHAR_UUID)
            .cloned()
            .ok_or_else(|| SdkError::Protocol("Pocket AI 缺少命令特征 001120a3".into()))?;
        let write_char = chars
            .iter()
            .find(|c| c.uuid == CMD_WRITE_ALT_CHAR_UUID)
            .cloned()
            .unwrap_or_else(|| meta_char.clone());
        let audio_char = chars
            .iter()
            .find(|c| c.uuid == AUDIO_DATA_CHAR_UUID)
            .cloned()
            .ok_or_else(|| SdkError::Protocol("Pocket AI 缺少音频数据特征 001120a1".into()))?;

        // 严禁订阅 FFD2（会导致 1.8 固件断开连接），仅订阅 001120a3 与 001120a1
        peripheral
            .subscribe(&meta_char)
            .await
            .map_err(|e| SdkError::Ble(format!("订阅 001120a3 失败: {e}")))?;
        peripheral
            .subscribe(&audio_char)
            .await
            .map_err(|e| SdkError::Ble(format!("订阅 001120a1 失败: {e}")))?;

        let mut stream = peripheral
            .notifications()
            .await
            .map_err(|e| SdkError::Ble(format!("打开 Pocket AI 通知流失败: {e}")))?;

        let write_type = if write_char
            .properties
            .contains(CharPropFlags::WRITE_WITHOUT_RESPONSE)
        {
            WriteType::WithoutResponse
        } else {
            WriteType::WithResponse
        };
        let sk_cmd = format!("APP&SK&{session_key}");
        peripheral
            .write(&write_char, sk_cmd.as_bytes(), write_type)
            .await
            .map_err(|e| SdkError::Ble(format!("发送 Pocket Session Key 失败: {e}")))?;

        // 等待 MCU&SK&OK / MCU&SK&ERR（首次绑定后还会跟随 MCU&WIFIO 并可能约 1s 后主动断开）
        let mut saw_wifio = false;
        let deadline = Instant::now() + Duration::from_secs(6);
        loop {
            let remain = deadline.saturating_duration_since(Instant::now());
            if remain.is_zero() {
                return Err(SdkError::Timeout("Pocket AI 鉴权握手超时".into()));
            }
            match tokio::time::timeout(remain, stream.next()).await {
                Ok(Some(notif)) if notif.uuid == CMD_META_CHAR_UUID => {
                    if let Some(line) = parse_mcu_line(&notif.value) {
                        if line == "MCU&SK&OK" {
                            // 略等 250ms 观察是否跟随首次绑定的 MCU&WIFIO
                            if let Ok(Some(extra)) =
                                tokio::time::timeout(Duration::from_millis(250), stream.next()).await
                            {
                                if extra.uuid == CMD_META_CHAR_UUID
                                    && parse_mcu_line(&extra.value).as_deref() == Some("MCU&WIFIO")
                                {
                                    saw_wifio = true;
                                }
                            }
                            break;
                        } else if line == "MCU&SK&ERR" {
                            return Err(SdkError::Protocol(
                                "Pocket AI 密钥不匹配（MCU&SK&ERR）：请三击侧键并长按至红灯熄灭、蓝灯呼吸重置设备后重新连接".into(),
                            ));
                        }
                    }
                }
                Ok(Some(_)) => continue,
                Ok(None) => return Err(SdkError::Disconnected),
                Err(_) => return Err(SdkError::Timeout("Pocket AI 鉴权握手超时".into())),
            }
        }

        Ok::<_, SdkError>((write_char, meta_char, audio_char, stream, saw_wifio))
    }
    .await;

    match opened {
        Ok(v) => Ok(v),
        Err(err) => {
            let _ = tokio::time::timeout(Duration::from_secs(2), peripheral.disconnect()).await;
            Err(err)
        }
    }
}

async fn connect_and_auth(
    peripheral: &Peripheral,
    ble_name: &str,
    device_id: &str,
    session_key: &str,
) -> Result<Arc<PocketDevice>, SdkError> {
    let (mut write_char, mut meta_char, mut audio_char, mut stream, saw_wifio) =
        open_gatt_and_auth_once(peripheral, session_key).await?;

    if saw_wifio {
        // 首次绑定成功后设备约 1 秒后会主动断开重连，短暂等待并重连一次保证会话稳定
        tokio::time::sleep(Duration::from_millis(1200)).await;
        if !peripheral.is_connected().await.unwrap_or(false) {
            let (wc, mc, ac, st, _) = open_gatt_and_auth_once(peripheral, session_key).await?;
            write_char = wc;
            meta_char = mc;
            audio_char = ac;
            stream = st;
        }
    }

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
    let mcu_tx: Arc<Mutex<Option<mpsc::UnboundedSender<String>>>> = Arc::new(Mutex::new(None));
    let dl_tx: Arc<Mutex<Option<mpsc::UnboundedSender<Vec<u8>>>>> = Arc::new(Mutex::new(None));
    let recording = Arc::new(AtomicBool::new(false));
    let realtime_enabled = Arc::new(AtomicBool::new(false));

    let pump_events = events_tx.clone();
    let pump_audio = audio_tx.clone();
    let pump_mcu = mcu_tx.clone();
    let pump_dl = dl_tx.clone();
    let pump_recording = recording.clone();
    let pump_realtime = realtime_enabled.clone();

    let pump_task = tokio::spawn(async move {
        let mut stream = stream;
        let mut last_mcu: Option<(String, Instant)> = None;
        let mut live_mp3_buf = Vec::<u8>::new();

        while let Some(notif) = stream.next().await {
            if notif.uuid == CMD_META_CHAR_UUID {
                let Some(line) = parse_mcu_line(&notif.value) else {
                    continue;
                };
                // 过滤 Linux/macOS 偶发重复通知（< 20ms 同文回包）
                let now = Instant::now();
                let is_dup = last_mcu.as_ref().is_some_and(|(prev, ts)| {
                    prev == &line
                        && now.duration_since(*ts) < Duration::from_millis(20)
                        && !line.starts_with("MCU&F&")
                        && !line.starts_with("MCU&DIRS&")
                });
                last_mcu = Some((line.clone(), now));
                if is_dup {
                    continue;
                }

                if let Some(session_name) = line.strip_prefix("MCU&STA&") {
                    pump_recording.store(true, Ordering::Relaxed);
                    live_mp3_buf.clear();
                    let _ = pump_events.send(SdkDeviceEvent::RecordStatus(SdkRecordStatus {
                        is_recording: true,
                        realtime_enabled: pump_realtime.load(Ordering::Relaxed),
                        session: Some(session_name.to_string()),
                        error: None,
                        reason: None,
                    }));
                } else if line == "MCU&STO" {
                    pump_recording.store(false, Ordering::Relaxed);
                    if !live_mp3_buf.is_empty() {
                        if let Ok(samples) = mp3_bytes_to_pcm_16k_mono(&live_mp3_buf) {
                            if !samples.is_empty() {
                                let _ = pump_audio.send(SdkAudioChunk {
                                    samples,
                                    sample_rate: 16_000,
                                    channels: 1,
                                    discontinuous: false,
                                });
                            }
                        }
                        live_mp3_buf.clear();
                    }
                    let _ = pump_events.send(SdkDeviceEvent::RecordStatus(SdkRecordStatus {
                        is_recording: false,
                        realtime_enabled: pump_realtime.load(Ordering::Relaxed),
                        session: None,
                        error: None,
                        reason: None,
                    }));
                }

                if let Ok(guard) = pump_mcu.lock() {
                    if let Some(tx) = guard.as_ref() {
                        let _ = tx.send(line);
                    }
                }
            } else if notif.uuid == AUDIO_DATA_CHAR_UUID {
                // 优先投递给正在进行的离线下载通道
                let forwarded_to_dl = pump_dl
                    .lock()
                    .ok()
                    .and_then(|g| g.as_ref().map(|tx| tx.send(notif.value.clone()).is_ok()))
                    .unwrap_or(false);

                if !forwarded_to_dl
                    && (pump_recording.load(Ordering::Relaxed)
                        || pump_realtime.load(Ordering::Relaxed))
                {
                    live_mp3_buf.extend_from_slice(&notif.value);
                    let ready_len = split_complete_mp3_bytes(&live_mp3_buf);
                    if ready_len > 0 {
                        let slice: Vec<u8> = live_mp3_buf.drain(..ready_len).collect();
                        if let Ok(samples) = mp3_bytes_to_pcm_16k_mono(&slice) {
                            if !samples.is_empty() {
                                let _ = pump_audio.send(SdkAudioChunk {
                                    samples,
                                    sample_rate: 16_000,
                                    channels: 1,
                                    discontinuous: false,
                                });
                            }
                        }
                    }
                }
            }
        }
        let _ = pump_events.send(SdkDeviceEvent::Disconnected);
    });

    Ok(Arc::new(PocketDevice {
        ble_name: ble_name.to_string(),
        device_id: device_id.to_string(),
        peripheral: peripheral.clone(),
        write_char,
        meta_char,
        audio_char,
        write_type,
        recording,
        realtime_enabled,
        events_tx,
        audio_tx,
        mcu_tx,
        dl_tx,
        op_lock: AsyncMutex::new(()),
        file_cache: Mutex::new(HashMap::new()),
        pump_task: Mutex::new(Some(pump_task)),
    }))
}

pub struct PocketDevice {
    ble_name: String,
    device_id: String,
    peripheral: Peripheral,
    write_char: Characteristic,
    meta_char: Characteristic,
    audio_char: Characteristic,
    write_type: WriteType,
    recording: Arc<AtomicBool>,
    realtime_enabled: Arc<AtomicBool>,
    events_tx: broadcast::Sender<SdkDeviceEvent>,
    audio_tx: broadcast::Sender<SdkAudioChunk>,
    mcu_tx: Arc<Mutex<Option<mpsc::UnboundedSender<String>>>>,
    dl_tx: Arc<Mutex<Option<mpsc::UnboundedSender<Vec<u8>>>>>,
    op_lock: AsyncMutex<()>,
    file_cache: Mutex<HashMap<String, PocketFileMeta>>,
    pump_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl PocketDevice {
    async fn send_cmd(&self, cmd: &str) -> Result<(), SdkError> {
        self.peripheral
            .write(&self.write_char, cmd.as_bytes(), self.write_type)
            .await
            .map_err(|e| SdkError::Ble(format!("写入 Pocket 命令 {cmd} 失败: {e}")))
    }

    async fn request_single(
        &self,
        cmd: &str,
        matcher: impl Fn(&str) -> bool,
    ) -> Result<String, SdkError> {
        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .mcu_tx
                .lock()
                .map_err(|_| SdkError::Protocol("命令等待锁异常".into()))?;
            *slot = Some(tx);
        }
        if let Err(err) = self.send_cmd(cmd).await {
            if let Ok(mut slot) = self.mcu_tx.lock() {
                slot.take();
            }
            return Err(err);
        }
        let deadline = Instant::now() + CMD_TIMEOUT;
        let out = loop {
            let remain = deadline.saturating_duration_since(Instant::now());
            if remain.is_zero() {
                break Err(SdkError::Timeout(format!("Pocket 命令 {cmd} 超时")));
            }
            match tokio::time::timeout(remain, rx.recv()).await {
                Ok(Some(line)) if matcher(&line) => break Ok(line),
                Ok(Some(_)) => continue,
                Ok(None) => break Err(SdkError::Disconnected),
                Err(_) => break Err(SdkError::Timeout(format!("Pocket 命令 {cmd} 超时"))),
            }
        };
        if let Ok(mut slot) = self.mcu_tx.lock() {
            slot.take();
        }
        out
    }

    async fn list_dates(&self) -> Result<Vec<String>, SdkError> {
        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .mcu_tx
                .lock()
                .map_err(|_| SdkError::Protocol("目录等待锁异常".into()))?;
            *slot = Some(tx);
        }
        if let Err(err) = self.send_cmd("APP&LIST_DIRS").await {
            if let Ok(mut slot) = self.mcu_tx.lock() {
                slot.take();
            }
            return Err(err);
        }

        let mut dates = Vec::new();
        let deadline = Instant::now() + LIST_TIMEOUT;
        loop {
            let remain = deadline.saturating_duration_since(Instant::now());
            if remain.is_zero() {
                break;
            }
            match tokio::time::timeout(remain, rx.recv()).await {
                Ok(Some(line)) => {
                    if let Some(d) = parse_dir_entry(&line) {
                        if !dates.contains(&d) {
                            dates.push(d);
                        }
                    } else if parse_dirs_sum(&line).is_some() {
                        break;
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
        if let Ok(mut slot) = self.mcu_tx.lock() {
            slot.take();
        }
        Ok(dates)
    }

    async fn list_files_for_date(&self, date: &str) -> Result<Vec<PocketFileMeta>, SdkError> {
        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .mcu_tx
                .lock()
                .map_err(|_| SdkError::Protocol("文件列表锁异常".into()))?;
            *slot = Some(tx);
        }
        let cmd = format!("APP&LIST&{date}");
        if let Err(err) = self.send_cmd(&cmd).await {
            if let Ok(mut slot) = self.mcu_tx.lock() {
                slot.take();
            }
            return Err(err);
        }

        let mut items = Vec::new();
        let mut seen = HashSet::new();
        let deadline = Instant::now() + LIST_TIMEOUT;
        loop {
            let remain = deadline.saturating_duration_since(Instant::now());
            if remain.is_zero() {
                break;
            }
            match tokio::time::timeout(remain, rx.recv()).await {
                Ok(Some(line)) => {
                    if let Some(entry) = parse_file_entry(&line) {
                        if seen.insert(entry.full_key()) {
                            items.push(entry);
                        }
                    } else if parse_list_count(&line).is_some() {
                        break;
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
        if let Ok(mut slot) = self.mcu_tx.lock() {
            slot.take();
        }
        Ok(items)
    }
}

#[async_trait]
impl RecorderDevice for PocketDevice {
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

        let level = self
            .request_single("APP&BAT", |l| l.starts_with("MCU&BAT&"))
            .await
            .ok()
            .and_then(|l| parse_battery_reply(&l));
        let fw_version = self
            .request_single("APP&FW", |l| l.starts_with("MCU&FW&"))
            .await
            .ok()
            .and_then(|l| parse_fw_reply(&l))
            .unwrap_or_default();
        let storage = self
            .request_single("APP&SPACE", |l| l.starts_with("MCU&SPA&"))
            .await
            .ok()
            .and_then(|l| parse_space_reply(&l))
            .map(|(free_mb, total_mb)| SdkStorage {
                total_mb,
                free_mb,
                used_mb: total_mb.saturating_sub(free_mb),
            });
        if let Ok(ste) = self
            .request_single("APP&STE", |l| l.starts_with("MCU&STE&"))
            .await
        {
            if let Some(code) = parse_state_reply(&ste) {
                self.recording.store(code == 1, Ordering::Relaxed);
            }
        }

        Ok(SdkSnapshot {
            capabilities: capabilities(),
            device_name: self.ble_name.clone(),
            device_id: self.device_id.clone(),
            fw_version,
            battery: SdkBattery {
                level,
                is_charging: false,
            },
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
        let cmd = format!("APP&T&{}", Utc::now().format("%Y%m%d%H%M%S"));
        let _ = self
            .request_single(&cmd, |l| l.starts_with("MCU&T&"))
            .await?;
        Ok(json!({ "synced": true }))
    }

    async fn start_record(&self, _duration_secs: Option<u32>) -> Result<SdkRecordStatus, SdkError> {
        Err(SdkError::Unsupported(
            "Pocket AI 由机身侧键与开关控制录音，请在设备上操作".into(),
        ))
    }

    async fn stop_record(&self) -> Result<SdkRecordStatus, SdkError> {
        Err(SdkError::Unsupported(
            "Pocket AI 由机身侧键与开关控制录音，请在设备上操作".into(),
        ))
    }

    async fn set_realtime_enabled(&self, enabled: bool) -> Result<(), SdkError> {
        self.realtime_enabled.store(enabled, Ordering::Relaxed);
        Ok(())
    }

    async fn list_files(&self) -> Result<Vec<SdkFileEntry>, SdkError> {
        let _guard = self.op_lock.lock().await;
        let dates = self.list_dates().await?;
        let mut all = Vec::new();
        for d in dates {
            if let Ok(items) = self.list_files_for_date(&d).await {
                all.extend(items);
            }
        }
        if let Ok(mut cache) = self.file_cache.lock() {
            cache.clear();
            for item in &all {
                cache.insert(item.full_key(), item.clone());
            }
        }

        Ok(all
            .into_iter()
            .enumerate()
            .map(|(idx, item)| {
                let start_at = parse_start_at_from_name(&item.name);
                let size = item.estimated_bytes();
                SdkFileEntry {
                    name: item.full_key(),
                    size,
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
        let (date, rec_name) = split_file_key(name)
            .ok_or_else(|| SdkError::Protocol(format!("Pocket 文件名格式无效: {name}")))?;

        let (mcu_tx, mut mcu_rx) = mpsc::unbounded_channel();
        let (dl_tx, mut dl_rx) = mpsc::unbounded_channel();
        {
            let mut m = self
                .mcu_tx
                .lock()
                .map_err(|_| SdkError::Protocol("控制锁异常".into()))?;
            *m = Some(mcu_tx);
            let mut d = self
                .dl_tx
                .lock()
                .map_err(|_| SdkError::Protocol("下载锁异常".into()))?;
            *d = Some(dl_tx);
        }

        let cmd = format!("APP&U&{date}&{rec_name}");
        if let Err(err) = self.send_cmd(&cmd).await {
            if let Ok(mut m) = self.mcu_tx.lock() {
                m.take();
            }
            if let Ok(mut d) = self.dl_tx.lock() {
                d.take();
            }
            return Err(err);
        }

        let mut expected_bytes: Option<usize> = None;
        let mut mp3_bytes = Vec::new();
        let mut transfer_done = false;
        while !transfer_done {
            tokio::select! {
                chunk = tokio::time::timeout(DOWNLOAD_IDLE_TIMEOUT, dl_rx.recv()) => {
                    match chunk {
                        Ok(Some(bytes)) => {
                            // 防止 Linux/macOS 偶发重复通知超出声明字节数
                            if let Some(max_len) = expected_bytes {
                                if mp3_bytes.len() >= max_len {
                                    continue;
                                }
                                let remain = max_len - mp3_bytes.len();
                                let take = bytes.len().min(remain);
                                mp3_bytes.extend_from_slice(&bytes[..take]);
                            } else {
                                mp3_bytes.extend_from_slice(&bytes);
                            }
                        }
                        Ok(None) => break,
                        Err(_) => {
                            if let Ok(mut m) = self.mcu_tx.lock() { m.take(); }
                            if let Ok(mut d) = self.dl_tx.lock() { d.take(); }
                            return Err(SdkError::Timeout(format!("Pocket 下载 {name} 空闲超时")));
                        }
                    }
                }
                line = mcu_rx.recv() => {
                    match line {
                        Some(text) => {
                            if let Some(sz) = parse_transfer_size(&text) {
                                expected_bytes = Some(sz);
                            } else if text == "MCU&OFF" {
                                // 排空当前已入队的尾部音频包
                                while let Ok(tail) = dl_rx.try_recv() {
                                    if let Some(max_len) = expected_bytes {
                                        let remain = max_len.saturating_sub(mp3_bytes.len());
                                        mp3_bytes.extend_from_slice(&tail[..tail.len().min(remain)]);
                                    } else {
                                        mp3_bytes.extend_from_slice(&tail);
                                    }
                                }
                                transfer_done = true;
                            }
                        }
                        None => break,
                    }
                }
            }
        }

        if let Ok(mut m) = self.mcu_tx.lock() {
            m.take();
        }
        if let Ok(mut d) = self.dl_tx.lock() {
            d.take();
        }

        if mp3_bytes.is_empty() {
            return Err(SdkError::Protocol(format!("Pocket 未收到 {name} 的 MP3 数据")));
        }

        let out_dir = PathBuf::from(dir);
        std::fs::create_dir_all(&out_dir)?;
        let safe_stem = format!("{date}_{rec_name}").replace(['/', '\\', ' '], "_");
        let mp3_path = out_dir.join(format!("{safe_stem}.mp3"));
        let wav_path = out_dir.join(format!("{safe_stem}.wav"));
        std::fs::write(&mp3_path, &mp3_bytes)?;
        let transcode = mp3_file_to_wav_16k_mono(&mp3_path, &wav_path);
        let _ = std::fs::remove_file(&mp3_path);
        let report = transcode?;

        let start_at = parse_start_at_from_name(rec_name);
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
        let (date, rec_name) = split_file_key(name)
            .ok_or_else(|| SdkError::Protocol(format!("Pocket 文件名格式无效: {name}")))?;
        let cmd = format!("APP&D&{date}&{rec_name}");
        let _ = self
            .request_single(&cmd, |l| l == "MCU&D")
            .await?;
        Ok(())
    }

    async fn disconnect(&self) -> Result<(), SdkError> {
        if let Ok(mut slot) = self.pump_task.lock() {
            if let Some(handle) = slot.take() {
                handle.abort();
            }
        }
        let _ = self.peripheral.unsubscribe(&self.meta_char).await;
        let _ = self.peripheral.unsubscribe(&self.audio_char).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), self.peripheral.disconnect()).await;
        Ok(())
    }
}
