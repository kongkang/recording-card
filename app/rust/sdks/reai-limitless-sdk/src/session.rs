//! Limitless Pendant (`LSPT01`) BLE GATT 会话实现（`RecorderSdkDriver` / `RecorderDevice`）。

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use btleplug::api::{CharPropFlags, Characteristic, Peripheral as _, WriteType};
use btleplug::platform::Peripheral;
use futures::StreamExt;
use reai_ext_sdk::audio::raw_opus_packets_to_wav_16k_mono;
use reai_ext_sdk::{
    RecorderDevice, RecorderSdkDriver, SdkAudioChunk, SdkBattery, SdkCapabilities, SdkDeviceEvent,
    SdkError, SdkFileEntry, SdkRecordStatus, SdkSavedFile, SdkSnapshot, SdkStorage,
};
use serde_json::{json, Value};
use tokio::sync::{broadcast, mpsc, Mutex as AsyncMutex};
use uuid::Uuid;

use crate::crypto::{decrypt_opus_chunk, AudioKeySet};
use crate::proto::{
    decode_flash_page, decode_pendant_all_msg, encode_server_command, format_page_range_name,
    fragment_message, matches_limitless_advertisement, parse_page_range_name,
    FragmentReassembler, PendantMessage, ServerCommand, BAS_BATTERY_LEVEL_UUID, CHAR_NOTIFY_UUID,
    CHAR_WRITE_UUID, DEFAULT_FRAGMENT_PAYLOAD,
};

const CMD_TIMEOUT: Duration = Duration::from_secs(10);
const BATCH_IDLE_TIMEOUT: Duration = Duration::from_secs(6);
const PAGES_PER_BATCH_ENTRY: i32 = 32;

pub struct LimitlessSdkDriver;

fn capabilities() -> SdkCapabilities {
    SdkCapabilities {
        device_kind: "limitless_pendant",
        display_model: "Limitless Pendant",
        realtime_audio: false,
        has_onboard_storage: true,
        has_file_sync: true,
        has_wifi_config: false,
        has_camera_media: false,
        has_physical_record_toggle: true,
        has_remote_record_control: true,
        has_voice_key: false,
        has_mark_button: true,
        has_configurable_buttons: false,
        ota_mode: "none",
    }
}

fn friendly_ble_write_error(err: btleplug::Error) -> SdkError {
    let msg = err.to_string();
    let lower = msg.to_ascii_lowercase();
    if lower.contains("insufficient authentication")
        || lower.contains("insufficient encryption")
        || lower.contains("authentication")
        || lower.contains("encryption")
    {
        return SdkError::Ble(
            "Limitless Pendant 未完成系统蓝牙配对：请长按 Pendant 侧键（短按一次后再长按直至紫灯闪烁熄灭、蓝灯闪烁）清除旧手机绑定，并在系统蓝牙设置中配对后重试"
                .into(),
        );
    }
    SdkError::Ble(format!("写入 Limitless Pendant 失败: {msg}"))
}

