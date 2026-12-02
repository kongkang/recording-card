//! RECPOINT NOTE session for an already provisioned recorder.
pub mod audio;
mod files;
use std::{collections::HashMap, sync::Arc, time::Duration};

use async_trait::async_trait;
use btleplug::{
    api::{CharPropFlags, Characteristic, Peripheral as _, WriteType},
    platform::Peripheral,
};
use futures::StreamExt;
use reai_ext_sdk::*;
use serde_json::Value;
use tokio::{
    sync::{broadcast, Mutex},
    time::timeout,
};
use uuid::Uuid;

pub const SERVICE: Uuid = Uuid::from_u128(0x00001910_0000_1000_8000_00805f9b34fb);
const TX: Uuid = Uuid::from_u128(0x00002bb1_0000_1000_8000_00805f9b34fb);
const RX: Uuid = Uuid::from_u128(0x00002bb0_0000_1000_8000_00805f9b34fb);
const BATTERY_SERVICE: Uuid = Uuid::from_u128(0x0000180f_0000_1000_8000_00805f9b34fb);
const BATTERY_LEVEL: Uuid = Uuid::from_u128(0x00002a19_0000_1000_8000_00805f9b34fb);
const DEADLINE: Duration = Duration::from_secs(5);
const CAPS: SdkCapabilities = SdkCapabilities {
    device_kind: "recpoint_note",
    display_model: "RECPOINT NOTE",
    realtime_audio: false,
    has_onboard_storage: true,
    has_file_sync: false,
    has_wifi_config: false,
    has_camera_media: false,
    has_physical_record_toggle: true,
    has_remote_record_control: false,
    has_voice_key: false,
    has_mark_button: false,
    has_configurable_buttons: false,
    ota_mode: "none",
};

fn ble(e: btleplug::Error) -> SdkError {
    SdkError::Ble(e.to_string())
}
fn invalid(field: &str) -> SdkError {
    SdkError::Protocol(format!("RECPOINT {field} 响应无效"))
}
fn unsupported<T>(name: &str) -> Result<T, SdkError> {
    Err(SdkError::Unsupported(format!("RECPOINT {name}")))
}