#[async_trait]
impl RecorderSdkDriver for LimitlessSdkDriver {
    fn device_kind(&self) -> &'static str {
        "limitless_pendant"
    }

    fn display_model(&self) -> &'static str {
        "Limitless Pendant"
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
        matches_limitless_advertisement(local_name, services, manufacturer_data)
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
        format!("Pendant-{suffix}")
    }

    async fn connect(
        &self,
        peripheral: Peripheral,
        ble_name: String,
    ) -> Result<Arc<dyn RecorderDevice>, SdkError> {
        let device_id = peripheral.id().to_string();
        if !peripheral
            .is_connected()
            .await
            .map_err(|e| SdkError::Ble(format!("检查 Pendant 连接状态失败: {e}")))?
        {
            match tokio::time::timeout(Duration::from_secs(18), peripheral.connect()).await {
                Ok(Ok(())) => {}
                Ok(Err(e)) => return Err(SdkError::Ble(format!("连接 Pendant 失败: {e}"))),
                Err(_) => {
                    let _ =
                        tokio::time::timeout(Duration::from_secs(2), peripheral.disconnect()).await;
                    return Err(SdkError::Timeout("Limitless Pendant 蓝牙建连超时".into()));
                }
            }
        }

        let opened = async {
            tokio::time::timeout(Duration::from_secs(15), peripheral.discover_services())
                .await
                .map_err(|_| SdkError::Timeout("发现 Pendant GATT 服务超时".into()))?
                .map_err(|e| SdkError::Ble(format!("发现 Pendant GATT 服务失败: {e}")))?;

            let chars = peripheral.characteristics();
            let write_char = chars
                .iter()
                .find(|c| c.uuid == CHAR_WRITE_UUID)
                .cloned()
                .ok_or_else(|| SdkError::Protocol("Pendant 缺少写特征 632de002".into()))?;
            let notify_char = chars
                .iter()
                .find(|c| c.uuid == CHAR_NOTIFY_UUID)
                .cloned()
                .ok_or_else(|| SdkError::Protocol("Pendant 缺少通知特征 632de003".into()))?;
            let battery_char = chars
                .iter()
                .find(|c| c.uuid == BAS_BATTERY_LEVEL_UUID)
                .cloned();

            peripheral
                .subscribe(&notify_char)
                .await
                .map_err(|e| SdkError::Ble(format!("订阅 632de003 失败: {e}")))?;
            let stream = peripheral
                .notifications()
                .await
                .map_err(|e| SdkError::Ble(format!("打开 Pendant 通知流失败: {e}")))?;
            Ok::<_, SdkError>((write_char, notify_char, battery_char, stream))
        }
        .await;

        let (write_char, notify_char, battery_char, stream) = match opened {
            Ok(v) => v,
            Err(err) => {
                let _ = tokio::time::timeout(Duration::from_secs(2), peripheral.disconnect()).await;
                return Err(err);
            }
        };

        let write_type = if write_char.properties.contains(CharPropFlags::WRITE) {
            WriteType::WithResponse
        } else {
            WriteType::WithoutResponse
        };

        let (events_tx, _) = broadcast::channel(64);
        let (audio_tx, _) = broadcast::channel(32);
        let msg_tx: Arc<Mutex<Option<mpsc::UnboundedSender<PendantMessage>>>> =
            Arc::new(Mutex::new(None));
        let recording = Arc::new(AtomicBool::new(false));

        let pump_events = events_tx.clone();
        let pump_msg = msg_tx.clone();
        let pump_recording = recording.clone();

        let pump_task = tokio::spawn(async move {
            let mut stream = stream;
            let mut reasm = FragmentReassembler::new();
            while let Some(notif) = stream.next().await {
                if notif.uuid != CHAR_NOTIFY_UUID {
                    continue;
                }
                let Ok(Some(full_bytes)) = reasm.push(&notif.value) else {
                    continue;
                };
                let Ok(msg) = decode_pendant_all_msg(&full_bytes) else {
                    continue;
                };

                if let Some(btn) = msg.button_event {
                    match btn {
                        1 => {
                            let _ = pump_events.send(SdkDeviceEvent::Button {
                                gesture: "single".into(),
                            });
                        }
                        2 => {
                            let _ = pump_events.send(SdkDeviceEvent::Button {
                                gesture: "long_press".into(),
                            });
                        }
                        3 => {
                            let _ = pump_events.send(SdkDeviceEvent::Button {
                                gesture: "double".into(),
                            });
                        }
                        _ => {}
                    }
                }
                if let Some(pct) = msg.battery_percent {
                    let _ = pump_events.send(SdkDeviceEvent::Power(SdkBattery {
                        level: Some(pct),
                        is_charging: msg.battery_charging.unwrap_or(false),
                    }));
                }
                if let Some(st) = msg.device_status.as_ref() {
                    if let Some(rec) = st.is_recording {
                        pump_recording.store(rec, Ordering::Relaxed);
                        let _ = pump_events.send(SdkDeviceEvent::RecordStatus(SdkRecordStatus {
                            is_recording: rec,
                            realtime_enabled: false,
                            session: None,
                            error: None,
                            reason: None,
                        }));
                    }
                }

                if let Ok(guard) = pump_msg.lock() {
                    if let Some(tx) = guard.as_ref() {
                        let _ = tx.send(msg);
                    }
                }
            }
            let _ = pump_events.send(SdkDeviceEvent::Disconnected);
        });

        let device = Arc::new(LimitlessDevice {
            ble_name,
            device_id,
            peripheral,
            write_char,
            notify_char,
            battery_char,
            write_type,
            next_frag_index: AtomicU32::new(1),
            next_req_id: AtomicI64::new(1),
            recording,
            events_tx,
            audio_tx,
            msg_tx,
            keyset: Mutex::new(None),
            op_lock: AsyncMutex::new(()),
            pump_task: Mutex::new(Some(pump_task)),
        });

        let _ = device.sync_time().await;
        Ok(device)
    }
}

pub struct LimitlessDevice {
    ble_name: String,
    device_id: String,
    peripheral: Peripheral,
    write_char: Characteristic,
    notify_char: Characteristic,
    battery_char: Option<Characteristic>,
    write_type: WriteType,
    next_frag_index: AtomicU32,
    next_req_id: AtomicI64,
    recording: Arc<AtomicBool>,
    events_tx: broadcast::Sender<SdkDeviceEvent>,
    audio_tx: broadcast::Sender<SdkAudioChunk>,
    msg_tx: Arc<Mutex<Option<mpsc::UnboundedSender<PendantMessage>>>>,
    keyset: Mutex<Option<AudioKeySet>>,
    op_lock: AsyncMutex<()>,
    pump_task: Mutex<Option<tokio::task::JoinHandle<()>>>,
}

impl LimitlessDevice {
    async fn send_command(&self, cmd: ServerCommand<'_>) -> Result<i64, SdkError> {
        let req_id = self.next_req_id.fetch_add(1, Ordering::Relaxed);
        let payload = encode_server_command(req_id, cmd);
        let index = self.next_frag_index.fetch_add(1, Ordering::Relaxed);
        let frags = fragment_message(index, &payload, DEFAULT_FRAGMENT_PAYLOAD);
        for frag in frags {
            self.peripheral
                .write(&self.write_char, &frag, self.write_type)
                .await
                .map_err(friendly_ble_write_error)?;
        }
        Ok(req_id)
    }

    async fn exchange(
        &self,
        cmd: ServerCommand<'_>,
        matcher: impl Fn(&PendantMessage, i64) -> bool,
    ) -> Result<PendantMessage, SdkError> {
        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .msg_tx
                .lock()
                .map_err(|_| SdkError::Protocol("消息锁异常".into()))?;
            *slot = Some(tx);
        }
        let req_id = match self.send_command(cmd).await {
            Ok(id) => id,
            Err(err) => {
                if let Ok(mut slot) = self.msg_tx.lock() {
                    slot.take();
                }
                return Err(err);
            }
        };

        let out = loop {
            match tokio::time::timeout(CMD_TIMEOUT, rx.recv()).await {
                Ok(Some(msg)) => {
                    if let Some(err) = msg.error_message.as_ref() {
                        if msg.request_id == Some(req_id) {
                            break Err(SdkError::Protocol(format!("Pendant 执行失败: {err}")));
                        }
                    }
                    if matcher(&msg, req_id) {
                        break Ok(msg);
                    }
                }
                Ok(None) => break Err(SdkError::Disconnected),
                Err(_) => break Err(SdkError::Timeout("Limitless Pendant 命令响应超时".into())),
            }
        };

        if let Ok(mut slot) = self.msg_tx.lock() {
            slot.take();
        }
        out
    }

    async fn read_bas_battery(&self) -> Option<u8> {
        let ch = self.battery_char.as_ref()?;
        let val = self.peripheral.read(ch).await.ok()?;
        val.first().copied().map(|v| v.min(100))
    }
}

#[async_trait]
impl RecorderDevice for LimitlessDevice {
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

        let info_msg = self
            .exchange(ServerCommand::GetDeviceInfo, |m, rid| {
                m.device_info.is_some() || m.request_id == Some(rid)
            })
            .await?;
        let info = info_msg.device_info.unwrap_or_default();

        let status_msg = self
            .exchange(ServerCommand::GetDeviceStatus, |m, rid| {
                m.device_status.is_some() || m.request_id == Some(rid)
            })
            .await
            .ok();
        let status = status_msg.and_then(|m| m.device_status);

        if let Some(rec) = status.as_ref().and_then(|s| s.is_recording).or(info.is_recording) {
            self.recording.store(rec, Ordering::Relaxed);
        }

        let mut battery_level = status
            .as_ref()
            .and_then(|s| s.battery_percent)
            .or_else(|| (info.battery_percent > 0).then_some(info.battery_percent.clamp(0, 100) as u8));
        if battery_level.is_none() {
            battery_level = self.read_bas_battery().await;
        }
        let is_charging = status
            .as_ref()
            .and_then(|s| s.is_charging)
            .or(info.is_charging)
            .unwrap_or(false);