pub struct RecpointDriver;
#[async_trait]
impl RecorderSdkDriver for RecpointDriver {
    fn device_kind(&self) -> &'static str {
        CAPS.device_kind
    }
    fn display_model(&self) -> &'static str {
        CAPS.display_model
    }
    fn default_capabilities(&self) -> SdkCapabilities {
        CAPS
    }
    fn matches_advertisement(
        &self,
        name: Option<&str>,
        _: &[Uuid],
        _: &HashMap<u16, Vec<u8>>,
    ) -> bool {
        name.is_some_and(|s| s.trim().eq_ignore_ascii_case("REC-NOTE9"))
    }
    async fn connect(
        &self,
        p: Peripheral,
        name: String,
    ) -> Result<Arc<dyn RecorderDevice>, SdkError> {
        let result = timeout(Duration::from_secs(20), async {
            if !p.is_connected().await.map_err(ble)? {
                p.connect().await.map_err(ble)?;
            }
            p.discover_services().await.map_err(ble)?;
            let chars = p.characteristics();
            let characteristic = |id, flags| {
                chars
                    .iter()
                    .find(|c| {
                        c.service_uuid == SERVICE && c.uuid == id && c.properties.contains(flags)
                    })
                    .cloned()
                    .ok_or_else(|| invalid("GATT"))
            };
            let tx = characteristic(TX, CharPropFlags::WRITE_WITHOUT_RESPONSE)
                .or_else(|_| characteristic(TX, CharPropFlags::WRITE))?;
            let rx = characteristic(RX, CharPropFlags::NOTIFY)?;
            let mut notifications = p.notifications().await.map_err(ble)?;
            p.subscribe(&rx).await.map_err(ble)?;
            let (events, _) = broadcast::channel(32);
            let (frames, _) = broadcast::channel(1024);
            let sender = frames.clone();
            let emitter = events.clone();
            let pump = tokio::spawn(async move {
                while let Some(n) = notifications.next().await {
                    if n.uuid != RX || n.value.len() < 3 {
                        continue;
                    }
                    if n.value[0] == 2 {
                        let _ = sender.send(n.value);
                        continue;
                    }
                    if n.value[0] != 1 {
                        continue;
                    }
                    let cmd = u16::from_le_bytes([n.value[1], n.value[2]]);
                    // Physical start / stop announcements carry a 32-bit session id.
                    if matches!(cmd, 20 | 23 | 24) && n.value.len() >= 7 {
                        let id = u32::from_le_bytes(n.value[3..7].try_into().unwrap());
                        if cmd != 23 && (id == 0 || n.value.len() < 8) {
                            continue;
                        }
                        let _ = emitter.send(SdkDeviceEvent::RecordStatus(SdkRecordStatus {
                            is_recording: cmd != 23,
                            session: Some(id.to_string()),
                            ..Default::default()
                        }));
                    }
                    let _ = sender.send(n.value);
                }
                let _ = emitter.send(SdkDeviceEvent::Disconnected);
            });
            // Allow the recorder to finish enabling its notification channel.
            tokio::time::sleep(Duration::from_secs(1)).await;
            Ok(Session {
                p: p.clone(),
                name,
                battery_level: chars.into_iter().find(|c| {
                    c.service_uuid == BATTERY_SERVICE
                        && c.uuid == BATTERY_LEVEL
                        && c.properties.contains(CharPropFlags::READ)
                }),
                tx,
                events,
                frames,
                audio: broadcast::channel(1).0,
                requests: Mutex::new(()),
                pump,
            })
        })
        .await
        .map_err(|_| SdkError::Timeout("RECPOINT GATT".into()))
        .and_then(|r| r);
        match result {
            Ok(s) => Ok(Arc::new(s)),
            Err(e) => {
                let _ = timeout(DEADLINE, p.disconnect()).await;
                Err(e)
            }
        }
    }
}
struct Session {
    p: Peripheral,
    name: String,
    battery_level: Option<Characteristic>,
    tx: Characteristic,
    events: broadcast::Sender<SdkDeviceEvent>,
    frames: broadcast::Sender<Vec<u8>>,
    audio: broadcast::Sender<SdkAudioChunk>,
    requests: Mutex<()>,
    pump: tokio::task::JoinHandle<()>,
}
impl Drop for Session {
    fn drop(&mut self) {
        self.pump.abort();
    }
}
impl Session {
    async fn read_command(&self, cmd: u16) -> Result<Vec<u8>, SdkError> {
        let _guard = self.requests.lock().await;
        self.exchange(cmd, &[]).await
    }
    async fn exchange(&self, cmd: u16, payload: &[u8]) -> Result<Vec<u8>, SdkError> {
        let mut replies = self.frames.subscribe();
        let bytes = cmd.to_le_bytes();
        timeout(DEADLINE, async {
            self.p
                .write(
                    &self.tx,
                    &[&[1, bytes[0], bytes[1]][..], payload].concat(),
                    if self.tx.properties.contains(CharPropFlags::WRITE_WITHOUT_RESPONSE) {
                        WriteType::WithoutResponse
                    } else {
                        WriteType::WithResponse
                    },
                )
                .await
                .map_err(ble)?;
            loop {
                let frame = replies
                    .recv()
                    .await
                    .map_err(|e| SdkError::Protocol(e.to_string()))?;
                if frame.first() == Some(&1) && frame.get(1..3) == Some(&bytes) {
                    return Ok(frame);
                }
            }
        })
        .await
        .map_err(|_| {
            SdkError::Timeout(format!(
                "RECPOINT 命令 {cmd}；请确认设备已绑定、已唤醒，并关闭占用连接的客户端"
            ))
        })?
    }
}