        let storage = status.as_ref().and_then(|s| {
            let total_pages = s.total_capture_pages?;
            let free_pages = s.free_capture_pages.unwrap_or(0);
            // 每 FlashPage 约 4KB-16KB 估算为可读 MB（保障不报 0 除错误）
            let total_mb = (u64::from(total_pages) / 64).max(1);
            let free_mb = (u64::from(free_pages) / 64).min(total_mb);
            Some(SdkStorage {
                total_mb,
                free_mb,
                used_mb: total_mb.saturating_sub(free_mb),
            })
        });

        Ok(SdkSnapshot {
            capabilities: capabilities(),
            device_name: self.ble_name.clone(),
            device_id: if info.serial_num.is_empty() {
                self.device_id.clone()
            } else {
                info.serial_num
            },
            fw_version: info.firmware_ver,
            battery: SdkBattery {
                level: battery_level,
                is_charging,
            },
            storage,
            record: SdkRecordStatus {
                is_recording: self.recording.load(Ordering::Relaxed),
                realtime_enabled: false,
                session: None,
                error: None,
                reason: None,
            },
        })
    }

    async fn sync_time(&self) -> Result<Value, SdkError> {
        let _guard = self.op_lock.lock().await;
        let now_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        let _ = self
            .send_command(ServerCommand::SetCurrentTime {
                unix_timestamp_ms: now_ms,
            })
            .await?;
        Ok(json!({ "synced": true }))
    }

    async fn start_record(&self, _duration_secs: Option<u32>) -> Result<SdkRecordStatus, SdkError> {
        let _guard = self.op_lock.lock().await;
        let _ = self
            .exchange(ServerCommand::StartRecording, |m, rid| m.request_id == Some(rid))
            .await?;
        self.recording.store(true, Ordering::Relaxed);
        let status = SdkRecordStatus {
            is_recording: true,
            realtime_enabled: false,
            session: None,
            error: None,
            reason: None,
        };
        let _ = self.events_tx.send(SdkDeviceEvent::RecordStatus(status.clone()));
        Ok(status)
    }

    async fn stop_record(&self) -> Result<SdkRecordStatus, SdkError> {
        let _guard = self.op_lock.lock().await;
        let _ = self
            .exchange(ServerCommand::StopRecording, |m, rid| m.request_id == Some(rid))
            .await?;
        self.recording.store(false, Ordering::Relaxed);
        let status = SdkRecordStatus {
            is_recording: false,
            realtime_enabled: false,
            session: None,
            error: None,
            reason: None,
        };
        let _ = self.events_tx.send(SdkDeviceEvent::RecordStatus(status.clone()));
        Ok(status)
    }

    async fn set_realtime_enabled(&self, _enabled: bool) -> Result<(), SdkError> {
        Ok(())
    }

    async fn list_files(&self) -> Result<Vec<SdkFileEntry>, SdkError> {
        let _guard = self.op_lock.lock().await;
        let info_msg = self
            .exchange(ServerCommand::GetDeviceInfo, |m, rid| {
                m.device_info.is_some() || m.request_id == Some(rid)
            })
            .await?;
        let info = info_msg.device_info.unwrap_or_default();
        if info.newest_flash_page < info.oldest_flash_page || info.newest_flash_page < 0 {
            return Ok(Vec::new());
        }

        let mut entries = Vec::new();
        let mut cursor = info.oldest_flash_page;
        let mut idx = 0u32;
        while cursor <= info.newest_flash_page {
            let end = (cursor + PAGES_PER_BATCH_ENTRY - 1).min(info.newest_flash_page);
            let page_count = (end - cursor + 1) as u64;
            entries.push(SdkFileEntry {
                name: format_page_range_name(cursor, end),
                size: page_count * 4096,
                index: Some(idx),
                created_at: None,
                session: None,
                seq: Some(cursor as u32),
                start_at: None,
                synced: Some(false),
            });
            idx += 1;
            cursor = end + 1;
        }
        Ok(entries)
    }

    async fn download_file(&self, name: &str, dir: &str) -> Result<SdkSavedFile, SdkError> {
        let _guard = self.op_lock.lock().await;
        let (start_idx, end_idx) = parse_page_range_name(name)
            .ok_or_else(|| SdkError::Protocol(format!("非法的 Pendant 页范围文件名: {name}")))?;

        let (tx, mut rx) = mpsc::unbounded_channel();
        {
            let mut slot = self
                .msg_tx
                .lock()
                .map_err(|_| SdkError::Protocol("下载通道锁异常".into()))?;
            *slot = Some(tx);
        }

        if let Err(err) = self
            .send_command(ServerCommand::DownloadFlashPages {
                batch_mode_enabled: true,
                real_time_mode_enabled: false,
            })
            .await
        {
            if let Ok(mut slot) = self.msg_tx.lock() {
                slot.take();
            }
            return Err(err);
        }

        let mut collected_pages = Vec::new();
        loop {
            match tokio::time::timeout(BATCH_IDLE_TIMEOUT, rx.recv()).await {
                Ok(Some(msg)) => {
                    if let Some(sb) = msg.storage_buffer {
                        let sb_idx = sb.index;
                        if sb_idx >= start_idx && sb_idx <= end_idx && !sb.flash_page.is_empty() {
                            collected_pages.push(sb);
                        }
                        if sb_idx >= end_idx {
                            break;
                        }
                    }
                }
                Ok(None) | Err(_) => break,
            }
        }
        if let Ok(mut slot) = self.msg_tx.lock() {
            slot.take();
        }
        let _ = self
            .send_command(ServerCommand::DownloadFlashPages {
                batch_mode_enabled: false,
                real_time_mode_enabled: false,
            })
            .await;

        let active_key = self
            .keyset
            .lock()
            .ok()
            .and_then(|g| g.as_ref().map(|k| k.aes_key));

        let mut opus_packets: Vec<Vec<u8>> = Vec::new();
        let mut first_ts_sec: Option<i64> = None;

        for sb in &collected_pages {
            let page = decode_flash_page(&sb.flash_page)?;
            if first_ts_sec.is_none() && page.absolute_timestamp_ms > 1_577_836_800_000 {
                first_ts_sec = Some((page.absolute_timestamp_ms / 1000) as i64);
            }
            for chunk in page.audio_chunks {
                if !chunk.codec_beamforming_data.is_empty() {
                    opus_packets.push(chunk.codec_beamforming_data);
                } else if !chunk.codec_manual_beamforming_data.is_empty() {
                    opus_packets.push(chunk.codec_manual_beamforming_data);
                } else if let Some(enc) = chunk.encrypted {
                    let key = active_key.ok_or_else(|| {
                        SdkError::Protocol(
                            "该 Pendant 录音已启用硬件加密，请先在 Limitless 设备重置后使用本机推送公钥配对"
                                .into(),
                        )
                    })?;
                    let pkts = decrypt_opus_chunk(
                        &key,
                        &enc.nonce,
                        &enc.ciphertext,
                        &enc.tag,
                        &enc.packet_offsets,
                    )?;
                    opus_packets.extend(pkts);
                }
            }
        }

        if opus_packets.is_empty() {
            return Err(SdkError::Protocol(format!(
                "Pendant 页区间 {start_idx}..={end_idx} 未包含有效 Opus 音频帧"
            )));
        }

        let out_dir = PathBuf::from(dir);
        std::fs::create_dir_all(&out_dir)?;
        let wav_path = out_dir.join(name);
        let refs: Vec<&[u8]> = opus_packets.iter().map(Vec::as_slice).collect();
        let report = raw_opus_packets_to_wav_16k_mono(&refs, &wav_path)?;
        let bytes_written = std::fs::metadata(&wav_path)
            .map(|m| m.len())
            .unwrap_or((report.samples as u64) * 2 + 44);

        Ok(SdkSavedFile {
            path: wav_path,
            bytes_written,
            original_name: name.to_string(),
            device_name: Some(self.ble_name.clone()),
            start_at: first_ts_sec,
            time_synced: Some(first_ts_sec.is_some()),
            parts: Vec::new(),
        })
    }

    async fn delete_file(&self, name: &str) -> Result<(), SdkError> {
        let _guard = self.op_lock.lock().await;
        let (_start_idx, end_idx) = parse_page_range_name(name)
            .ok_or_else(|| SdkError::Protocol(format!("非法的 Pendant 页范围文件名: {name}")))?;
        if end_idx < 0 {
            return Ok(());
        }
        let _ = self
            .exchange(
                ServerCommand::DeleteFlashPage {
                    older_than_or_equal_to_index: end_idx as u32,
                },
                |m, rid| m.request_id == Some(rid),
            )
            .await?;
        Ok(())
    }

    async fn disconnect(&self) -> Result<(), SdkError> {
        if let Ok(mut slot) = self.pump_task.lock() {
            if let Some(handle) = slot.take() {
                handle.abort();
            }
        }
        let _ = self.peripheral.unsubscribe(&self.notify_char).await;
        let _ = tokio::time::timeout(Duration::from_secs(3), self.peripheral.disconnect()).await;
        Ok(())
    }
}