#[async_trait]
impl RecorderDevice for Session {
    fn device_name(&self) -> &str {
        &self.name
    }
    fn capabilities(&self) -> SdkCapabilities {
        CAPS
    }
    fn subscribe_events(&self) -> broadcast::Receiver<SdkDeviceEvent> {
        self.events.subscribe()
    }
    fn subscribe_audio(&self) -> broadcast::Receiver<SdkAudioChunk> {
        self.audio.subscribe()
    }
    async fn snapshot(&self) -> Result<SdkSnapshot, SdkError> {
        let info = self.read_command(2).await?;
        if info.len() < 64 {
            return Err(invalid("设备信息"));
        }
        // The 56-byte vendor identity is opaque on this firmware. Use the
        // platform's peripheral identifier, as used for discovery and reconnect.
        let device_id = self.p.id().to_string();
        let version = u32::from_le_bytes([info[60], info[61], info[62], 0]);
        let status = self.read_command(3).await?;
        let state = status.get(3..5).ok_or_else(|| invalid("录音状态"))?;
        let batt = self.read_command(9).await?;
        if batt.len() < 5 || batt[4] > 100 {
            return Err(invalid("电量"));
        }
        let level = if let Some(characteristic) = &self.battery_level {
            timeout(DEADLINE, self.p.read(characteristic))
                .await
                .ok()
                .and_then(Result::ok)
                .and_then(|v| match v.as_slice() {
                    [n] if *n <= 100 => Some(*n),
                    _ => None,
                })
        } else {
            None
        }
        .unwrap_or(batt[4]);
        let disk = self.read_command(6).await?;
        let storage = storage(&disk)?;
        Ok(SdkSnapshot {
            capabilities: CAPS,
            device_name: self.name.clone(),
            device_id,
            fw_version: format!("{}0.{}", char::from(info[59]), version),
            battery: SdkBattery {
                level: Some(level),
                is_charging: batt[3] != 0,
            },
            storage: (storage.total_mb > 0).then_some(storage),
            record: SdkRecordStatus {
                is_recording: state == [3, 16],
                ..Default::default()
            },
        })
    }
    async fn microphone_gain(&self, db: Option<u8>) -> Result<Value, SdkError> {
        let _guard = self.requests.lock().await;
        let mut reply = self.exchange(8, &[1]).await?;
        if let Some(db) = db {
            let requested = match db {
                0 => 0,
                12 => 2,
                _ => return unsupported("已验证的增益档位为 0 和 12 dB"),
            };
            let current = reply.get(3..10).ok_or_else(|| invalid("麦克风设置"))?;
            let mut payload = vec![2];
            payload.extend_from_slice(current);
            payload[4] = requested;
            self.exchange(8, &payload).await?;
            reply = self.exchange(8, &[1]).await?;
        }
        let raw = *reply.get(6).ok_or_else(|| invalid("麦克风增益"))?;
        let level = match raw {
            0 | 1 => 0,
            2..=4 => (raw - 1) * 12,
            _ => return Err(invalid("麦克风增益")),
        };
        if db.is_some_and(|db| level != db) {
            return Err(invalid("增益回读不一致"));
        }
        Ok(serde_json::json!({"gainDb":level}))
    }
    async fn request_hotspot(&self) -> Result<Value, SdkError> {
        let _guard = self.requests.lock().await;
        timeout(
            DEADLINE,
            self.p.write(&self.tx, &[1, 10, 0], WriteType::WithResponse),
        )
        .await
        .map_err(|_| SdkError::Timeout("热点请求".into()))?
        .map_err(ble)?;
        Ok(serde_json::json!({"requested":true, "ready":false}))
    }
    async fn sync_time(&self) -> Result<Value, SdkError> {
        unsupported("校时")
    }
    async fn start_record(&self, _: Option<u32>) -> Result<SdkRecordStatus, SdkError> {
        unsupported("请用机身按键开始录音")
    }
    async fn stop_record(&self) -> Result<SdkRecordStatus, SdkError> {
        unsupported("请用机身按键停止录音")
    }
    async fn mark(&self) -> Result<Value, SdkError> {
        unsupported("打点")
    }
    async fn set_realtime_enabled(&self, enabled: bool) -> Result<(), SdkError> {
        if enabled {
            unsupported("实时音频")
        } else {
            Ok(())
        }
    }
    async fn list_files(&self) -> Result<Vec<SdkFileEntry>, SdkError> {
        self.directory().await
    }
    async fn download_file(&self, name: &str, dir: &str) -> Result<SdkSavedFile, SdkError> {
        self.fetch(name, dir).await
    }
    async fn delete_file(&self, _: &str) -> Result<(), SdkError> {
        unsupported("删除文件")
    }
    async fn disconnect(&self) -> Result<(), SdkError> {
        self.pump.abort();
        self.p.disconnect().await.map_err(ble)
    }
}
fn storage(frame: &[u8]) -> Result<SdkStorage, SdkError> {
    if frame.len() < 11 {
        return Err(invalid("存储"));
    }
    let total = u64::from(u32::from_le_bytes(frame[3..7].try_into().unwrap()));
    let free = u64::from(u32::from_le_bytes(frame[7..11].try_into().unwrap()));
    if free > total {
        return Err(invalid("存储"));
    }
    Ok(SdkStorage {
        total_mb: total / 1024,
        used_mb: (total - free) / 1024,
        free_mb: free / 1024,
    })
}
