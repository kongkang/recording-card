//! card_bridge —— 统一硬件桥（C ABI 单一入口），同时驱动三款自研蓝牙硬件：
//! - 录音卡 V2（`reai-card-sdk` v0.0.8，广播前缀 `DYJV2_`，IMA-ADPCM 16kHz）
//! - 点一机 V1（`reai-dyj-sdk` v0.1.x，广播前缀 `DYJ_`，AMR-WB 16kHz + 相机媒体 + SoftAP）
//! - 语音 AI 键盘 V2.1（`reai-board-sdk` v0.3.x，广播前缀 `REAI_VB_`，mSBC 16kHz Timeline Lease）
//!
//! 对上层 Dart 保持完全一致的 JSON 回调协议与 16kHz 单声道 i16 PCM 实时流契约。

pub mod amr_transcode;
pub mod capabilities;
pub mod card_v2_ble;
pub mod dyj_v1_session;
pub mod legacy_upgrade;

use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, c_void, CStr, CString};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine as _;
use btleplug::api::{
    Central as _, CentralEvent, Manager as _, Peripheral as _, PeripheralProperties, ScanFilter,
};
use futures::StreamExt;
use capabilities::{classify_ble_advertisement, DeviceKind};
use dyj_v1_session::{parse_dyj_audio_filename, version_code_from_semver, DyjV1Session};
use reai_ae20_sdk::Ae20SdkDriver;
use reai_ext_sdk::{RecorderDevice, RecorderSdkDriver, SdkDeviceEvent};
use reai_feishu_sdk::FeishuSdkDriver;
use reai_iflytek_sdk::IflytekSdkDriver;
use reai_limitless_sdk::LimitlessSdkDriver;
use reai_omi_sdk::OmiSdkDriver;
use reai_pocket_sdk::PocketSdkDriver;
use reai_board_sdk::kernel::audio::{
    AudioFrame, AudioStreamAction, AudioStreamScope, AudioTransport,
};
use reai_board_sdk::kernel::sink::AudioFrameSink;
use reai_board_sdk::{BoardConfig, BoardDevice, BoardEvent};
use card_v2_ble::CardV2ConnectOutcome;
use reai_card_sdk::{
    ButtonGesture, ControlAction, ControlInput, DeviceEvent as CardV2Event, DfuPackage,
    DisplayShowRequest, DyjDevice as CardV2Device, OtaInfo, OtaModule, SdkError as CardSdkError,
    SwitchPosition, DISPLAY_BITMAP_BYTES, DISPLAY_TIMEOUT_MAX_MS, NUS_SERVICE_UUID,
};
use reai_dyj_sdk::{
    ApClient as DyjV1ApClient, DeviceEvent as DyjV1Event, SdkError as DyjV1SdkError,
    ServerClient as DyjV1ServerClient,
};
use serde_json::{json, Value};

/// Dart 注册的回调：`fn(user_data, json_utf8_ptr)`。
type Callback = extern "C" fn(user_data: *mut c_void, json: *const c_char);

#[derive(Clone, Debug)]
struct CachedScanEntry<Id = btleplug::platform::PeripheralId> {
    name: String,
    kind: DeviceKind,
    peripheral_id: Option<Id>,
}

fn resolve_cached_peripheral_id<Id: Clone>(
    cache: &HashMap<String, CachedScanEntry<Id>>,
    id: &str,
    name: Option<&str>,
    kind: DeviceKind,
) -> Option<Id> {
    let trimmed_name = name.map(str::trim).filter(|s| !s.is_empty());
    if !id.is_empty() {
        if let Some(entry) = cache.get(id) {
            let name_ok = match trimmed_name {
                Some(n) => entry.name.trim().is_empty() || entry.name.trim() == n,
                None => true,
            };
            if entry.kind == kind && name_ok {
                if let Some(pid) = &entry.peripheral_id {
                    return Some(pid.clone());
                }
            }
        }
    }
    if let Some(target_name) = trimmed_name {
        for entry in cache.values() {
            if entry.kind == kind && entry.name.trim() == target_name {
                if let Some(pid) = &entry.peripheral_id {
                    return Some(pid.clone());
                }
            }
        }
    }
    None
}

#[derive(Clone, Debug)]
struct BoardPcmChunk {
    samples: Vec<i16>,
    sample_rate: u32,
    channels: u8,
    discontinuous: bool,
}

struct BoardAudioForwarder {
    tx: tokio::sync::broadcast::Sender<BoardPcmChunk>,
}

impl AudioFrameSink for BoardAudioForwarder {
    fn on_audio_frame(&self, frame: AudioFrame<'_>) {
        if frame.pcm.is_empty() {
            return;
        }
        let samples: Vec<i16> = frame
            .pcm
            .iter()
            .map(|&s| (s.clamp(-1.0, 1.0) * 32767.0) as i16)
            .collect();
        let _ = self.tx.send(BoardPcmChunk {
            samples,
            sample_rate: frame.sample_rate,
            channels: frame.channels,
            discontinuous: frame.discontinuity(),
        });
    }
}

#[derive(Clone, Debug, Default)]
struct DyjV1CachedMeta {
    device_id: Option<String>,
    fw_version: String,
    fw_version_code: u64,
    feature_bits: Option<u64>,
    model: String,
    saved_ssids: Vec<String>,
    tts_supported: Option<bool>,
}

impl DyjV1CachedMeta {
    fn record_saved_ssid(&mut self, ssid: &str) {
        let trimmed = ssid.trim();
        if trimmed.is_empty() {
            return;
        }
        if !self.saved_ssids.iter().any(|s| s == trimmed) {
            self.saved_ssids.push(trimmed.to_string());
        }
    }

    fn remove_saved_ssid(&mut self, ssid: &str) {
        let trimmed = ssid.trim();
        self.saved_ssids.retain(|s| s != trimmed);
    }
}

#[derive(Clone)]
enum ActiveDevice {
    CardV2 {
        device: CardV2Device,
        peripheral: btleplug::platform::Peripheral,
        name: String,
    },
    CardV2DfuRecovery {
        id: String,
        name: String,
    },
    DyjV1 {
        device: Arc<DyjV1Session>,
        name: String,
        meta: Arc<Mutex<DyjV1CachedMeta>>,
        realtime_active: Arc<AtomicBool>,
    },
    BoardV21 {
        board: Arc<BoardDevice>,
        name: String,
        audio_tx: tokio::sync::broadcast::Sender<BoardPcmChunk>,
        recording: Arc<AtomicBool>,
        cached_info: Arc<Mutex<Option<reai_board_sdk::kernel::event::DeviceInfo>>>,
    },
    External {
        kind: DeviceKind,
        device: Arc<dyn RecorderDevice>,
        name: String,
    },
}

impl ActiveDevice {
    fn kind(&self) -> DeviceKind {
        match self {
            Self::CardV2 { .. } | Self::CardV2DfuRecovery { .. } => DeviceKind::CardV2,
            Self::DyjV1 { .. } => DeviceKind::DyjV1,
            Self::BoardV21 { .. } => DeviceKind::BoardV21,
            Self::External { kind, .. } => *kind,
        }
    }
}

struct BridgeState {
    runtime: tokio::runtime::Runtime,
    device: tokio::sync::Mutex<Option<ActiveDevice>>,
    connecting_peripheral: Mutex<Option<btleplug::platform::Peripheral>>,
    scan_adapter: tokio::sync::Mutex<Option<btleplug::platform::Adapter>>,
    scan_cache: Mutex<HashMap<String, CachedScanEntry>>,
    event_pump: tokio::sync::Mutex<Option<tokio::task::JoinHandle<()>>>,
    last_device_id: Mutex<Option<String>>,
    last_card_v2_target: Mutex<Option<(String, String)>>,
    realtime_stop: Mutex<Option<tokio::sync::oneshot::Sender<()>>>,
    board_lease_seq: AtomicU32,
    fg_ops_in_flight: AtomicUsize,
    wifi_or_sd_epoch: AtomicU64,
    events: Mutex<EventFeed>,
}

pub(crate) struct ForegroundOpGuard<'a>(&'a AtomicUsize);

impl<'a> ForegroundOpGuard<'a> {
    pub(crate) fn enter(counter: &'a AtomicUsize) -> Self {
        counter.fetch_add(1, Ordering::SeqCst);
        Self(counter)
    }
}

impl Drop for ForegroundOpGuard<'_> {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::SeqCst);
    }
}

pub(crate) fn command_counts_as_fg_op(kind: &str) -> bool {
    !matches!(
        kind,
        "events.pull" | "link.ping" | "realtime.close" | "transcode"
    )
}

pub(crate) fn command_touches_wifi_or_sd(kind: &str, payload: &Value) -> bool {
    if kind == "wifi.credentials" {
        let passive = payload
            .get("passive")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        return !passive;
    }
    matches!(
        kind,
        "connect"
            | "disconnect"
            | "files"
            | "download"
            | "file.takeOldest"
            | "takeOldest"
            | "deleteFile"
            | "realtime.open"
            | "sync.start"
            | "sync.status"
    ) || kind.starts_with("wifi.")
        || kind.starts_with("ota.")
        || kind.starts_with("record")
        || kind.starts_with("ap.")
}

pub(crate) fn can_start_lazy_v2_bootstrap(
    fg_ops_in_flight: &AtomicUsize,
    realtime_active: bool,
) -> bool {
    !realtime_active && fg_ops_in_flight.load(Ordering::SeqCst) == 0
}

pub(crate) fn can_close_lazy_v2_bootstrap_wifi(
    was_open: bool,
    epoch_before_open: u64,
    fg_ops_in_flight: &AtomicUsize,
    wifi_or_sd_epoch: &AtomicU64,
    realtime_active: bool,
    is_recording: bool,
) -> bool {
    !was_open
        && !realtime_active
        && !is_recording
        && fg_ops_in_flight.load(Ordering::SeqCst) == 0
        && wifi_or_sd_epoch.load(Ordering::SeqCst) == epoch_before_open
}

/// 事件队列：单调递增 seq + 最近 N 条，Dart 侧用 seq 做增量读（零蓝牙开销）。
struct EventFeed {
    seq: u64,
    items: std::collections::VecDeque<Value>,
}

impl EventFeed {
    fn new() -> Self {
        Self {
            seq: 0,
            items: std::collections::VecDeque::new(),
        }
    }

    fn push(&mut self, value: Value) {
        self.seq += 1;
        self.items.push_back(json!({"seq": self.seq, "event": value}));
        while self.items.len() > 64 {
            self.items.pop_front();
        }
    }

    fn clear_items_keep_seq(&mut self) {
        self.items.clear();
    }

    fn since(&self, after: u64) -> Value {
        let items: Vec<Value> = self
            .items
            .iter()
            .filter(|item| {
                item.get("seq")
                    .and_then(Value::as_u64)
                    .map(|s| s > after)
                    .unwrap_or(false)
            })
            .cloned()
            .collect();
        json!({"seq": self.seq, "events": items})
    }
}

static STATE: OnceLock<BridgeState> = OnceLock::new();
static VERSION: &str = concat!(
    "card_bridge/",
    env!("CARGO_PKG_VERSION"),
    " card-v2/0.0.8 dyj-v1/0.1 board-v21/0.3 omi/0.1 feishu/0.1 iflytek/0.1 ae20/0.1 pocket/0.1 limitless/0.1"
);

/// Android 直连 logcat 的零依赖检查点输出（不经 log crate，绕开 logger 初始化问题）。
#[cfg(target_os = "android")]
mod alog {
    use std::ffi::{c_char, CString};

    #[link(name = "log")]
    extern "C" {
        fn __android_log_print(
            prio: i32,
            tag: *const c_char,
            fmt: *const c_char,
            ...
        ) -> i32;
    }

    pub fn info(msg: &str) {
        let tag = CString::new("card_bridge").unwrap_or_default();
        let fmt = CString::new("%s").unwrap_or_default();
        let msg = CString::new(msg.replace('\0', " ")).unwrap_or_default();
        unsafe {
            __android_log_print(4, tag.as_ptr(), fmt.as_ptr(), msg.as_ptr());
        }
    }
}

#[cfg(not(target_os = "android"))]
mod alog {
    pub fn info(_msg: &str) {}
}

fn state() -> &'static BridgeState {
    STATE.get_or_init(|| BridgeState {
        runtime: tokio::runtime::Builder::new_multi_thread()
            .worker_threads(3)
            .on_thread_start(ensure_jvm_thread_attached)
            .enable_all()
            .build()
            .expect("tokio runtime"),
        device: tokio::sync::Mutex::new(None),
        connecting_peripheral: Mutex::new(None),
        scan_adapter: tokio::sync::Mutex::new(None),
        scan_cache: Mutex::new(HashMap::new()),
        event_pump: tokio::sync::Mutex::new(None),
        last_device_id: Mutex::new(None),
        last_card_v2_target: Mutex::new(None),
        realtime_stop: Mutex::new(None),
        board_lease_seq: AtomicU32::new(1),
        fg_ops_in_flight: AtomicUsize::new(0),
        wifi_or_sd_epoch: AtomicU64::new(0),
        events: Mutex::new(EventFeed::new()),
    })
}

fn emit_raw(cb: Callback, user_data: usize, value: Value) {
    let json = CString::new(value.to_string()).expect("no NUL in json");
    cb(user_data as *mut c_void, json.into_raw());
}

#[derive(Debug)]
struct BridgeError {
    message: String,
    detail: Option<Value>,
}

impl From<CardSdkError> for BridgeError {
    fn from(e: CardSdkError) -> Self {
        Self {
            message: e.to_string(),
            detail: None,
        }
    }
}

impl From<DyjV1SdkError> for BridgeError {
    fn from(e: DyjV1SdkError) -> Self {
        let message = match &e {
            DyjV1SdkError::Disconnected { .. } => CardSdkError::Disconnected.to_string(),
            DyjV1SdkError::Device { code: 3001, msg } => {
                format!("点一机忙碌或存储空间不足（3001）：{msg}")
            }
            DyjV1SdkError::Device { code: 3003, msg } => {
                format!("点一机尚未连接 Wi-Fi（3003）：{msg}")
            }
            DyjV1SdkError::Device { code: 3401, msg } => {
                format!("点一机需要开启系统定位开关后才能扫描 Wi-Fi（3401）：{msg}")
            }
            _ => e.to_string(),
        };
        Self {
            message,
            detail: None,
        }
    }
}

impl From<reai_ext_sdk::SdkError> for BridgeError {
    fn from(e: reai_ext_sdk::SdkError) -> Self {
        Self {
            message: e.to_string(),
            detail: None,
        }
    }
}

impl From<String> for BridgeError {
    fn from(message: String) -> Self {
        Self {
            message,
            detail: None,
        }
    }
}

impl BridgeError {
    fn disconnected() -> Self {
        Self {
            message: CardSdkError::Disconnected.to_string(),
            detail: None,
        }
    }
}

#[derive(Clone, Copy)]
struct Emitter {
    cb: Callback,
    user_data: usize,
}

impl Emitter {
    fn progress(&self, value: Value) {
        emit_raw(
            self.cb,
            self.user_data,
            json!({"ok": true, "progress": value, "final": false}),
        );
    }

    fn ok(&self, value: Value) {
        emit_raw(
            self.cb,
            self.user_data,
            json!({"ok": true, "data": value, "final": true}),
        );
    }

    fn fail(&self, error: impl std::fmt::Display) {
        emit_raw(
            self.cb,
            self.user_data,
            json!({"ok": false, "error": error.to_string(), "final": true}),
        );
    }

    fn fail_detail(&self, message: String, detail: Option<Value>) {
        emit_raw(
            self.cb,
            self.user_data,
            json!({"ok": false, "error": message, "detail": detail, "final": true}),
        );
    }
}

// ── C ABI ───────────────────────────────────────────────────

#[no_mangle]
pub extern "C" fn card_bridge_version() -> *const c_char {
    static V: OnceLock<CString> = OnceLock::new();
    V.get_or_init(|| CString::new(VERSION).expect("no NUL"))
        .as_ptr()
}

/// # Safety
/// `ptr` 必须是本库 `CString::into_raw` 交出且尚未释放的指针。
#[no_mangle]
pub unsafe extern "C" fn card_bridge_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

/// # Safety
/// `cb` 必须是有效的 Dart NativeCallable 入口；`kind` / `payload` 为合法 C 字符串。
#[no_mangle]
pub unsafe extern "C" fn card_bridge_command(
    kind: *const c_char,
    payload: *const c_char,
    cb: Callback,
    user_data: *mut c_void,
) {
    let kind = cstr(kind);
    let payload: Value = if payload.is_null() {
        Value::Null
    } else {
        serde_json::from_str(&cstr(payload)).unwrap_or(Value::Null)
    };
    let emitter = Emitter {
        cb,
        user_data: user_data as usize,
    };
    state().runtime.spawn(async move {
        if let Err(error) = dispatch(&kind, payload, emitter).await {
            if error.detail.is_some() {
                emitter.fail_detail(error.message, error.detail);
            } else {
                emitter.fail(error.message);
            }
        }
    });
}

// ── 命令分发 ────────────────────────────────────────────────

async fn dispatch(kind: &str, payload: Value, out: Emitter) -> Result<(), BridgeError> {
    let _fg_guard = command_counts_as_fg_op(kind)
        .then(|| ForegroundOpGuard::enter(&state().fg_ops_in_flight));
    if command_touches_wifi_or_sd(kind, &payload) {
        state().wifi_or_sd_epoch.fetch_add(1, Ordering::SeqCst);
    }
    match kind {
        "scan" => {
            let timeout = payload
                .get("timeoutMs")
                .and_then(Value::as_u64)
                .unwrap_or(5000);
            let devices = unified_scan(Duration::from_millis(timeout)).await?;
            out.ok(Value::Array(devices));
        }
        "connect" => out.ok(connect_device(payload).await?),
        "disconnect" => {
            state()
                .last_card_v2_target
                .lock()
                .expect("card v2 target lock")
                .take();
            out.ok(release_device().await);
        }
        "snapshot" => {
            let active = active_device().await?;
            out.ok(snapshot_device(&active).await?);
        }
        "record" => {
            let action = payload
                .get("action")
                .and_then(Value::as_str)
                .unwrap_or("toggle");
            let active = active_device().await?;
            out.ok(record_action(&active, action).await?);
        }
        "record.start" => {
            let duration_secs = payload
                .get("durationSecs")
                .or_else(|| payload.get("duration"))
                .and_then(Value::as_u64)
                .map(|v| v.min(u32::MAX as u64) as u32);
            let segment_min = payload
                .get("segmentMin")
                .or_else(|| payload.get("segment_min"))
                .and_then(Value::as_u64)
                .filter(|&v| v > 0);
            let active = active_device().await?;
            out.ok(record_start(&active, duration_secs, segment_min).await?);
        }
        "record.stop" => {
            let active = active_device().await?;
            out.ok(record_stop(&active).await?);
        }
        "mark" => {
            let active = active_device().await?;
            out.ok(record_mark(&active).await?);
        }
        "events.pull" => {
            let after = payload.get("after").and_then(Value::as_u64).unwrap_or(0);
            let feed = state().events.lock().expect("events lock");
            out.ok(feed.since(after));
        }
        "realtime.open" => realtime_open(out).await?,
        "realtime.close" => {
            let stop = state().realtime_stop.lock().expect("realtime lock").take();
            if let Some(stop) = stop {
                let _ = stop.send(());
            }
            out.ok(json!({"closed": true}));
        }
        "files" => {
            let active = active_device().await?;
            out.ok(list_device_files(&active).await?);
        }
        "download" => {
            let name = str_field(&payload, "name");
            let dir = str_field(&payload, "dir");
            let keep = payload
                .get("keep")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let active = active_device().await?;
            out.ok(download_device_file(&active, &name, &dir, keep, Some(out)).await?);
        }
        "file.takeOldest" | "takeOldest" => {
            let dir = str_field(&payload, "dir");
            let active = active_device().await?;
            out.ok(take_oldest_device_file(&active, &dir, Some(out)).await?);
        }
        "deleteFile" => {
            let name = str_field(&payload, "name");
            let active = active_device().await?;
            out.ok(delete_device_file(&active, &name).await?);
        }
        "camera.list" => {
            let active = active_device().await?;
            out.ok(camera_list(&active).await?);
        }
        "camera.sync" => {
            let dir = str_field(&payload, "dir");
            let server_origin = payload
                .get("serverOrigin")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let active = active_device().await?;
            out.ok(camera_sync(&active, &dir, server_origin.as_deref()).await?);
        }
        "camera_capture_and_fetch" => {
            let dir = str_field(&payload, "dir");
            let server_origin = payload
                .get("serverOrigin")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let active = active_device().await?;
            out.ok(camera_capture_and_fetch(&active, &dir, server_origin.as_deref()).await?);
        }
        "dyj_button_status" => {
            let active = active_device().await?;
            out.ok(dyj_button_status(&active).await?);
        }
        "dyj_led_hint" => {
            let mode = str_field(&payload, "mode");
            let active = active_device().await?;
            out.ok(dyj_led_hint(&active, &mode).await?);
        }
        "card_controls.get" => {
            let active = active_device().await?;
            out.ok(card_controls_get(&active).await?);
        }
        "card_controls.set" => {
            let active = active_device().await?;
            out.ok(card_controls_set(&active, &payload).await?);
        }
        "device.config.get" | "device.get_config" => {
            let active = active_device().await?;
            out.ok(device_config_get(&active, &payload).await?);
        }
        "device.config.set" | "device.set_config" => {
            let active = active_device().await?;
            out.ok(device_config_set(&active, &payload).await?);
        }
        "device.config.del" | "device.del_config" => {
            let active = active_device().await?;
            out.ok(device_config_del(&active, &payload).await?);
        }
        "card_display.show" => {
            let active = active_device().await?;
            out.ok(card_display_show(&active, &payload).await?);
        }
        "card_display.clear" => {
            let active = active_device().await?;
            out.ok(card_display_clear(&active).await?);
        }
        "device.restart" => {
            let active = active_device().await?;
            out.ok(device_restart(&active).await?);
        }
        "device.shutdown" => {
            let active = active_device().await?;
            out.ok(device_shutdown(&active).await?);
        }
        "dyj_tts_speak" => {
            let text = str_field(&payload, "text");
            let interrupt = payload.get("interrupt").and_then(Value::as_bool);
            let active = active_device().await?;
            out.ok(dyj_tts_speak(&active, &text, interrupt).await?);
        }
        "link.ping" => {
            let active = active_device_raw().await?;
            out.ok(link_ping(&active).await?);
        }
        "mic.gain" => {
            let db = payload.get("gainDb").map(|v| v.as_u64().and_then(|n| u8::try_from(n).ok())
                .ok_or_else(|| BridgeError::from("gainDb 需要整数".to_string()))).transpose()?;
            match active_device().await? {
                ActiveDevice::External {device,..} => out.ok(device.microphone_gain(db).await?),
                _ => return Err(BridgeError::from("设备没有此增益接口".to_string())),
            }
        }
        "wifi.scan" => {
            let active = active_device().await?;
            out.ok(wifi_scan(&active).await?);
        }
        "wifi.connect" => {
            let ssid = str_field(&payload, "ssid");
            let password = str_field(&payload, "password");
            let active = active_device().await?;
            out.ok(wifi_connect(&active, &ssid, &password).await?);
        }
        "wifi.open" => {
            let active = active_device().await?;
            out.ok(wifi_open(&active).await?);
        }
        "wifi.close" => {
            let active = active_device().await?;
            out.ok(wifi_close(&active).await?);
        }
        "wifi.credentials" => {
            let passive = payload
                .get("passive")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            let active = active_device().await?;
            out.ok(wifi_credentials(&active, passive).await?);
        }
        "wifi.forget" => {
            let ssid = str_field(&payload, "ssid");
            let active = active_device().await?;
            out.ok(wifi_forget(&active, &ssid).await?);
        }
        "sync.start" => {
            let active = active_device().await?;
            out.ok(sync_start(&active).await?);
        }
        "sync.status" => {
            let active = active_device().await?;
            out.ok(sync_status(&active).await?);
        }
        "upload.setUrl" => {
            let url = str_field(&payload, "url");
            let active = active_device().await?;
            out.ok(upload_set_url(&active, &url).await?);
        }
        "ap.start" => {
            let ssid = payload
                .get("ssid")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let password = payload
                .get("password")
                .and_then(Value::as_str)
                .map(str::to_owned);
            let active = active_device().await?;
            out.ok(ap_start(&active, ssid.as_deref(), password.as_deref()).await?);
        }
        "ap.stop" => {
            let active = active_device().await?;
            out.ok(ap_stop(&active).await?);
        }
        "ap.files" => {
            let host = payload
                .get("host")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(reai_card_sdk::AP_DEFAULT_IP);
            let port = payload
                .get("port")
                .and_then(Value::as_u64)
                .and_then(|v| u16::try_from(v).ok())
                .unwrap_or(reai_card_sdk::AP_DEFAULT_PORT);
            let page_size = payload
                .get("pageSize")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok())
                .filter(|&v| v > 0)
                .unwrap_or(100);
            out.ok(ap_list_files(host, port, page_size).await?);
        }
        "ap.download" => {
            let name = str_field(&payload, "name");
            let dir = str_field(&payload, "dir");
            let host = payload
                .get("host")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(reai_card_sdk::AP_DEFAULT_IP);
            let port = payload
                .get("port")
                .and_then(Value::as_u64)
                .and_then(|v| u16::try_from(v).ok())
                .unwrap_or(reai_card_sdk::AP_DEFAULT_PORT);
            let expected_size = payload.get("expectedSize").and_then(Value::as_u64);
            let delete_after_verify = payload
                .get("deleteAfterVerify")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            out.ok(
                ap_download_verified(
                    host,
                    port,
                    &name,
                    &dir,
                    expected_size,
                    delete_after_verify,
                    Some(out),
                )
                .await?,
            );
        }
        "time.sync" => {
            let active = active_device().await?;
            out.ok(time_sync(&active).await?);
        }
        "transcode" => {
            let src = str_field(&payload, "apm");
            let wav = str_field(&payload, "wav");
            let source_sample_rate_hz = payload
                .get("sourceSampleRateHz")
                .and_then(Value::as_f64)
                .filter(|r| r.is_finite() && (8_000.0..=48_000.0).contains(r));
            let src_path = Path::new(&src);
            let wav_path = Path::new(&wav);
            use tokio::io::AsyncReadExt as _;
            let source = tokio::fs::File::open(src_path).await.map_err(|e| BridgeError::from(e.to_string()))?;
            let mut head = Vec::with_capacity(16);
            source.take(16).read_to_end(&mut head).await.map_err(|e| BridgeError::from(e.to_string()))?;
            let lower = src_path
                .extension()
                .and_then(|e| e.to_str())
                .map(str::to_ascii_lowercase)
                .unwrap_or_default();
            if amr_transcode::is_amr_wb_file(src_path, &head) {
                let result = amr_transcode::amr_wb_to_wav(src_path, wav_path).await?;
                out.ok(json!({
                    "path": wav,
                    "samples": result.samples,
                    "durationSecs": result.duration_secs,
                }));
            } else if lower == "avo" || lower == "ogg" || lower == "opus" || head.starts_with(b"OggS") {
                let src_owned = src_path.to_path_buf();
                let wav_owned = wav_path.to_path_buf();
                let result = tokio::task::spawn_blocking(move || {
                    if lower == "avo" {
                        reai_recpoint_sdk::audio::decode_avo(&src_owned, &wav_owned)
                    } else {
                        reai_ext_sdk::audio::ogg_opus_to_wav_16k_mono(&src_owned, &wav_owned)
                    }
                })
                .await
                .map_err(|e| BridgeError::from(format!("音频解码任务失败: {e}")))??;
                out.ok(json!({
                    "path": wav,
                    "samples": result.samples,
                    "durationSecs": result.duration_secs,
                }));
            } else if lower == "wav" || head.starts_with(b"RIFF") {
                let src_owned = src_path.to_path_buf();
                let wav_owned = wav_path.to_path_buf();
                let result = tokio::task::spawn_blocking(move || {
                    reai_ext_sdk::audio::wav_to_16k_mono(&src_owned, &wav_owned)
                })
                .await
                .map_err(|e| BridgeError::from(format!("音频重采样任务失败: {e}")))??;
                out.ok(json!({
                    "path": wav,
                    "samples": result.samples,
                    "durationSecs": result.duration_secs,
                }));
            } else if lower == "sbc" || (lower != "apm" && head.first() == Some(&0x9c)) {
                let src_owned = src_path.to_path_buf();
                let wav_owned = wav_path.to_path_buf();
                let result = tokio::task::spawn_blocking(move || {
                    reai_ext_sdk::sbc::sbc_to_wav_16k_mono(&src_owned, &wav_owned)
                })
                .await
                .map_err(|e| BridgeError::from(format!("SBC 音频解码任务失败: {e}")))??;
                out.ok(json!({
                    "path": wav,
                    "samples": result.samples,
                    "durationSecs": result.duration_secs,
                }));
            } else if let Some(src_hz) =
                source_sample_rate_hz.filter(|r| (*r - f64::from(reai_card_sdk::SAMPLE_RATE_HZ)).abs() >= 1.0)
            {
                let src_owned = src_path.to_path_buf();
                let wav_owned = wav_path.to_path_buf();
                let (sample_count, duration_secs) = tokio::task::spawn_blocking(move || -> Result<(usize, f64), BridgeError> {
                    let adpcm = std::fs::read(&src_owned)
                        .map_err(|e| BridgeError::from(format!("读取 APM 失败: {e}")))?;
                    let decoded = reai_card_sdk::AdpcmDecoder::new().decode(&adpcm);
                    let resampled = resample_mono_i16(
                        &decoded,
                        src_hz,
                        f64::from(reai_card_sdk::SAMPLE_RATE_HZ),
                    );
                    let wav_data = reai_card_sdk::wav_bytes(&resampled, reai_card_sdk::SAMPLE_RATE_HZ);
                    if let Some(parent) = wav_owned.parent() {
                        if !parent.as_os_str().is_empty() {
                            std::fs::create_dir_all(parent)
                                .map_err(|e| BridgeError::from(format!("创建 WAV 目录失败: {e}")))?;
                        }
                    }
                    std::fs::write(&wav_owned, wav_data)
                        .map_err(|e| BridgeError::from(format!("写入 WAV 失败: {e}")))?;
                    let count = resampled.len();
                    let dur = count as f64 / f64::from(reai_card_sdk::SAMPLE_RATE_HZ);
                    Ok((count, dur))
                })
                .await
                .map_err(|e| BridgeError::from(format!("APM 重采样任务失败: {e}")))??;
                out.ok(json!({
                    "path": wav,
                    "samples": sample_count,
                    "durationSecs": duration_secs,
                }));
            } else {
                let result = reai_card_sdk::apm_to_wav(src_path, wav_path).await?;
                out.ok(json!({
                    "path": result.path.to_string_lossy(),
                    "samples": result.samples,
                    "durationSecs": result.duration_secs(),
                }));
            }
        }
        "ota.info" => out.ok(ota_info(&payload).await?),
        "ota.main" => ota_main(payload, out).await?,
        "ota.wifi" => ota_wifi(payload, out).await?,
        "legacy_upgrade_open" => {
            let adapter = scan_adapter().await?;
            out.ok(legacy_upgrade::open_session(&adapter, &payload).await?);
        }
        "legacy_upgrade_scan_wifi" => out.ok(legacy_upgrade::scan_wifi().await?),
        "legacy_upgrade_connect_wifi" => out.ok(legacy_upgrade::connect_wifi(&payload).await?),
        "legacy_upgrade_run_ota" => {
            let stream_out = out;
            match legacy_upgrade::run_ota(&payload, &|p| stream_out.progress(p)).await {
                Ok(data) => out.ok(data),
                Err(err) => out.fail(err.message),
            }
        }
        "legacy_upgrade_close" => out.ok(legacy_upgrade::close_session().await),
        other if other.starts_with("dyj.") => {
            out.ok(dispatch_dyj_v1_command(other, &payload).await?);
        }
        other => {
            return Err(BridgeError::from(format!("unknown command: {other}")));
        }
    }
    Ok(())
}

// ── 统一扫描与连接 ────────────────────────────────────────────

pub(crate) fn is_dead_adapter_error(msg: &str) -> bool {
    msg.contains("Channel closed") || msg.contains("Adapter failed to connect")
}

async fn create_ble_adapter() -> Result<btleplug::platform::Adapter, BridgeError> {
    let manager = btleplug::platform::Manager::new()
        .await
        .map_err(|e| BridgeError::from(format!("BLE unavailable: {e}")))?;
    let adapter = manager
        .adapters()
        .await
        .map_err(|e| BridgeError::from(format!("BLE adapters failed: {e}")))?
        .into_iter()
        .next()
        .ok_or_else(|| BridgeError::from("no Bluetooth adapter available".to_string()))?;
    Ok(adapter)
}

async fn is_adapter_healthy(adapter: &btleplug::platform::Adapter) -> bool {
    matches!(
        tokio::time::timeout(Duration::from_millis(800), adapter.adapter_state()).await,
        Ok(Ok(_))
    )
}

async fn invalidate_scan_adapter() {
    *state().scan_adapter.lock().await = None;
    state().scan_cache.lock().expect("scan cache lock").clear();
}

async fn scan_adapter() -> Result<btleplug::platform::Adapter, BridgeError> {
    let mut guard = state().scan_adapter.lock().await;
    if let Some(existing) = guard.as_ref() {
        if is_adapter_healthy(existing).await {
            return Ok(existing.clone());
        }
        alog::info("scan_adapter: 检测到已失效的蓝牙适配器句柄，重建中…");
        *guard = None;
        state().scan_cache.lock().expect("scan cache lock").clear();
    }
    let fresh = create_ble_adapter().await?;
    *guard = Some(fresh.clone());
    Ok(fresh)
}

fn now_unix_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// 已知全部蓝牙录音硬件服务 UUID（用于向 CoreBluetooth 查询已被系统保持连接的设备，
/// 避免已连接设备不对外广播而进入扫描死循环）。
pub(crate) fn known_hardware_service_uuids() -> Vec<uuid::Uuid> {
    let mut out = vec![
        reai_omi_sdk::protocol::SVC_OMI_AUDIO_UUID,
        reai_omi_sdk::protocol::SVC_FRIEND_PENDANT_UUID,
        reai_feishu_sdk::SERVICE_UUID,
        reai_iflytek_sdk::SERVICE_UUID,
        reai_ae20_sdk::SERVICE_UUID,
        reai_recpoint_sdk::SERVICE,
        reai_pocket_sdk::ADVERTISED_SERVICE_5536,
        reai_limitless_sdk::SERVICE_UUID,
        reai_board_sdk::kernel::protocol_gatt::SERVICE_UUID,
        uuid::Uuid::from_u128(0x0000fe60_0000_1000_8000_00805f9b34fb),
        uuid::Uuid::from_u128(0x0000ff10_0000_1000_8000_00805f9b34fb),
    ];
    for s in [NUS_SERVICE_UUID, reai_card_sdk::DFU_SERVICE_UUID] {
        if let Ok(u) = uuid::Uuid::parse_str(s) {
            out.push(u);
        }
    }
    out
}

#[cfg(target_vendor = "apple")]
pub(crate) async fn retrieve_cached_or_connected_peripherals(
    adapter: &btleplug::platform::Adapter,
    id_hints: &[&str],
    services: &[uuid::Uuid],
) -> Vec<btleplug::platform::Peripheral> {
    let identifiers: Vec<uuid::Uuid> = id_hints
        .iter()
        .filter_map(|raw| uuid::Uuid::parse_str(raw.trim()).ok())
        .collect();
    if identifiers.is_empty() && services.is_empty() {
        return Vec::new();
    }
    match tokio::time::timeout(
        Duration::from_secs(2),
        adapter.retrieve_peripherals(&identifiers, services),
    )
    .await
    {
        Ok(Ok(list)) => list,
        _ => Vec::new(),
    }
}

#[cfg(not(target_vendor = "apple"))]
pub(crate) async fn retrieve_cached_or_connected_peripherals(
    adapter: &btleplug::platform::Adapter,
    _id_hints: &[&str],
    services: &[uuid::Uuid],
) -> Vec<btleplug::platform::Peripheral> {
    if services.is_empty() {
        return Vec::new();
    }
    match tokio::time::timeout(
        Duration::from_secs(2),
        adapter.retrieve_connected_peripherals(services),
    )
    .await
    {
        Ok(Ok(list)) => list,
        _ => Vec::new(),
    }
}

pub(crate) async fn retrieve_system_connected_ids(
    adapter: &btleplug::platform::Adapter,
    services: &[uuid::Uuid],
) -> HashSet<String> {
    if services.is_empty() {
        return HashSet::new();
    }
    retrieve_cached_or_connected_peripherals(adapter, &[], services)
        .await
        .into_iter()
        .map(|p| p.id().to_string())
        .collect()
}

/// droidplug 的 properties() 是同步 Mutex 锁（真机实测会被 Java 回调线程卡死，
/// 直接 await 会把 tokio worker 整个挂住）。丢进 blocking 池 + 有界超时。
pub(crate) async fn read_peripheral_props_bounded(
    p: &btleplug::platform::Peripheral,
) -> Option<PeripheralProperties> {
    let p = p.clone();
    match tokio::time::timeout(
        Duration::from_millis(400),
        tokio::task::spawn_blocking(move || tokio::runtime::Handle::current().block_on(p.properties())),
    )
    .await
    {
        Ok(Ok(Ok(props))) => props,
        _ => None,
    }
}

pub(crate) fn known_ble_service_uuids() -> Vec<uuid::Uuid> {
    known_hardware_service_uuids()
}

pub(crate) async fn retrieve_os_connected_peripherals(adapter: &btleplug::platform::Adapter) {
    let _ = tokio::time::timeout(
        Duration::from_millis(600),
        adapter.retrieve_connected_peripherals(&known_ble_service_uuids()),
    )
    .await;
}

/// 单次 BLE 扫描同时发现录音卡 V2 (`DYJV2_`)、点一机 V1 (`DYJ_`) 与语音 AI 键盘 V2.1 (`REAI_VB_`)。
async fn unified_scan(duration: Duration) -> Result<Vec<Value>, BridgeError> {
    let adapter = scan_adapter().await?;
    match unified_scan_once(&adapter, duration).await {
        Ok(list) => Ok(list),
        Err(err) if is_dead_adapter_error(&err.message) => {
            alog::info(&format!(
                "unified_scan: 检测到蓝牙通道失效（{}），重建适配器重试一次",
                err.message
            ));
            invalidate_scan_adapter().await;
            let fresh_adapter = scan_adapter().await?;
            unified_scan_once(&fresh_adapter, duration).await
        }
        Err(err) => Err(err),
    }
}

async fn unified_scan_once(
    adapter: &btleplug::platform::Adapter,
    duration: Duration,
) -> Result<Vec<Value>, BridgeError> {
    alog::info("unified_scan: begin");
    alog::info("unified_scan: adapter ready");
    // btleplug 的 CoreBluetooth 后端只在「厂商数据 / 服务数据 / 服务 UUID」三类广播
    // 事件里回填 properties.rssi（初始 None）；只带本地名的广播（如点一机 V1 `DYJ_*`）
    // 永远拿不到 RSSI，曾被下方 `None => continue` 误丢——安卓后端无此问题，故出现
    // 「安卓五类硬件全出、iPhone 只剩 V2」（真机对照实测 2026-11-16）。
    // 这里订阅扫描窗口内的事件流，记录「本窗口确实广播过」的设备及最后收到广播的墙钟时刻。
    let mut scan_events = adapter
        .events()
        .await
        .map_err(|e| BridgeError::from(format!("BLE events failed: {e}")))?;
    let mut seen_this_scan: HashMap<String, i64> = HashMap::new();
    adapter
        .start_scan(ScanFilter::default())
        .await
        .map_err(|e| {
            alog::info(&format!("unified_scan: start_scan 失败 {e:?}"));
            log::warn!("unified_scan start_scan 失败: {e:?}");
            BridgeError::from(format!("BLE start_scan failed: {e:?}"))
        })?;
    alog::info("unified_scan: scanning…");
    let pump = async {
        while let Some(ev) = scan_events.next().await {
            let id = match ev {
                CentralEvent::DeviceDiscovered(id)
                | CentralEvent::DeviceUpdated(id)
                | CentralEvent::ManufacturerDataAdvertisement { id, .. }
                | CentralEvent::ServiceDataAdvertisement { id, .. }
                | CentralEvent::ServicesAdvertisement { id, .. } => id,
                _ => continue,
            };
            seen_this_scan.insert(id.to_string(), now_unix_ms());
        }
    };
    let _ = tokio::time::timeout(duration, pump).await;
    alog::info(&format!(
        "unified_scan: sleep done, {} advertised this window",
        seen_this_scan.len()
    ));
    let _ = adapter.stop_scan().await;
    let scan_completed_at_ms = now_unix_ms();
    alog::info("unified_scan: stopped");

    // 主动向系统蓝牙栈找回“已被系统连接因此不再广播”的本系硬件，防止回 App 扫描为空陷入死循环。
    let last_id = state()
        .last_device_id
        .lock()
        .expect("device id lock")
        .clone();
    let known_services = known_hardware_service_uuids();
    let system_connected = retrieve_system_connected_ids(adapter, &known_services).await;
    if let Some(lid) = last_id.as_deref() {
        let _ = retrieve_cached_or_connected_peripherals(adapter, &[lid], &[]).await;
    }

    let peripherals = adapter
        .peripherals()
        .await
        .map_err(|e| BridgeError::from(format!("BLE peripherals failed: {e}")))?;
    alog::info(&format!(
        "unified_scan: {} peripherals ({} system-connected)",
        peripherals.len(),
        system_connected.len()
    ));

    let mut discovered: Vec<(i16, String, String, String, bool, Value)> = Vec::new();
    let mut cache_updates: Vec<(String, CachedScanEntry)> = Vec::new();

    for (idx, p) in peripherals.into_iter().enumerate() {
        if idx % 10 == 0 {
            alog::info(&format!("unified_scan: loop[{idx}] begin"));
        }
        let Some(props) = read_peripheral_props_bounded(&p).await else {
            alog::info(&format!("unified_scan: loop[{idx}] properties 卡死/失败，跳过"));
            continue;
        };
        let id = p.id().to_string();
        let is_system_connected = system_connected.contains(&id);
        // 2026-11-16 调试直连结束，恢复过滤基线：未识别设备直接跳过
        // （classify 覆盖自有 3 款硬件 + 开启联动的 Get/Omi/Watch）。
        let classified = classify_ble_advertisement(
            &id,
            props.local_name.as_deref(),
            &props.services,
            &props.manufacturer_data,
        )
        .or_else(|| {
            if !is_system_connected {
                return None;
            }
            let cached = state()
                .scan_cache
                .lock()
                .expect("scan cache lock")
                .get(&id)
                .cloned()?;
            Some((cached.name, cached.kind, cached.kind.capabilities()))
        });
        let Some((name, kind, caps)) = classified else {
            continue;
        };
        let kind_str = kind.as_str();
        let display_model = kind.display_model();
        let caps_json = serde_json::to_value(&caps).unwrap_or(serde_json::Value::Null);
        // CoreBluetooth 本地缓存但未广播的旧外设通常无 RSSI；若已系统连接则仍展示。
        // RSSI 0/127 为无效值（CoreBluetooth 偶发上报 127），一并走兜底。
        let last_seen_at_ms = seen_this_scan.get(&id).copied();
        let advertised_now = last_seen_at_ms.is_some();
        let props_rssi = props.rssi.filter(|r| *r < 0);
        // CoreBluetooth 会把旧外设及其历史 rssi 长期留在 adapter.peripherals() 里，哪怕设备早已断开或轮换了 RPA 地址。
        // 若本扫描窗口完全没收到它的广播，仅当系统仍处于已连接状态时才保留，绝不把过期 RPA 当作新发现返回。
        let rssi = if advertised_now {
            props_rssi.unwrap_or(-60)
        } else if is_system_connected {
            props_rssi.unwrap_or(-55)
        } else {
            let p = p.clone();
            let is_conn = match tokio::time::timeout(
                Duration::from_millis(400),
                tokio::task::spawn_blocking(move || {
                    tokio::runtime::Handle::current().block_on(p.is_connected())
                }),
            )
            .await
            {
                Ok(Ok(Ok(v))) => v,
                _ => false,
            };
            if is_conn {
                props_rssi.unwrap_or(-58)
            } else {
                continue;
            }
        };
        cache_updates.push((
            id.clone(),
            CachedScanEntry {
                name: name.clone(),
                kind,
                peripheral_id: Some(p.id()),
            },
        ));
        discovered.push((
            rssi,
            id.clone(),
            kind_str.to_string(),
            name.clone(),
            is_system_connected,
            json!({
                "id": id,
                "name": name,
                "rssi": rssi,
                "lastSeenAtMs": last_seen_at_ms.unwrap_or(scan_completed_at_ms),
                "deviceKind": kind_str,
                "displayModel": display_model,
                "capabilities": caps_json,
                "systemConnected": is_system_connected,
            }),
        ));
    }

    {
        let mut cache = state().scan_cache.lock().expect("scan cache lock");
        for (id, entry) in cache_updates {
            cache.insert(id, entry);
        }
    }

    // 去重（同款同名设备只保留信号最强的一条，防 RPA 轮换留下双重条目），按 RSSI 从强到弱排序
    discovered.sort_by(|a, b| b.0.cmp(&a.0));
    let mut seen_ids = std::collections::HashSet::new();
    let mut seen_names = std::collections::HashSet::new();
    let mut out = Vec::with_capacity(discovered.len());
    alog::info(&format!("unified_scan: classified {} devices", discovered.len()));
    for (_, id, kind_str, name, is_system_connected, val) in discovered {
        if !seen_ids.insert(id) {
            continue;
        }
        let trimmed = name.trim();
        if !trimmed.is_empty()
            && !seen_names.insert(format!("{kind_str}:{trimmed}:{is_system_connected}"))
        {
            continue;
        }
        out.push(val);
    }
    alog::info(&format!("unified_scan: done, {} entries out", out.len()));
    Ok(out)
}

pub(crate) fn clamp_dyj_connect_budget(
    timeout_ms: Option<u64>,
    background: bool,
) -> (Duration, usize) {
    if background {
        let clamped = timeout_ms
            .map(|ms| ms.clamp(12_000, 18_000))
            .unwrap_or(16_000);
        return (Duration::from_millis(clamped), 2);
    }
    if let Some(ms) = timeout_ms {
        let clamped = ms.clamp(12_000, 30_000);
        let attempts = if clamped <= 18_000 { 2 } else { 3 };
        return (Duration::from_millis(clamped), attempts);
    }
    (Duration::from_secs(26), 3)
}

async fn connect_device(payload: Value) -> Result<Value, BridgeError> {
    let id = str_field(&payload, "id");
    let explicit_name = payload
        .get("name")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let explicit_kind = payload.get("deviceKind").and_then(Value::as_str);
    let background = payload
        .get("background")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let timeout_ms = payload.get("timeoutMs").and_then(Value::as_u64);
    let (dyj_budget, dyj_attempts) = clamp_dyj_connect_budget(timeout_ms, background);

    let (cached, cached_dyj_pid) = {
        let cache = state().scan_cache.lock().expect("scan cache lock");
        let direct = cache.get(&id).cloned();
        let pid = resolve_cached_peripheral_id(
            &cache,
            &id,
            explicit_name
                .as_deref()
                .or_else(|| direct.as_ref().map(|c| c.name.as_str())),
            DeviceKind::DyjV1,
        );
        (direct, pid)
    };
    let target_name = explicit_name.or_else(|| cached.as_ref().map(|c| c.name.clone()));
    let target_kind = DeviceKind::from_hint(explicit_kind, target_name.as_deref())
        .or_else(|| cached.as_ref().map(|c| c.kind))
        .unwrap_or(DeviceKind::CardV2);

    release_device_except((!id.is_empty()).then_some(id.as_str())).await;

    let mut res = match target_kind {
        DeviceKind::CardV2 => connect_card_v2(&id, target_name.as_deref()).await?,
        DeviceKind::DyjV1 => {
            let name = target_name.ok_or_else(|| {
                BridgeError::from(format!("点一机 V1 连接需要设备广播名称（id={id}）"))
            })?;
            connect_dyj_v1(
                &id,
                &name,
                cached_dyj_pid.as_ref(),
                dyj_budget,
                dyj_attempts,
            )
            .await?
        }
        DeviceKind::BoardV21 => {
            let name = target_name.ok_or_else(|| {
                BridgeError::from(format!("语音 AI 键盘连接需要设备广播名称（id={id}）"))
            })?;
            connect_board_v21(&id, &name).await?
        }
        DeviceKind::OmiCv1
        | DeviceKind::FeishuD3200
        | DeviceKind::IflytekA1
        | DeviceKind::Ae20Card
        | DeviceKind::RecpointNote
        | DeviceKind::PocketPkt01
        | DeviceKind::LimitlessPendant => {
            if target_kind == DeviceKind::PocketPkt01 {
                let sk = payload
                    .get("pocketSessionKey")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                reai_pocket_sdk::set_session_key_override(&id, sk);
            }
            connect_external_sdk(&id, target_name.as_deref(), target_kind).await?
        }
    };
    if let Ok(active) = active_device().await {
        if let Ok(snap) = snapshot_device(&active).await {
            res["snapshot"] = snap;
        }
    }
    Ok(res)
}

async fn bootstrap_card_v2_ble_metadata_if_missing(device: &CardV2Device) {
    let is_realtime_active = || {
        state()
            .realtime_stop
            .lock()
            .map(|g| g.is_some())
            .unwrap_or(false)
    };
    if !can_start_lazy_v2_bootstrap(&state().fg_ops_in_flight, is_realtime_active()) {
        return;
    }
    if let Ok(Some(_)) = device.wifi_firmware_version().await {
        return;
    }
    if !can_start_lazy_v2_bootstrap(&state().fg_ops_in_flight, is_realtime_active()) {
        return;
    }
    if device
        .record_status()
        .await
        .map(|r| r.is_recording)
        .unwrap_or(false)
    {
        return;
    }
    let was_open = device.wifi_module_open().await.unwrap_or(false);
    let epoch_before_open = state().wifi_or_sd_epoch.load(Ordering::SeqCst);
    if !can_start_lazy_v2_bootstrap(&state().fg_ops_in_flight, is_realtime_active()) {
        return;
    }
    if !was_open && device.open_wifi().await.is_err() {
        return;
    }
    let _ = device.wait_for_ap_ready(Duration::from_secs(4)).await;
    if state().fg_ops_in_flight.load(Ordering::SeqCst) == 0
        && state().wifi_or_sd_epoch.load(Ordering::SeqCst) == epoch_before_open
        && !is_realtime_active()
    {
        let _ = device.wifi_status().await;
        if state().fg_ops_in_flight.load(Ordering::SeqCst) == 0
            && state().wifi_or_sd_epoch.load(Ordering::SeqCst) == epoch_before_open
        {
            if let Ok(creds) = device.list_wifi_credentials().await {
                sync_ble_wifi_creds_kv(device, &creds).await;
            }
        }
    }
    let is_recording = device
        .record_status()
        .await
        .map(|r| r.is_recording)
        .unwrap_or(false);
    if can_close_lazy_v2_bootstrap_wifi(
        was_open,
        epoch_before_open,
        &state().fg_ops_in_flight,
        &state().wifi_or_sd_epoch,
        is_realtime_active(),
        is_recording,
    ) {
        close_wifi_quietly(device).await;
    }
}

/// 懒加载且非阻塞地补齐 CardV2 初次配对缺失的 BLE KV 元数据（`ble_wver` / `ble_wcred`），
/// 避免首次建连在握手阶段同步拉起 ESP32 等待 AP 就绪阻塞 4 秒；
/// 同时感知前台 `fg_ops_in_flight` 与 `wifi_or_sd_epoch`，绝不抢占自动同步 SD 总线或误关用户 Wi-Fi 会话。
fn schedule_lazy_card_v2_ble_metadata_bootstrap(actual_id: String, device: CardV2Device) {
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_secs(3)).await;
        if state().fg_ops_in_flight.load(Ordering::SeqCst) > 0 {
            return;
        }
        let still_same_id = state()
            .last_device_id
            .lock()
            .ok()
            .and_then(|g| g.clone())
            .as_deref()
            == Some(actual_id.as_str());
        if !still_same_id {
            return;
        }
        let still_card_v2 = matches!(
            &*state().device.lock().await,
            Some(ActiveDevice::CardV2 { .. })
        );
        if !still_card_v2 {
            return;
        }
        bootstrap_card_v2_ble_metadata_if_missing(&device).await;
    });
}

pub(crate) fn matches_card_v2_candidate(
    pid: &str,
    id_hint: &str,
    name_hint: Option<&str>,
    local_name: Option<&str>,
    services: &[uuid::Uuid],
) -> Option<String> {
    let trimmed_hint = name_hint.map(str::trim).filter(|s| !s.is_empty());
    let trimmed_local = local_name.map(str::trim).filter(|s| !s.is_empty());
    let is_dfu = capabilities::is_card_v2_dfu_advertisement(trimmed_local, services);
    if let (Some(nh), Some(ln)) = (trimmed_hint, trimmed_local) {
        if nh != ln && !(nh.eq_ignore_ascii_case("DFU_DYJ") && is_dfu) {
            return None;
        }
    }
    if let Some(nh) = trimmed_hint {
        if trimmed_local == Some(nh) {
            return Some(nh.to_string());
        }
        if nh.eq_ignore_ascii_case("DFU_DYJ") && is_dfu {
            return Some(trimmed_local.unwrap_or(nh).to_string());
        }
    }
    let nus_uuid = uuid::Uuid::parse_str(NUS_SERVICE_UUID).ok();
    let id_match = !id_hint.is_empty() && pid == id_hint;
    if id_match {
        let valid_identity = trimmed_local.is_none()
            || trimmed_local.is_some_and(|n| {
                let u = n.to_ascii_uppercase();
                u.starts_with("DYJV2") || u.starts_with("DYJ") || u.starts_with("DFU")
            })
            || nus_uuid.is_some_and(|u| services.contains(&u))
            || is_dfu;
        if valid_identity {
            return Some(
                trimmed_local
                    .or(trimmed_hint)
                    .unwrap_or(pid)
                    .to_string(),
            );
        }
    }
    None
}

fn matches_external_candidate(
    driver: &dyn RecorderSdkDriver,
    pid: &str,
    id_hint: &str,
    name_hint: Option<&str>,
    local_name: Option<&str>,
    services: &[uuid::Uuid],
    manufacturer_data: &HashMap<u16, Vec<u8>>,
) -> Option<String> {
    let trimmed_hint = name_hint.map(str::trim).filter(|s| !s.is_empty());
    let trimmed_local = local_name.map(str::trim).filter(|s| !s.is_empty());
    if let (Some(nh), Some(ln)) = (trimmed_hint, trimmed_local) {
        if nh != ln {
            return None;
        }
    }
    let adv_match = driver.matches_advertisement(trimmed_local, services, manufacturer_data);
    let id_match = !id_hint.is_empty() && pid == id_hint;
    let name_match = trimmed_hint.is_some_and(|nh| trimmed_local == Some(nh)) && adv_match;
    if id_match || name_match {
        return Some(
            trimmed_local
                .or(trimmed_hint)
                .map(str::to_owned)
                .unwrap_or_else(|| driver.fallback_ble_name(pid)),
        );
    }
    None
}

async fn try_connect_peripheral_with_slot(
    p: &btleplug::platform::Peripheral,
    label: &str,
    timeout: Duration,
    connecting_slot: &Mutex<Option<btleplug::platform::Peripheral>>,
) -> Result<(), BridgeError> {
    *connecting_slot.lock().unwrap() = Some(p.clone());
    let res = tokio::time::timeout(timeout, p.connect()).await;
    match res {
        Ok(Ok(())) => {
            *connecting_slot.lock().unwrap() = None;
            Ok(())
        }
        Ok(Err(e)) => {
            *connecting_slot.lock().unwrap() = None;
            let _ = tokio::time::timeout(Duration::from_secs(2), p.disconnect()).await;
            Err(BridgeError::from(format!("连接{label}失败: {e}")))
        }
        Err(_) => {
            *connecting_slot.lock().unwrap() = None;
            let _ = tokio::time::timeout(Duration::from_secs(2), p.disconnect()).await;
            Err(BridgeError::from(format!(
                "连接{label}超时，请确认设备已开机且在蓝牙范围内"
            )))
        }
    }
}

/// 统一实时扫描 + RPA 地址容错建连：
/// 1. 若刚扫到精确 `id_hint`，用 4 秒短超时直连；若发生 RPA 轮换或已离线，显式断开取消挂起链路；
/// 2. 随后开启 `adapter.events()` 实时监听本轮真正广播出的匹配设备并建连（14 秒超时），避免命中缓存僵尸外设。
async fn connect_fresh_peripheral<F>(
    adapter: &btleplug::platform::Adapter,
    id_hint: &str,
    label: &str,
    connecting_slot: &Mutex<Option<btleplug::platform::Peripheral>>,
    matcher: F,
) -> Result<(btleplug::platform::Peripheral, String), BridgeError>
where
    F: Fn(&str, Option<&PeripheralProperties>) -> Option<String>,
{
    struct SlotGuard<'a>(&'a Mutex<Option<btleplug::platform::Peripheral>>);
    impl Drop for SlotGuard<'_> {
        fn drop(&mut self) {
            *self.0.lock().unwrap() = None;
        }
    }
    let _guard = SlotGuard(connecting_slot);
    let mut last_err: Option<BridgeError> = None;

    let id_hint_arr = [id_hint];
    let id_hints: &[&str] = if id_hint.is_empty() { &[] } else { &id_hint_arr };
    let retrieved = retrieve_cached_or_connected_peripherals(
        adapter,
        id_hints,
        &known_hardware_service_uuids(),
    )
    .await;

    if let Ok(peripherals) = adapter.peripherals().await {
        let mut matched: Option<(btleplug::platform::Peripheral, String)> = None;
        for p in peripherals {
            let pid = p.id().to_string();
            let exact_id = !id_hint.is_empty() && pid == id_hint;
            if !exact_id {
                let is_conn = matches!(
                    tokio::time::timeout(Duration::from_millis(250), p.is_connected()).await,
                    Ok(Ok(true))
                );
                if !is_conn {
                    continue;
                }
            }
            let props = read_peripheral_props_bounded(&p).await;
            if let Some(display_name) = matcher(&pid, props.as_ref()) {
                matched = Some((p, display_name));
                if exact_id {
                    break;
                }
            }
        }
        if let Some((cached, display_name)) = matched {
            match try_connect_peripheral_with_slot(
                &cached,
                label,
                Duration::from_secs(4),
                connecting_slot,
            )
            .await
            {
                Ok(()) => return Ok((cached, display_name)),
                Err(e) => last_err = Some(e),
            }
        }
    }

    for cached in retrieved {
        let pid = cached.id().to_string();
        if pid == id_hint {
            continue;
        }
        let is_conn = matches!(
            tokio::time::timeout(Duration::from_millis(350), cached.is_connected()).await,
            Ok(Ok(true))
        );
        if !is_conn {
            continue;
        }
        let props = read_peripheral_props_bounded(&cached).await;
        if let Some(display_name) = matcher(&pid, props.as_ref()) {
            match try_connect_peripheral_with_slot(
                &cached,
                label,
                Duration::from_secs(4),
                connecting_slot,
            )
            .await
            {
                Ok(()) => return Ok((cached, display_name)),
                Err(e) => last_err = Some(e),
            }
        }
    }

    let mut events = adapter
        .events()
        .await
        .map_err(|e| BridgeError::from(format!("BLE 扫描事件流失败: {e}")))?;
    adapter
        .start_scan(ScanFilter::default())
        .await
        .map_err(|e| BridgeError::from(format!("BLE 扫描启动失败: {e}")))?;

    let scan_deadline = tokio::time::Instant::now() + Duration::from_secs(8);
    let mut fresh: Option<(btleplug::platform::Peripheral, String)> = None;
    loop {
        let now = tokio::time::Instant::now();
        if now >= scan_deadline {
            break;
        }
        let rem = scan_deadline.saturating_duration_since(now);
        let ev = match tokio::time::timeout(rem, events.next()).await {
            Ok(Some(ev)) => ev,
            _ => break,
        };
        let ev_id = match ev {
            CentralEvent::DeviceDiscovered(id)
            | CentralEvent::DeviceUpdated(id)
            | CentralEvent::ManufacturerDataAdvertisement { id, .. }
            | CentralEvent::ServiceDataAdvertisement { id, .. }
            | CentralEvent::ServicesAdvertisement { id, .. } => id,
            _ => continue,
        };
        if let Ok(p) = adapter.peripheral(&ev_id).await {
            let pid = ev_id.to_string();
            let props = read_peripheral_props_bounded(&p).await;
            if let Some(display_name) = matcher(&pid, props.as_ref()) {
                fresh = Some((p, display_name));
                break;
            }
        }
    }
    let _ = adapter.stop_scan().await;
    tokio::time::sleep(Duration::from_millis(120)).await;

    let Some((fresh_peripheral, display_name)) = fresh else {
        return Err(last_err.unwrap_or_else(|| {
            BridgeError::from(format!(
                "未扫描到设备 {label}（id={id_hint}），请确认设备已开机且在蓝牙范围内"
            ))
        }));
    };

    try_connect_peripheral_with_slot(
        &fresh_peripheral,
        label,
        Duration::from_secs(10),
        connecting_slot,
    )
    .await?;
    Ok((fresh_peripheral, display_name))
}

async fn connect_card_v2(id: &str, name_hint: Option<&str>) -> Result<Value, BridgeError> {
    let adapter = scan_adapter().await?;
    match card_v2_ble::connect_card_v2_on_adapter(
        &adapter,
        id,
        name_hint,
        Some(&state().connecting_peripheral),
    )
    .await?
    {
        CardV2ConnectOutcome::Connected {
            device,
            peripheral,
            id: actual_id,
            name: connected_name,
        } => {
            state().events.lock().expect("events lock").clear_items_keep_seq();
            let pump = spawn_card_v2_event_pump(&device, peripheral.clone());
            *state().event_pump.lock().await = Some(pump);
            *state().last_device_id.lock().expect("device id lock") = Some(actual_id.clone());
            *state()
                .last_card_v2_target
                .lock()
                .expect("card v2 target lock") = Some((actual_id.clone(), connected_name.clone()));
            state().scan_cache.lock().expect("scan cache lock").insert(
                actual_id.clone(),
                CachedScanEntry {
                    name: connected_name.clone(),
                    kind: DeviceKind::CardV2,
                    peripheral_id: Some(peripheral.id()),
                },
            );
            *state().device.lock().await = Some(ActiveDevice::CardV2 {
                device: device.clone(),
                peripheral,
                name: connected_name.clone(),
            });
            schedule_lazy_card_v2_ble_metadata_bootstrap(actual_id, device);
            Ok(json!({
                "connected": true,
                "name": connected_name,
                "deviceKind": DeviceKind::CardV2.as_str(),
                "displayModel": DeviceKind::CardV2.display_model(),
                "capabilities": DeviceKind::CardV2.capabilities(),
            }))
        }
        CardV2ConnectOutcome::DfuRecovery {
            id: actual_id,
            name: dfu_name,
        } => {
            *state().event_pump.lock().await = None;
            *state().last_device_id.lock().expect("device id lock") = Some(actual_id.clone());
            state().scan_cache.lock().expect("scan cache lock").insert(
                actual_id.clone(),
                CachedScanEntry {
                    name: dfu_name.clone(),
                    kind: DeviceKind::CardV2,
                    peripheral_id: None,
                },
            );
            *state().device.lock().await = Some(ActiveDevice::CardV2DfuRecovery {
                id: actual_id,
                name: dfu_name.clone(),
            });
            Ok(json!({
                "connected": true,
                "name": dfu_name,
                "deviceKind": DeviceKind::CardV2.as_str(),
                "displayModel": "录音卡 V2（恢复模式）",
                "capabilities": capabilities::card_v2_dfu_recovery_capabilities(),
            }))
        }
    }
}

fn update_dyj_v1_meta_from_info(meta: &Arc<Mutex<DyjV1CachedMeta>>, info: &Value) {
    let mut guard = meta.lock().unwrap();
    if let Some(did) = info.get("device_id").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        guard.device_id = Some(did.to_string());
    }
    if let Some(ver) = info
        .get("app_version")
        .or_else(|| info.get("version"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        guard.fw_version = ver.to_string();
        if guard.fw_version_code == 0 {
            guard.fw_version_code = version_code_from_semver(ver);
        }
    }
    if let Some(code) = info
        .get("version_code")
        .or_else(|| info.get("app_version_code"))
        .or_else(|| info.get("versionCode"))
        .and_then(Value::as_u64)
        .filter(|&c| c > 0)
    {
        guard.fw_version_code = code;
    }
    if let Some(model) = info.get("model").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        guard.model = model.to_string();
    }
}

fn spawn_dyj_v1_post_connect_sync(device: &Arc<DyjV1Session>, fw_version_code: u64) {
    let bg_device = Arc::downgrade(device);
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(2500)).await;
        let Some(dev) = bg_device.upgrade() else {
            return;
        };
        if !dev.is_connected().await.unwrap_or(false) {
            return;
        }
        if fw_version_code == 0 || fw_version_code >= 812 {
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            if now_ms > 0 {
                let _ = dev.device_time(Some(now_ms)).await;
            }
        }
        // 按键绑定由 App 侧按用户设置在连接后读取/写入设备端（button.bind.get/set），
        // 桥不再强制重置为 event_only：用户可把某个手势绑定为 record.toggle，
        // 让设备在蓝牙断开时也能本地开始/停止录音并落盘，重连后由 App 拉取文件。
    });
}

async fn connect_dyj_v1(
    id: &str,
    name: &str,
    cached_peripheral_id: Option<&btleplug::platform::PeripheralId>,
    total_budget: Duration,
    max_attempts: usize,
) -> Result<Value, BridgeError> {
    let adapter = scan_adapter().await?;
    let (device, hello) = DyjV1Session::connect_with_budget(
        &adapter,
        id,
        name,
        cached_peripheral_id,
        Some(&state().connecting_peripheral),
        total_budget,
        max_attempts,
    )
    .await?;
    let actual_id = device.peripheral().id().to_string();
    let actual_peripheral_id = device.peripheral().id();
    let mut initial_meta = DyjV1CachedMeta::default();
    apply_dyj_v1_hello_to_meta(&mut initial_meta, &hello);
    let initial_ver_code = initial_meta.fw_version_code;
    let dyn_caps = capabilities::dyj_v1_capabilities_for_firmware(
        initial_meta.fw_version_code,
        initial_meta.feature_bits,
    );
    let meta = Arc::new(Mutex::new(initial_meta));
    // 尽量用 hello 信息建连，首轮 snapshot 会按需补齐 device.info 与 wifi_status；
    // 对时与按键模式检查异步延后执行，避免阻塞握手并挤占首包指令通道。
    spawn_dyj_v1_post_connect_sync(&device, initial_ver_code);
    state().events.lock().expect("events lock").clear_items_keep_seq();
    let pump = spawn_dyj_v1_event_pump(&device);
    *state().event_pump.lock().await = Some(pump);
    *state().last_device_id.lock().expect("device id lock") = Some(actual_id.clone());
    state().scan_cache.lock().expect("scan cache lock").insert(
        actual_id,
        CachedScanEntry {
            name: name.to_string(),
            kind: DeviceKind::DyjV1,
            peripheral_id: Some(actual_peripheral_id),
        },
    );
    *state().device.lock().await = Some(ActiveDevice::DyjV1 {
        device,
        name: name.to_string(),
        meta,
        realtime_active: Arc::new(AtomicBool::new(false)),
    });
    Ok(json!({
        "connected": true,
        "name": name,
        "deviceKind": DeviceKind::DyjV1.as_str(),
        "displayModel": DeviceKind::DyjV1.display_model(),
        "capabilities": dyn_caps,
    }))
}

async fn connect_board_v21(id: &str, name: &str) -> Result<Value, BridgeError> {
    let board = Arc::new(
        BoardDevice::open(BoardConfig::default())
            .map_err(|e| BridgeError::from(format!("打开键盘 SDK 失败: {e}")))?,
    );
    let (audio_tx, _) = tokio::sync::broadcast::channel::<BoardPcmChunk>(256);
    board.set_audio_frame_sink(Arc::new(BoardAudioForwarder {
        tx: audio_tx.clone(),
    }));
    let mut rx = board.subscribe();
    board
        .start()
        .await
        .map_err(|e| BridgeError::from(format!("启动键盘 BLE 服务失败: {e}")))?;
    board.connect_ble(name);

    let cached_info: Arc<Mutex<Option<reai_board_sdk::kernel::event::DeviceInfo>>> = Arc::new(Mutex::new(None));
    let deadline = tokio::time::Instant::now() + Duration::from_secs(14);
    let mut connected = board.is_connected();
    while !connected && tokio::time::Instant::now() < deadline {
        let remain = deadline.saturating_duration_since(tokio::time::Instant::now());
        match tokio::time::timeout(remain.min(Duration::from_millis(600)), rx.recv()).await {
            Ok(Ok(BoardEvent::Connection(c))) if c.connected => {
                connected = true;
                break;
            }
            Ok(Ok(BoardEvent::DeviceInfo(info))) => {
                *cached_info.lock().unwrap() = Some(info);
                connected = true;
                break;
            }
            Ok(Ok(BoardEvent::HostBinding(b))) => {
                board.shutdown();
                return Err(BridgeError::from(format!(
                    "该语音键盘已绑定其他主机（{b:?}），请先通过 USB 重绑或解绑"
                )));
            }
            _ => {
                if board.is_connected() {
                    connected = true;
                    break;
                }
            }
        }
    }

    if !connected {
        let _ = board.disconnect_ble().await;
        board.shutdown();
        return Err(BridgeError::from(format!(
            "连接语音 AI 键盘 {name} 超时，请确认键盘电源已开且在蓝牙范围内"
        )));
    }

    let recording = Arc::new(AtomicBool::new(false));
    state().events.lock().expect("events lock").clear_items_keep_seq();
    let pump = spawn_board_event_pump(&board, cached_info.clone());
    *state().event_pump.lock().await = Some(pump);
    *state().last_device_id.lock().expect("device id lock") = Some(id.to_string());
    *state().device.lock().await = Some(ActiveDevice::BoardV21 {
        board,
        name: name.to_string(),
        audio_tx,
        recording,
        cached_info,
    });
    Ok(json!({
        "connected": true,
        "name": name,
        "deviceKind": DeviceKind::BoardV21.as_str(),
        "displayModel": DeviceKind::BoardV21.display_model(),
        "capabilities": DeviceKind::BoardV21.capabilities(),
    }))
}

async fn connect_external_sdk(
    id: &str,
    name_hint: Option<&str>,
    kind: DeviceKind,
) -> Result<Value, BridgeError> {
    let driver: &dyn RecorderSdkDriver = match kind {
        DeviceKind::OmiCv1 => &OmiSdkDriver,
        DeviceKind::FeishuD3200 => &FeishuSdkDriver,
        DeviceKind::IflytekA1 => &IflytekSdkDriver,
        DeviceKind::Ae20Card => &Ae20SdkDriver,
        DeviceKind::RecpointNote => &reai_recpoint_sdk::RecpointDriver,
        DeviceKind::PocketPkt01 => &PocketSdkDriver,
        DeviceKind::LimitlessPendant => &LimitlessSdkDriver,
        _ => {
            return Err(BridgeError::from(format!(
                "非第三方 SDK 设备类型: {}",
                kind.as_str()
            )))
        }
    };

    let adapter = scan_adapter().await?;
    let label = name_hint
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(kind.display_model());
    let (peripheral, ble_name) = connect_fresh_peripheral(
        &adapter,
        id,
        label,
        &state().connecting_peripheral,
        |pid, props| {
            let local_name = props.and_then(|pr| pr.local_name.as_deref());
            let services = props.map(|pr| pr.services.as_slice()).unwrap_or(&[]);
            let mfd = props.map(|pr| &pr.manufacturer_data);
            match mfd {
                Some(data) => matches_external_candidate(
                    driver, pid, id, name_hint, local_name, services, data,
                ),
                None => {
                    let empty_mfd = HashMap::new();
                    matches_external_candidate(
                        driver, pid, id, name_hint, local_name, services, &empty_mfd,
                    )
                }
            }
        },
    )
    .await?;

    let actual_id = peripheral.id().to_string();
    let actual_peripheral_id = peripheral.id();
    let device = driver.connect(peripheral, ble_name.clone()).await?;
    let connected_name = device.device_name().to_string();
    let caps = capabilities::HardwareCapabilities::from_sdk(device.capabilities());
    state().events.lock().expect("events lock").clear_items_keep_seq();
    let pump = spawn_external_event_pump(&device);
    *state().event_pump.lock().await = Some(pump);
    *state().last_device_id.lock().expect("device id lock") = Some(actual_id.clone());
    state().scan_cache.lock().expect("scan cache lock").insert(
        actual_id,
        CachedScanEntry {
            name: connected_name.clone(),
            kind,
            peripheral_id: Some(actual_peripheral_id),
        },
    );
    *state().device.lock().await = Some(ActiveDevice::External {
        kind,
        device,
        name: connected_name.clone(),
    });
    Ok(json!({
        "connected": true,
        "name": connected_name,
        "deviceKind": kind.as_str(),
        "displayModel": kind.display_model(),
        "capabilities": caps,
    }))
}

fn apply_dyj_v1_hello_to_meta(meta: &mut DyjV1CachedMeta, hello: &Value) {
    if let Some(did) = hello
        .get("device_id")
        .or_else(|| hello.get("deviceId"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        meta.device_id = Some(did.to_string());
    }
    if let Some(ver) = hello
        .get("app_version")
        .or_else(|| hello.get("fw_version"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        meta.fw_version = ver.to_string();
        meta.fw_version_code = version_code_from_semver(ver);
    }
    if let Some(bits) = hello.get("feature_bits").and_then(Value::as_u64) {
        meta.feature_bits = Some(bits);
    }
}

async fn active_device_raw() -> Result<ActiveDevice, BridgeError> {
    let guard = state().device.lock().await;
    guard.as_ref().cloned().ok_or_else(BridgeError::disconnected)
}

async fn active_device() -> Result<ActiveDevice, BridgeError> {
    let mut guard = state().device.lock().await;
    if let Some(ActiveDevice::DyjV1 {
        device,
        name,
        meta,
        realtime_active,
    }) = guard.as_ref()
    {
        if !device.is_connected().await.unwrap_or(false) {
            let dev_name = name.clone();
            let dev_meta = meta.clone();
            let rt_flag = realtime_active.clone();
            if let Some(pump) = state().event_pump.lock().await.take() {
                pump.abort();
            }
            if let Some(stop) = state().realtime_stop.lock().expect("realtime lock").take() {
                let _ = stop.send(());
            }
            rt_flag.store(false, Ordering::SeqCst);
            let _ = tokio::time::timeout(Duration::from_secs(2), device.disconnect()).await;
            let adapter = scan_adapter().await?;
            let (new_dev, hello) = tokio::time::timeout(
                Duration::from_secs(18),
                DyjV1Session::connect_with_budget(
                    &adapter,
                    "",
                    &dev_name,
                    None,
                    Some(&state().connecting_peripheral),
                    Duration::from_secs(16),
                    2,
                ),
            )
            .await
            .map_err(|_| BridgeError::disconnected())?
            .map_err(|_| BridgeError::disconnected())?;
            let actual_id = new_dev.peripheral().id().to_string();
            let actual_pid = new_dev.peripheral().id();
            let reconnected_ver_code = {
                let mut g = dev_meta.lock().unwrap();
                apply_dyj_v1_hello_to_meta(&mut g, &hello);
                g.fw_version_code
            };
            *state().last_device_id.lock().expect("device id lock") = Some(actual_id.clone());
            state().scan_cache.lock().expect("scan cache lock").insert(
                actual_id,
                CachedScanEntry {
                    name: dev_name.clone(),
                    kind: DeviceKind::DyjV1,
                    peripheral_id: Some(actual_pid),
                },
            );
            state().events.lock().expect("events lock").clear_items_keep_seq();
            let pump = spawn_dyj_v1_event_pump(&new_dev);
            *state().event_pump.lock().await = Some(pump);
            spawn_dyj_v1_post_connect_sync(&new_dev, reconnected_ver_code);
            *guard = Some(ActiveDevice::DyjV1 {
                device: new_dev,
                name: dev_name,
                meta: dev_meta,
                realtime_active: rt_flag,
            });
        }
    }
    guard.as_ref().cloned().ok_or_else(BridgeError::disconnected)
}

async fn release_device() -> Value {
    release_device_except(None).await
}

async fn release_device_except(keep_id: Option<&str>) -> Value {
    if let Some(pump) = state().event_pump.lock().await.take() {
        pump.abort();
    }
    let stop = state().realtime_stop.lock().expect("realtime lock").take();
    if let Some(stop) = stop {
        let _ = stop.send(());
    }
    let active = state().device.lock().await.take();
    let device_id = state().last_device_id.lock().expect("device id lock").take();
    let had_device = active.is_some();
    let sdk = match active {
        Some(ActiveDevice::CardV2 { device, .. }) => {
            match tokio::time::timeout(Duration::from_secs(8), device.disconnect()).await {
                Ok(Ok(())) => json!("ok"),
                Ok(Err(error)) => json!(format!("error: {error}")),
                Err(_) => json!("timeout"),
            }
        }
        Some(ActiveDevice::CardV2DfuRecovery { .. }) => json!("ok"),
        Some(ActiveDevice::DyjV1 { device, .. }) => {
            match tokio::time::timeout(Duration::from_secs(8), device.disconnect()).await {
                Ok(Ok(())) => json!("ok"),
                Ok(Err(error)) => json!(format!("error: {error}")),
                Err(_) => json!("timeout"),
            }
        }
        Some(ActiveDevice::BoardV21 { board, .. }) => {
            board.stop_local_audio_reader();
            let res = match tokio::time::timeout(Duration::from_secs(6), board.disconnect_ble()).await
            {
                Ok(Ok(())) => json!("ok"),
                Ok(Err(error)) => json!(format!("error: {error}")),
                Err(_) => json!("timeout"),
            };
            board.shutdown();
            res
        }
        Some(ActiveDevice::External { device, .. }) => {
            match tokio::time::timeout(Duration::from_secs(6), device.disconnect()).await {
                Ok(Ok(())) => json!("ok"),
                Ok(Err(error)) => json!(format!("error: {error}")),
                Err(_) => json!("timeout"),
            }
        }
        None => Value::Null,
    };
    let connecting = state().connecting_peripheral.lock().unwrap().take();
    if let Some(p) = connecting {
        if keep_id != Some(p.id().to_string().as_str()) {
            let _ = tokio::time::timeout(Duration::from_secs(3), p.disconnect()).await;
        }
    }
    // 兜底释放：先让活跃 SDK 正常退订断链后，再取回 OS 级已连接外设清理遗留在本进程内的受支持录音外设
    // （含 scan_cache 兜底，覆盖 Omi / 飞书 / 讯飞 / DYJ / CardV2 / DFU / 键盘，保留 keep_id），防止硬件亮蓝灯停播。
    let cached_adapter = state().scan_adapter.lock().await.clone();
    if let Some(adapter) = cached_adapter {
        retrieve_os_connected_peripherals(&adapter).await;
        if let Ok(peripherals) = adapter.peripherals().await {
            for p in peripherals {
                let pid = p.id().to_string();
                if keep_id == Some(pid.as_str()) {
                    continue;
                }
                if let Ok(true) = tokio::time::timeout(Duration::from_millis(350), p.is_connected())
                    .await
                    .unwrap_or(Ok(false))
                {
                    let cached_in_scan_cache = state()
                        .scan_cache
                        .lock()
                        .expect("scan cache lock")
                        .contains_key(&pid);
                    let is_managed_ble = if cached_in_scan_cache {
                        true
                    } else {
                        let props = read_peripheral_props_bounded(&p).await;
                        props.as_ref().is_some_and(|pr| {
                            if classify_ble_advertisement(
                                &pid,
                                pr.local_name.as_deref(),
                                &pr.services,
                                &pr.manufacturer_data,
                            )
                            .is_some()
                            {
                                return true;
                            }
                            pr.local_name.as_deref().is_some_and(|n| {
                                let u = n.trim().to_ascii_uppercase();
                                u.starts_with("DYJ")
                                    || u.starts_with("DFU")
                                    || u.starts_with("OMI")
                                    || u.starts_with("FRIEND")
                                    || u.starts_with("D3200")
                                    || u.starts_with("SOUNDCORE WORK")
                                    || u.starts_with("REAI_VB")
                                    || n.trim().starts_with("讯飞录音笔A1")
                                    || u.starts_with("IFLYTEK")
                            })
                        })
                    };
                    if is_managed_ble {
                        let _ = tokio::time::timeout(Duration::from_secs(3), p.disconnect()).await;
                    }
                }
            }
        }
    }
    state().events.lock().expect("events lock").clear_items_keep_seq();
    let released = !had_device || sdk == json!("ok");
    eprintln!(
        "[card_bridge] disconnect had_device={had_device} id={device_id:?} sdk={sdk} released={released}"
    );
    json!({
        "disconnected": true,
        "hadDevice": had_device,
        "deviceId": device_id,
        "sdk": sdk,
        "released": released,
    })
}

// ── 事件泵（三款硬件归一为统一语义事件） ────────────────────────

pub(crate) fn normalize_button_gesture(raw: &str) -> &'static str {
    match raw.trim() {
        "single" | "single_tap" | "click" => "click",
        "double" | "double_tap" | "double_click" => "double_click",
        "long" | "long_press" => "long_press",
        "long_release" | "long_press_end" => "long_press_end",
        "long_press_start" => "long_press_start",
        "down" => "down",
        "up" => "up",
        _ => "click",
    }
}

/// 将第三方外设 SDK 推送的按键事件归一化为桥接 `button` 事件 JSON。
///
/// Omi 等外设长按会触发硬件关机，因此屏蔽所有 `long*`/`long_press*` 手势，仅放行安全手势并补齐 `receivedAtMs`。
pub(crate) fn map_external_button_event_to_json(gesture: &str, received_at_ms: u64) -> Option<Value> {
    let trimmed = gesture.trim();
    if trimmed.is_empty()
        || trimmed.starts_with("long_press")
        || trimmed == "long"
        || trimmed == "long_release"
    {
        return None;
    }
    let normalized = normalize_button_gesture(trimmed);
    if normalized.starts_with("long_press") {
        return None;
    }
    Some(json!({
        "kind": "button",
        "gesture": normalized,
        "rawGesture": trimmed,
        "receivedAtMs": received_at_ms,
    }))
}

pub(crate) fn map_card_v2_button_event_to_json(
    btn: &reai_card_sdk::ButtonEvent,
    received_at_ms: u64,
) -> Value {
    let raw_gesture = btn.gesture.wire_name();
    let normalized = normalize_button_gesture(raw_gesture);
    let action = btn.action.wire_name();
    json!({
        "kind": "button",
        "button": {
            "name": "main",
            "gesture": raw_gesture,
            "action": action,
        },
        "gesture": normalized,
        "rawGesture": raw_gesture,
        "action": action,
        "deviceAction": action,
        "source": "card_v2_button",
        "receivedAtMs": received_at_ms,
    })
}

fn map_card_v2_event_to_json(event: CardV2Event, received_at_ms: u64) -> Option<Value> {
    let value = match event {
        CardV2Event::RecordStatus(status) => serde_json::to_value(&status)
            .map(|v| json!({"kind": "record", "status": v}))
            .unwrap_or(Value::Null),
        CardV2Event::ToggleSwitch(sw) => {
            let (position, gesture) = match sw.position {
                SwitchPosition::On => ("on", "switch_on"),
                SwitchPosition::Off => ("off", "switch_off"),
            };
            let action = sw.action.wire_name();
            let switch_obj = serde_json::to_value(&sw).ok();
            json!({
                "kind": "toggle_switch",
                "switch": switch_obj,
                "position": position,
                "gesture": gesture,
                "action": action,
                "deviceAction": action,
                "source": "card_v2_switch",
                "receivedAtMs": received_at_ms,
            })
        }
        CardV2Event::Button(btn) => map_card_v2_button_event_to_json(&btn, received_at_ms),
        CardV2Event::Power(power) => {
            let power_val = serde_json::to_value(&power).unwrap_or(Value::Null);
            match power {
                reai_card_sdk::PowerEvent::Charging { charging, level } => {
                    let mut battery = serde_json::Map::new();
                    battery.insert("isCharging".to_string(), json!(charging));
                    battery.insert("charging".to_string(), json!(charging));
                    if let Some(lv) = level {
                        battery.insert("level".to_string(), json!(lv));
                    }
                    json!({
                        "kind": "power",
                        "power": power_val,
                        "battery": Value::Object(battery),
                    })
                }
                _ => {
                    if power_val.is_null() {
                        Value::Null
                    } else {
                        json!({"kind": "power", "power": power_val})
                    }
                }
            }
        }
        CardV2Event::Sync(sync) => serde_json::to_value(&sync)
            .map(|v| json!({"kind": "sync", "sync": v}))
            .unwrap_or(Value::Null),
        CardV2Event::UploadComplete(_) => json!({"kind": "upload_complete"}),
        _ => return None,
    };
    if value.is_null() {
        None
    } else {
        Some(value)
    }
}

fn spawn_card_v2_event_pump(
    device: &CardV2Device,
    peripheral: btleplug::platform::Peripheral,
) -> tokio::task::JoinHandle<()> {
    let mut events = device.subscribe_events();
    tokio::spawn(async move {
        let mut link_tick = tokio::time::interval(Duration::from_secs(3));
        link_tick.tick().await;
        loop {
            tokio::select! {
                recv_res = events.recv() => match recv_res {
                    Ok(event) => {
                        let received_at_ms = u64::try_from(now_unix_ms().max(0)).unwrap_or(0);
                        if let Some(value) = map_card_v2_event_to_json(event, received_at_ms) {
                            state().events.lock().expect("events lock").push(value);
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(_) => {
                        state()
                            .events
                            .lock()
                            .expect("events lock")
                            .push(json!({"kind": "disconnected"}));
                        break;
                    }
                },
                _ = link_tick.tick() => {
                    let is_conn = tokio::time::timeout(
                        Duration::from_millis(600),
                        peripheral.is_connected(),
                    )
                    .await;
                    if matches!(is_conn, Ok(Ok(false))) {
                        state()
                            .events
                            .lock()
                            .expect("events lock")
                            .push(json!({"kind": "disconnected"}));
                        break;
                    }
                }
            }
        }
    })
}

pub(crate) fn is_dyj_battery_charging(data: &Value) -> bool {
    if let Some(explicit) = data
        .get("isCharging")
        .or_else(|| data.get("charging"))
        .and_then(Value::as_bool)
    {
        return explicit;
    }
    let status_charging = data
        .get("status")
        .and_then(Value::as_str)
        .is_some_and(|s| s.trim().eq_ignore_ascii_case("charging"));
    if status_charging {
        return true;
    }
    match data.get("plugged") {
        Some(Value::Number(n)) => n.as_i64().unwrap_or(0) != 0,
        Some(Value::Bool(b)) => *b,
        Some(Value::String(s)) => {
            let trimmed = s.trim();
            !trimmed.is_empty()
                && !trimmed.eq_ignore_ascii_case("none")
                && !trimmed.eq_ignore_ascii_case("false")
                && !trimmed.eq_ignore_ascii_case("unplugged")
                && trimmed != "0"
        }
        _ => false,
    }
}

fn map_dyj_v1_event_to_json(
    evt: &str,
    ts: u64,
    data: Value,
    received_at_ms: u64,
) -> Option<Value> {
    let mapped = match evt {
        "record.segment" => json!({
            "kind": "record_segment",
            "ts": ts,
            "data": data,
        }),
        "record.state" | "record.stop" | "record.error" => {
            let is_rec = data
                .get("recording")
                .or_else(|| data.get("isRecording"))
                .or_else(|| data.get("is_recording"))
                .and_then(Value::as_bool)
                .unwrap_or(evt != "record.stop" && evt != "record.error");
            json!({
                "kind": "record",
                "status": {
                    "isRecording": is_rec,
                    "session": data.get("session"),
                    "error": data.get("error").or_else(|| data.get("code")),
                },
            })
        }
        _ if evt == "button.event" || evt.starts_with("button.") => {
            let suffix = evt.strip_prefix("button.").unwrap_or("");
            let btn_type = data
                .get("type")
                .or_else(|| data.get("gesture"))
                .or_else(|| data.get("event"))
                .or_else(|| data.get("action"))
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty() && *s != "event")
                .unwrap_or(suffix);
            if matches!(
                btn_type,
                "down"
                    | "up"
                    | "click"
                    | "double_click"
                    | "long_press"
                    | "long_press_start"
                    | "long_press_end"
            ) {
                let duration_ms = data
                    .get("duration_ms")
                    .or_else(|| data.get("durationMs"))
                    .cloned()
                    .unwrap_or(Value::Null);
                json!({
                    "kind": "button",
                    "gesture": btn_type,
                    "durationMs": duration_ms,
                    "deviceTs": ts,
                    "receivedAtMs": received_at_ms,
                })
            } else {
                return None;
            }
        }
        "camera.segment" | "camera.capture" | "camera.state" | "camera.error" => json!({
            "kind": "camera",
            "evt": evt,
            "ts": ts,
            "data": data,
        }),
        "sensor.data" => json!({
            "kind": "sensor",
            "evt": evt,
            "ts": ts,
            "data": data,
        }),
        "location.fix" => json!({
            "kind": "location",
            "evt": evt,
            "ts": ts,
            "data": data,
        }),
        "asr.partial" | "asr.final" | "asr.state" | "asr.error" => json!({
            "kind": "asr",
            "evt": evt,
            "ts": ts,
            "data": data,
        }),
        "upload.state" => {
            let st = data.get("state").and_then(Value::as_str).unwrap_or("");
            if st == "done" {
                json!({"kind": "upload_complete", "data": data})
            } else {
                json!({"kind": "sync", "sync": data})
            }
        }
        "ota.progress" => json!({
            "kind": "ota",
            "evt": evt,
            "ts": ts,
            "data": data,
        }),
        _ if evt.starts_with("battery.") => {
            let level = data.get("level").and_then(Value::as_u64);
            let charging = is_dyj_battery_charging(&data);
            json!({
                "kind": "power",
                "battery": {
                    "level": level,
                    "isCharging": charging,
                },
                "power": data,
            })
        }
        _ => return None,
    };
    Some(mapped)
}

fn spawn_dyj_v1_event_pump(device: &DyjV1Session) -> tokio::task::JoinHandle<()> {
    let mut events = device.subscribe_events();
    tokio::spawn(async move {
        loop {
            match events.recv().await {
                Ok(DyjV1Event::Event { evt, ts, data }) => {
                    let received_at_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| d.as_millis() as u64)
                        .unwrap_or(0);
                    if let Some(value) = map_dyj_v1_event_to_json(&evt, ts, data, received_at_ms) {
                        state().events.lock().expect("events lock").push(value);
                    }
                }
                Ok(DyjV1Event::Disconnected) => {
                    state()
                        .events
                        .lock()
                        .expect("events lock")
                        .push(json!({"kind": "disconnected"}));
                    break;
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(_) => break,
            }
        }
    })
}

fn spawn_board_event_pump(
    board: &BoardDevice,
    cached_info: Arc<Mutex<Option<reai_board_sdk::kernel::event::DeviceInfo>>>,
) -> tokio::task::JoinHandle<()> {
    let mut events = board.subscribe();
    tokio::spawn(async move {
        loop {
            match events.recv().await {
                Ok(BoardEvent::DeviceInfo(info)) => {
                    let level = info.battery_level;
                    let charging = info.battery_charging;
                    *cached_info.lock().unwrap() = Some(info);
                    state().events.lock().expect("events lock").push(json!({
                        "kind": "power",
                        "power": {
                            "charging": charging,
                            "level": level,
                        }
                    }));
                }
                Ok(BoardEvent::AiVoiceKey(ev)) => {
                    if ev.pressed {
                        state().events.lock().expect("events lock").push(json!({
                            "kind": "voice_key",
                            "pressed": true,
                        }));
                    }
                }
                Ok(BoardEvent::Connection(c)) if !c.connected => {
                    state()
                        .events
                        .lock()
                        .expect("events lock")
                        .push(json!({"kind": "disconnected"}));
                    break;
                }
                Ok(_) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(_) => break,
            }
        }
    })
}

// ── 状态快照与录音控制 ──────────────────────────────────────────

fn spawn_external_event_pump(device: &Arc<dyn RecorderDevice>) -> tokio::task::JoinHandle<()> {
    let mut events = device.subscribe_events();
    tokio::spawn(async move {
        loop {
            match events.recv().await {
                Ok(event) => {
                    let value = match event {
                        SdkDeviceEvent::RecordStatus(status) => serde_json::to_value(&status)
                            .map(|v| json!({"kind": "record", "status": v}))
                            .unwrap_or(Value::Null),
                        SdkDeviceEvent::Power(batt) => json!({
                            "kind": "power",
                            "battery": {
                                "level": batt.level,
                                "isCharging": batt.is_charging,
                            },
                        }),
                        SdkDeviceEvent::VoiceKey { pressed } => json!({
                            "kind": "voice_key",
                            "pressed": pressed,
                        }),
                        SdkDeviceEvent::Button { gesture } => {
                            let received_at_ms = std::time::SystemTime::now()
                                .duration_since(std::time::UNIX_EPOCH)
                                .map(|d| d.as_millis() as u64)
                                .unwrap_or(0);
                            map_external_button_event_to_json(&gesture, received_at_ms)
                                .unwrap_or(Value::Null)
                        }
                        SdkDeviceEvent::Disconnected => json!({
                            "kind": "disconnected",
                        }),
                    };
                    if !value.is_null() {
                        state().events.lock().expect("events lock").push(value);
                    }
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
            }
        }
    })
}

fn build_dyj_v1_snapshot_json(
    kind: DeviceKind,
    name: &str,
    meta: &DyjV1CachedMeta,
    batt_raw: &Value,
    stor_raw: &Value,
    rec_raw: &Value,
    wifi_raw: &Value,
    realtime_enabled: bool,
) -> Value {
    let level = batt_raw.get("level").and_then(Value::as_u64);
    let charging = is_dyj_battery_charging(batt_raw);

    let total_bytes = stor_raw.get("data_total_bytes").and_then(Value::as_u64);
    let free_bytes = stor_raw.get("data_free_bytes").and_then(Value::as_u64);
    let used_bytes = match (total_bytes, free_bytes) {
        (Some(t), Some(f)) => Some(t.saturating_sub(f)),
        _ => None,
    };
    let total_mb = total_bytes.map(|b| b / (1024 * 1024));
    let used_mb = used_bytes.map(|b| b / (1024 * 1024));
    let storage_val = match (total_mb, used_mb) {
        (Some(t), Some(u)) => json!({
            "total": t,
            "used": u,
            "totalBytes": total_bytes,
            "freeBytes": free_bytes,
            "usedBytes": used_bytes,
        }),
        _ => Value::Null,
    };

    let recording = rec_raw
        .get("recording")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let wifi_enabled = wifi_raw
        .get("wifi_enabled")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let wifi_ssid = wifi_raw
        .get("ssid")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let wifi_ip = wifi_raw
        .get("ip")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let wifi_connected = is_dyj_wifi_connected(wifi_raw);
    let caps = capabilities::dyj_v1_capabilities_for_firmware(
        meta.fw_version_code,
        meta.feature_bits,
    );

    json!({
        "deviceKind": kind.as_str(),
        "displayModel": kind.display_model(),
        "deviceName": name,
        "capabilities": caps,
        "battery": {
            "level": level,
            "isCharging": charging,
            "charging": charging,
        },
        "state": {
            "recording": recording,
            "wifiOpen": wifi_enabled,
            "wifiEnabled": wifi_enabled,
            "wifiConnected": wifi_connected,
            "ssid": wifi_ssid,
            "ip": wifi_ip,
        },
        "info": {
            "version": meta.fw_version,
            "firmwareVersion": meta.fw_version,
            "versionCode": meta.fw_version_code,
            "deviceName": name,
            "deviceId": meta.device_id,
            "wifiVersion": "",
            "wifiVersionCode": 0,
            "model": (!meta.model.is_empty()).then_some(meta.model.as_str()),
        },
        "storage": storage_val,
        "record": {
            "isRecording": recording,
            "recording": recording,
            "realtimeEnabled": realtime_enabled,
            "session": rec_raw.get("session"),
            "currentFile": rec_raw.get("current_file"),
            "files": rec_raw.get("files"),
        },
    })
}

fn is_dyj_disconnected_err<T>(res: &Result<T, DyjV1SdkError>) -> bool {
    matches!(res, Err(DyjV1SdkError::Disconnected { .. }))
}

fn extract_card_v2_wifi_open(state_val: &Value) -> bool {
    state_val
        .get("wifiOpen")
        .or_else(|| state_val.get("wifiEnabled"))
        .and_then(Value::as_bool)
        .unwrap_or(false)
}

async fn snapshot_device(active: &ActiveDevice) -> Result<Value, BridgeError> {
    let kind = active.kind();
    match active {
        ActiveDevice::External { device, .. } => {
            let snap = device.snapshot().await?;
            let caps = capabilities::HardwareCapabilities::from_sdk(snap.capabilities);
            let storage = snap.storage.map(|st| {
                json!({
                    "total": st.total_mb,
                    "used": st.used_mb,
                })
            });
            Ok(json!({
                "battery": {
                    "level": snap.battery.level,
                    "isCharging": snap.battery.is_charging,
                },
                "state": {
                    "wifiOpen": false,
                    "recording": snap.record.is_recording,
                },
                "info": {
                    "version": snap.fw_version,
                    "versionCode": 0,
                    "deviceName": snap.device_name,
                    "deviceId": snap.device_id,
                    "wifiVersion": "",
                    "wifiVersionCode": 0,
                },
                "storage": storage,
                "record": snap.record,
                "deviceKind": kind.as_str(),
                "displayModel": kind.display_model(),
                "deviceName": snap.device_name,
                "capabilities": caps,
            }))
        }
        ActiveDevice::CardV2DfuRecovery { id, name } => Ok(json!({
            "deviceKind": kind.as_str(),
            "displayModel": "录音卡 V2（恢复模式）",
            "deviceName": name,
            "capabilities": capabilities::card_v2_dfu_recovery_capabilities(),
            "battery": {
                "level": 0,
                "isCharging": false,
            },
            "state": {
                "wifiOpen": false,
                "recording": false,
            },
            "info": {
                "version": "恢复模式",
                "versionCode": 1,
                "deviceName": name,
                "deviceId": id,
                "wifiVersion": "",
                "wifiVersionCode": 0,
            },
            "storage": Value::Null,
            "record": {
                "isRecording": false,
            },
        })),
        ActiveDevice::CardV2 { device, name, .. } => {
            let battery_res = match device.battery().await {
                Ok(v) if v.level > 0 => Ok(v),
                _ => {
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    device.battery().await
                }
            };
            let battery = match battery_res {
                Ok(v) => serde_json::to_value(v).unwrap_or(Value::Null),
                Err(_) => device
                    .raw_command("BATTERY", None)
                    .await
                    .unwrap_or(Value::Null),
            };
            let state_res = match device.state().await {
                Ok(v) => Ok(v),
                Err(_) => {
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    device.state().await
                }
            };
            let state_val = match state_res {
                Ok(v) => serde_json::to_value(v).unwrap_or(Value::Null),
                Err(_) => device
                    .raw_command("STATE_INFO", None)
                    .await
                    .unwrap_or(Value::Null),
            };
            let wifi_open_now = extract_card_v2_wifi_open(&state_val);
            let info_res = match device.device_info().await {
                Ok(v) if !v.version.trim().is_empty() => Ok(v),
                _ => {
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    device.device_info().await
                }
            };
            let info = match info_res {
                Ok(v) => serde_json::to_value(v).unwrap_or(Value::Null),
                Err(_) => device
                    .raw_command("BASE_INFO", None)
                    .await
                    .unwrap_or(Value::Null),
            };
            let storage: Option<Value> = if wifi_open_now {
                None
            } else {
                // 0.2.0 旧固件 STATE_INFO 缺少 bootType 字段，SDK 的 device.storage() 内部强校验 state() 会失败；
                // 此处仅在已确认 wifi_open_now == false 时回退 raw STORAGE 读取。
                let typed = match device.storage().await {
                    Ok(v) => Ok(v),
                    Err(_) => {
                        tokio::time::sleep(Duration::from_millis(120)).await;
                        device.storage().await
                    }
                };
                match typed {
                    Ok(v) => serde_json::to_value(v).ok(),
                    Err(_) => device.raw_command("STORAGE", None).await.ok(),
                }
            };
            let record: Option<Value> = match device.record_status().await {
                Ok(v) => serde_json::to_value(v).ok(),
                Err(_) => {
                    tokio::time::sleep(Duration::from_millis(120)).await;
                    match device.record_status().await {
                        Ok(v) => serde_json::to_value(v).ok(),
                        Err(_) => device.raw_command("RECORD_STATUS", None).await.ok(),
                    }
                }
            };
            Ok(json!({
                "deviceKind": kind.as_str(),
                "displayModel": kind.display_model(),
                "deviceName": name,
                "capabilities": kind.capabilities(),
                "battery": battery,
                "state": state_val,
                "info": info,
                "storage": storage,
                "record": record,
            }))
        }
        ActiveDevice::DyjV1 {
            device,
            name,
            meta,
            realtime_active,
        } => {
            if !device.is_connected().await.unwrap_or(false) {
                return Err(BridgeError::disconnected());
            }
            let need_info = {
                let g = meta.lock().unwrap();
                g.fw_version.is_empty() || g.device_id.is_none()
            };
            if need_info {
                if let Ok(info_raw) = device.device_info(false).await {
                    update_dyj_v1_meta_from_info(meta, &info_raw);
                }
            }
            let batt_res = device.battery().await;
            let stor_res = device.storage().await;
            let rec_res = device.record_status().await;
            let wifi_res = device.wifi_status().await;
            if is_dyj_disconnected_err(&batt_res)
                && is_dyj_disconnected_err(&stor_res)
                && is_dyj_disconnected_err(&rec_res)
                && is_dyj_disconnected_err(&wifi_res)
            {
                return Err(BridgeError::disconnected());
            }
            let batt_raw = batt_res.unwrap_or(Value::Null);
            let stor_raw = stor_res.unwrap_or(Value::Null);
            let rec_raw = rec_res.unwrap_or(Value::Null);
            let wifi_raw = wifi_res.unwrap_or(Value::Null);
            if let Some(ssid) = wifi_raw
                .get("ssid")
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
            {
                meta.lock().unwrap().record_saved_ssid(ssid);
            }
            let cached_meta = meta.lock().unwrap().clone();
            Ok(build_dyj_v1_snapshot_json(
                kind,
                name,
                &cached_meta,
                &batt_raw,
                &stor_raw,
                &rec_raw,
                &wifi_raw,
                realtime_active.load(Ordering::SeqCst),
            ))
        }
        ActiveDevice::BoardV21 {
            board,
            name,
            recording,
            cached_info,
            ..
        } => {
            if !board.is_connected() {
                return Err(BridgeError::disconnected());
            }
            let info = match board.read_device_info().await {
                Ok(fresh) => {
                    *cached_info.lock().unwrap() = Some(fresh.clone());
                    Some(fresh)
                }
                Err(_) => cached_info.lock().unwrap().clone(),
            };
            let is_rec = recording.load(Ordering::SeqCst);
            let (level, charging, fw) = match info {
                Some(i) => (
                    Some(i.battery_level),
                    i.battery_charging,
                    i.firmware_version,
                ),
                None => (None, false, String::new()),
            };
            Ok(json!({
                "deviceKind": kind.as_str(),
                "displayModel": kind.display_model(),
                "deviceName": name,
                "capabilities": kind.capabilities(),
                "battery": {
                    "level": level,
                    "charging": charging,
                },
                "state": {
                    "recording": is_rec,
                },
                "info": {
                    "firmwareVersion": fw,
                },
                "storage": Value::Null,
                "record": {
                    "recording": is_rec,
                },
            }))
        }
    }
}

async fn record_action(active: &ActiveDevice, action: &str) -> Result<Value, BridgeError> {
    match action {
        "start" => record_start(active, None, None).await,
        "stop" => record_stop(active).await,
        _ => match active {
            ActiveDevice::CardV2 { device, .. } => {
                let result = device.toggle_recording().await.and_then(to_value);
                if let Err(error) = &result {
                    let probe = device.record_status().await.ok();
                    let st = device.state().await.ok();
                    return Err(BridgeError {
                        message: error.to_string(),
                        detail: Some(json!({
                            "command": "RECORD",
                            "action": action,
                            "record": probe,
                            "state": st,
                        })),
                    });
                }
                result.map_err(BridgeError::from)
            }
            ActiveDevice::DyjV1 { device, .. } => {
                let rec = device
                    .record_status()
                    .await
                    .ok()
                    .and_then(|v| v.get("recording").and_then(Value::as_bool))
                    .unwrap_or(false);
                if rec {
                    record_stop(active).await
                } else {
                    record_start(active, None, None).await
                }
            }
            ActiveDevice::BoardV21 { recording, .. } => {
                let prev = recording.load(Ordering::SeqCst);
                if prev {
                    record_stop(active).await
                } else {
                    record_start(active, None, None).await
                }
            }
            ActiveDevice::External { device, .. } => {
                let snap = device.snapshot().await?;
                if snap.record.is_recording {
                    record_stop(active).await
                } else {
                    record_start(active, None, None).await
                }
            }
            ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
                "录音卡处于恢复模式，请先完成固件升级".to_string(),
            )),
        },
    }
}

async fn ensure_sd_on_nrf(device: &CardV2Device) {
    if device.wifi_module_open().await.unwrap_or(false) {
        let _ = tokio::time::timeout(Duration::from_secs(6), device.close_wifi()).await;
    }
}

async fn record_start(
    active: &ActiveDevice,
    duration_secs: Option<u32>,
    segment_min: Option<u64>,
) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            ensure_sd_on_nrf(device).await;
            let res = match duration_secs.filter(|&d| d > 0) {
                Some(secs) => device.start_recording_with_duration(secs).await,
                None => device.start_recording().await,
            };
            match res {
                Ok(resp) => Ok(to_value(resp)?),
                Err(err) => {
                    if device
                        .record_status()
                        .await
                        .map(|s| s.is_recording)
                        .unwrap_or(false)
                    {
                        Ok(json!({"code": 0, "alreadyRecording": true}))
                    } else {
                        Err(err.into())
                    }
                }
            }
        }
        ActiveDevice::DyjV1 { device, .. } => {
            let _ = device.audio_capture_start().await;
            let mins = segment_min
                .filter(|&m| m > 0)
                .or_else(|| {
                    duration_secs
                        .filter(|&d| d > 0)
                        .map(|d| u64::from(d.div_ceil(60).max(1)))
                })
                .or(Some(5));
            Ok(device.record_start(mins, None).await?)
        }
        ActiveDevice::BoardV21 {
            board, recording, ..
        } => {
            if !board.is_connected() {
                return Err(BridgeError::disconnected());
            }
            recording.store(true, Ordering::SeqCst);
            Ok(json!({"recording": true, "mode": "stream_only"}))
        }
        ActiveDevice::External { device, .. } => {
            let st = device.start_record(duration_secs).await?;
            Ok(serde_json::to_value(&st).unwrap_or(json!({"recording": true})))
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
    }
}

async fn record_stop(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => match device.stop_recording().await {
            Ok(resp) => Ok(to_value(resp)?),
            Err(err) => {
                if matches!(
                    device.record_status().await,
                    Ok(status) if !status.is_recording
                ) {
                    Ok(json!({"code": 0, "alreadyStopped": true}))
                } else {
                    Err(err.into())
                }
            }
        },
        ActiveDevice::DyjV1 {
            device,
            realtime_active,
            ..
        } => {
            let res = device.record_stop().await?;
            if !realtime_active.load(Ordering::SeqCst) {
                let _ = device.audio_capture_stop().await;
            }
            Ok(res)
        }
        ActiveDevice::BoardV21 {
            board, recording, ..
        } => {
            recording.store(false, Ordering::SeqCst);
            board.stop_local_audio_reader();
            Ok(json!({"recording": false, "mode": "stream_only"}))
        }
        ActiveDevice::External { device, .. } => {
            let st = device.stop_record().await?;
            Ok(serde_json::to_value(&st).unwrap_or(json!({"recording": false})))
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
    }
}

async fn record_mark(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => Ok(device.raw_command("RECORD_MARK", None).await?),
        ActiveDevice::External { device, kind, .. } => {
            if !device.capabilities().has_mark_button {
                return Err(BridgeError::from(format!(
                    "{} 不支持语音重点打标",
                    kind.display_model()
                )));
            }
            Ok(device.mark().await?)
        }
        ActiveDevice::DyjV1 { .. } | ActiveDevice::BoardV21 { .. } => {
            Ok(json!({"marked": true, "localOnly": true}))
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
    }
}

// ── 统一实时音频流（16kHz / 单声道 / i16 小端 PCM） ────────────────

async fn realtime_open(out: Emitter) -> Result<(), BridgeError> {
    let active = active_device().await?;
    match active {
        ActiveDevice::CardV2 { device, .. } => realtime_open_card_v2(device, out).await,
        ActiveDevice::DyjV1 {
            device,
            realtime_active,
            ..
        } => realtime_open_dyj_v1(device, realtime_active, out).await,
        ActiveDevice::BoardV21 {
            board,
            audio_tx,
            recording,
            ..
        } => realtime_open_board_v21(board, audio_tx, recording, out).await,
        ActiveDevice::External { kind, device, .. } => {
            realtime_open_external(kind, device, out).await
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
    }
}

async fn realtime_open_external(
    kind: DeviceKind,
    device: Arc<dyn RecorderDevice>,
    out: Emitter,
) -> Result<(), BridgeError> {
    // 单例语义：已在推流时不再重复订阅/重置停止槽（Dart 侧偶发双开竞态，
    // 第二个 open 若重装停止槽会让第一个任务失去停止句柄、随后一次 close 整体退订）。
    if state()
        .realtime_stop
        .lock()
        .expect("realtime lock")
        .is_some()
    {
        out.progress(json!({ "state": "open", "deviceKind": kind.as_str(), "alreadyOpen": true }));
        return Ok(());
    }
    let mut audio = device.subscribe_audio();
    device.set_realtime_enabled(true).await?;
    let mut stop_rx = install_realtime_stop();
    out.progress(json!({
        "state": "open",
        "deviceKind": kind.as_str(),
    }));

    tokio::spawn(async move {
        let mut blocks: u64 = 0;
        let mut samples: u64 = 0;
        let mut gaps: u64 = 0;
        loop {
            tokio::select! {
                _ = &mut stop_rx => break,
                received = audio.recv() => match received {
                    Ok(chunk) => emit_pcm_chunk(
                        &out,
                        &chunk.samples,
                        chunk.sample_rate,
                        chunk.channels,
                        chunk.discontinuous,
                        &mut blocks,
                        &mut samples,
                        &mut gaps,
                    ),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        gaps += 1;
                        out.progress(json!({
                            "state": "gap",
                            "gapIndex": gaps,
                            "skipped": skipped,
                            "receivedSamples": samples,
                        }));
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        }
        let _ = device.set_realtime_enabled(false).await;
        out.ok(json!({
            "stopped": true,
            "blocks": blocks,
            "samples": samples,
            "gaps": gaps,
        }));
    });
    Ok(())
}

fn install_realtime_stop() -> tokio::sync::oneshot::Receiver<()> {
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
    let mut slot = state().realtime_stop.lock().expect("realtime lock");
    if let Some(previous) = slot.take() {
        let _ = previous.send(());
    }
    *slot = Some(stop_tx);
    stop_rx
}

fn emit_pcm_chunk(
    out: &Emitter,
    samples_slice: &[i16],
    sample_rate: u32,
    channels: u8,
    discontinuous: bool,
    blocks: &mut u64,
    samples: &mut u64,
    gaps: &mut u64,
) {
    if discontinuous {
        *gaps += 1;
        out.progress(json!({
            "state": "gap",
            "gapIndex": *gaps,
            "receivedSamples": *samples,
        }));
    }
    let mut bytes = Vec::with_capacity(samples_slice.len() * 2);
    for sample in samples_slice {
        bytes.extend_from_slice(&sample.to_le_bytes());
    }
    *blocks += 1;
    *samples += samples_slice.len() as u64;
    out.progress(json!({
        "state": "audio",
        "sampleRate": sample_rate,
        "channels": channels,
        "samples": samples_slice.len(),
        "receivedSamples": *samples,
        "bytes": bytes.len(),
        "pcm": BASE64.encode(bytes),
    }));
}

/// Card V2 firmware <= 0.3.19 PDM clock runs at ~15,578 Hz (-2.7% vs 16 kHz).
pub(crate) const CARD_V2_UNCALIBRATED_PDM_HZ: f64 = 15_578.0;
pub(crate) const CARD_V2_DRIFT_MAX_VERSION_CODE: u32 = 319;

/// Resample mono i16 PCM cleanly using fractional linear interpolation.
pub(crate) fn resample_mono_i16(samples: &[i16], src_rate_hz: f64, dst_rate_hz: f64) -> Vec<i16> {
    if samples.len() < 2
        || !src_rate_hz.is_finite()
        || !dst_rate_hz.is_finite()
        || src_rate_hz <= 0.0
        || dst_rate_hz <= 0.0
        || (src_rate_hz - dst_rate_hz).abs() < 1.0
    {
        return samples.to_vec();
    }
    let ratio = src_rate_hz / dst_rate_hz;
    let out_len = ((samples.len() as f64) / ratio).round().max(1.0) as usize;
    let mut out = Vec::with_capacity(out_len);
    let last_idx = samples.len() - 1;
    for i in 0..out_len {
        let pos = (i as f64) * ratio;
        let idx = (pos.floor() as usize).min(last_idx);
        let next = (idx + 1).min(last_idx);
        let frac = (pos - idx as f64).clamp(0.0, 1.0);
        let s0 = f64::from(samples[idx]);
        let s1 = f64::from(samples[next]);
        let interp = (s0 + (s1 - s0) * frac).round().clamp(f64::from(i16::MIN), f64::from(i16::MAX));
        out.push(interp as i16);
    }
    out
}

/// Stateful streaming linear resampler preserving fractional phase and boundary sample across chunks.
struct StreamingLinearResampler {
    step: f64,
    phase: f64,
    prev: Option<i16>,
}

impl StreamingLinearResampler {
    fn new(src_rate_hz: f64, dst_rate_hz: f64) -> Self {
        let step = if src_rate_hz > 0.0 && dst_rate_hz > 0.0 {
            src_rate_hz / dst_rate_hz
        } else {
            1.0
        };
        Self {
            step,
            phase: 0.0,
            prev: None,
        }
    }

    fn reset(&mut self) {
        self.phase = 0.0;
        self.prev = None;
    }

    fn process(&mut self, chunk: &[i16]) -> Vec<i16> {
        if chunk.is_empty() || (self.step - 1.0).abs() < 1e-6 {
            if let Some(&last) = chunk.last() {
                self.prev = Some(last);
            }
            return chunk.to_vec();
        }
        let mut combined = Vec::with_capacity(chunk.len() + 1);
        if let Some(p) = self.prev {
            combined.push(p);
        }
        combined.extend_from_slice(chunk);
        if combined.len() < 2 {
            self.prev = chunk.last().copied();
            return chunk.to_vec();
        }
        let mut pos = self.phase.max(0.0);
        let limit = (combined.len() - 1) as f64;
        let est_out = (((limit - pos) / self.step).ceil().max(0.0) as usize) + 1;
        let mut out = Vec::with_capacity(est_out);
        while pos <= limit + 1e-9 {
            let idx = (pos.floor() as usize).min(combined.len() - 2);
            let frac = (pos - idx as f64).clamp(0.0, 1.0);
            let s0 = f64::from(combined[idx]);
            let s1 = f64::from(combined[idx + 1]);
            let interp = (s0 + (s1 - s0) * frac)
                .round()
                .clamp(f64::from(i16::MIN), f64::from(i16::MAX));
            out.push(interp as i16);
            pos += self.step;
        }
        self.phase = pos - (combined.len() - 1) as f64;
        self.prev = combined.last().copied();
        out
    }
}

async fn realtime_open_card_v2(device: CardV2Device, out: Emitter) -> Result<(), BridgeError> {
    let fw_version_code = tokio::time::timeout(Duration::from_millis(1200), device.device_info())
        .await
        .ok()
        .and_then(|res| res.ok())
        .map(|info| info.version_code)
        .unwrap_or(0);
    let compensate_drift =
        fw_version_code > 0 && fw_version_code <= CARD_V2_DRIFT_MAX_VERSION_CODE;

    device.set_realtime_enabled(true).await?;
    let mut audio = device.subscribe_audio();
    let mut stop_rx = install_realtime_stop();
    out.progress(json!({
        "state": "open",
        "deviceKind": "card_v2",
        "driftCompensated": compensate_drift,
    }));

    tokio::spawn(async move {
        let mut blocks: u64 = 0;
        let mut samples: u64 = 0;
        let mut gaps: u64 = 0;
        let mut resampler = compensate_drift.then(|| {
            StreamingLinearResampler::new(
                CARD_V2_UNCALIBRATED_PDM_HZ,
                f64::from(reai_card_sdk::SAMPLE_RATE_HZ),
            )
        });
        loop {
            tokio::select! {
                _ = &mut stop_rx => break,
                received = audio.recv() => match received {
                    Ok(chunk) => {
                        if let Some(ref mut r) = resampler {
                            if chunk.discontinuous {
                                r.reset();
                            }
                            let resampled = r.process(&chunk.samples);
                            emit_pcm_chunk(
                                &out,
                                &resampled,
                                reai_card_sdk::SAMPLE_RATE_HZ,
                                chunk.channels,
                                chunk.discontinuous,
                                &mut blocks,
                                &mut samples,
                                &mut gaps,
                            );
                        } else {
                            emit_pcm_chunk(
                                &out,
                                &chunk.samples,
                                chunk.sample_rate,
                                chunk.channels,
                                chunk.discontinuous,
                                &mut blocks,
                                &mut samples,
                                &mut gaps,
                            );
                        }
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        gaps += 1;
                        if let Some(ref mut r) = resampler {
                            r.reset();
                        }
                        out.progress(json!({
                            "state": "gap",
                            "gapIndex": gaps,
                            "skipped": skipped,
                            "receivedSamples": samples,
                        }));
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                },
            }
        }
        let _ = device.set_realtime_enabled(false).await;
        out.ok(json!({
            "closed": true,
            "blocks": blocks,
            "receivedSamples": samples,
            "gaps": gaps,
        }));
    });
    Ok(())
}

async fn realtime_open_dyj_v1(
    device: Arc<DyjV1Session>,
    realtime_active: Arc<AtomicBool>,
    out: Emitter,
) -> Result<(), BridgeError> {
    if state()
        .realtime_stop
        .lock()
        .expect("realtime lock")
        .is_some()
    {
        out.progress(json!({
            "state": "open",
            "deviceKind": "dyj_v1",
            "alreadyOpen": true,
        }));
        return Ok(());
    }
    // 固件 `AudioStreamStartHandler` 会在引擎未运行时自动启动采集，少一次 BLE RTT。
    device.audio_stream_start().await?;
    realtime_active.store(true, Ordering::SeqCst);
    let mut audio = device.subscribe_audio();
    let mut stop_rx = install_realtime_stop();
    out.progress(json!({"state": "open", "deviceKind": "dyj_v1"}));

    tokio::spawn(async move {
        let mut blocks: u64 = 0;
        let mut samples: u64 = 0;
        let mut gaps: u64 = 0;
        loop {
            tokio::select! {
                _ = &mut stop_rx => break,
                received = audio.recv() => match received {
                    Ok(chunk) => emit_pcm_chunk(
                        &out,
                        &chunk.samples,
                        chunk.sample_rate,
                        chunk.channels,
                        chunk.discontinuous,
                        &mut blocks,
                        &mut samples,
                        &mut gaps,
                    ),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        gaps += 1;
                        out.progress(json!({
                            "state": "gap",
                            "gapIndex": gaps,
                            "skipped": skipped,
                            "receivedSamples": samples,
                        }));
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                },
            }
        }
        realtime_active.store(false, Ordering::SeqCst);
        let _ = device.audio_stream_stop().await;
        let still_recording = device
            .record_status()
            .await
            .ok()
            .and_then(|v| v.get("recording").and_then(Value::as_bool))
            .unwrap_or(false);
        if !still_recording {
            let _ = device.audio_capture_stop().await;
        }
        out.ok(json!({
            "closed": true,
            "blocks": blocks,
            "receivedSamples": samples,
            "gaps": gaps,
        }));
    });
    Ok(())
}

async fn realtime_open_board_v21(
    board: Arc<BoardDevice>,
    audio_tx: tokio::sync::broadcast::Sender<BoardPcmChunk>,
    recording: Arc<AtomicBool>,
    out: Emitter,
) -> Result<(), BridgeError> {
    if !board.is_connected() {
        return Err(BridgeError::disconnected());
    }
    let mut audio = audio_tx.subscribe();
    let lease_id = state()
        .board_lease_seq
        .fetch_add(1, Ordering::Relaxed)
        .max(1);
    let default_ttl_ms: u16 = 15_000;

    // 优先使用版本化 Timeline 连续租约；若固件较旧则回退旧版 FE63 会话读取
    let lease_mode = match board
        .start_board_audio(
            AudioTransport::BleGatt,
            AudioStreamScope::Timeline,
            lease_id,
            default_ttl_ms,
        )
        .await
    {
        Ok(st) => Some(st.ttl_ms.max(4_000)),
        Err(_) => {
            board
                .start_legacy_ble_session_reader()
                .map_err(|e| BridgeError::from(format!("开启键盘麦克风流失败: {e}")))?;
            None
        }
    };
    recording.store(true, Ordering::SeqCst);

    let mut stop_rx = install_realtime_stop();
    out.progress(json!({
        "state": "open",
        "deviceKind": "board_v21",
        "lease": lease_mode.is_some(),
    }));

    tokio::spawn(async move {
        let mut blocks: u64 = 0;
        let mut samples: u64 = 0;
        let mut gaps: u64 = 0;
        let hb_period = Duration::from_millis(u64::from(lease_mode.unwrap_or(12_000)) / 3);
        let mut hb_interval = tokio::time::interval(hb_period.max(Duration::from_secs(2)));
        hb_interval.tick().await; // skip immediate tick

        loop {
            tokio::select! {
                _ = &mut stop_rx => break,
                _ = hb_interval.tick(), if lease_mode.is_some() => {
                    if let Some(ttl) = lease_mode {
                        let _ = board.control_audio_stream(
                            AudioStreamAction::Heartbeat,
                            AudioTransport::BleGatt,
                            AudioStreamScope::Timeline,
                            lease_id,
                            ttl,
                        ).await;
                    }
                }
                received = audio.recv() => match received {
                    Ok(chunk) => emit_pcm_chunk(
                        &out,
                        &chunk.samples,
                        chunk.sample_rate,
                        chunk.channels,
                        chunk.discontinuous,
                        &mut blocks,
                        &mut samples,
                        &mut gaps,
                    ),
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(skipped)) => {
                        gaps += 1;
                        out.progress(json!({
                            "state": "gap",
                            "gapIndex": gaps,
                            "skipped": skipped,
                            "receivedSamples": samples,
                        }));
                    }
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        }
        recording.store(false, Ordering::SeqCst);
        if let Some(ttl) = lease_mode {
            let _ = board
                .control_audio_stream(
                    AudioStreamAction::Stop,
                    AudioTransport::BleGatt,
                    AudioStreamScope::Timeline,
                    lease_id,
                    ttl,
                )
                .await;
        }
        board.stop_local_audio_reader();
        out.ok(json!({
            "closed": true,
            "blocks": blocks,
            "receivedSamples": samples,
            "gaps": gaps,
        }));
    });
    Ok(())
}

// ── 文件同步、相机媒体同步与 Wi-Fi 配置 ─────────────────────────

fn normalize_mtime_sec(raw: u64) -> Option<u64> {
    let sec = if raw == 0 {
        return None;
    } else if raw > 1_000_000_000_000 {
        raw / 1000
    } else {
        raw
    };
    (1_577_836_800..=4_102_444_800).contains(&sec).then_some(sec)
}

fn build_dyj_file_entry(
    name: &str,
    size: u64,
    mtime_raw: u64,
    session_hint: Option<&str>,
    seq_hint: Option<u64>,
    synced: bool,
) -> Value {
    let parsed = parse_dyj_audio_filename(name);
    let session = session_hint
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .or_else(|| parsed.as_ref().and_then(|p| p.session.clone()));
    let seq = seq_hint.or_else(|| parsed.as_ref().and_then(|p| p.seq.map(u64::from)));
    let created_at = normalize_mtime_sec(mtime_raw);
    json!({
        "name": name,
        "size": size,
        "created_at": created_at,
        "session": session,
        "seq": seq,
        "synced": synced,
    })
}

fn is_dyj_wifi_connected(wifi_raw: &Value) -> bool {
    let state_str = wifi_raw.get("state").and_then(Value::as_str).unwrap_or("");
    let ip = wifi_raw
        .get("ip")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let ssid = wifi_raw
        .get("ssid")
        .and_then(Value::as_str)
        .map(str::trim)
        .unwrap_or("");
    let state_online = state_str.eq_ignore_ascii_case("connected")
        || state_str.eq_ignore_ascii_case("completed");
    (state_online && !ip.is_empty()) || (!ip.is_empty() && !ssid.is_empty())
}

async fn resolve_dyj_device_id(
    device: &DyjV1Session,
    meta: &Arc<Mutex<DyjV1CachedMeta>>,
) -> Option<String> {
    if let Some(id) = meta.lock().unwrap().device_id.clone() {
        return Some(id);
    }
    if let Ok(info) = device.device_info(false).await {
        update_dyj_v1_meta_from_info(meta, &info);
    }
    meta.lock().unwrap().device_id.clone()
}

async fn resolve_dyj_server_origin(
    device: &DyjV1Session,
    override_origin: Option<&str>,
) -> Option<String> {
    if let Some(o) = override_origin.map(str::trim).filter(|s| !s.is_empty()) {
        return extract_origin(o).or_else(|| Some(o.trim_end_matches('/').to_string()));
    }
    device
        .upload_config_get()
        .await
        .ok()
        .and_then(|c| c.get("url").and_then(Value::as_str).and_then(extract_origin))
}

async fn list_device_files(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::External { device, .. } => {
            let files = device.list_files().await?;
            Ok(serde_json::to_value(&files).unwrap_or_else(|_| Value::Array(Vec::new())))
        }
        ActiveDevice::CardV2 { device, .. } => {
            ensure_sd_on_nrf(device).await;
            Ok(device.list_files(None).await.and_then(to_value)?)
        }
        ActiveDevice::DyjV1 { device, meta, .. } => {
            let (agg, active_dev) = dyj_call_with_reconnect(device, |d| async move {
                d.record_list().await
            })
            .await
            .map_err(|(e, _)| BridgeError::from(e))?;
            let items = agg
                .get("items")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let mut seen_names = HashSet::new();
            let mut files = Vec::new();
            for it in items {
                let name = it.get("name").and_then(Value::as_str).unwrap_or_default();
                if name.is_empty() || !seen_names.insert(name.to_string()) {
                    continue;
                }
                let size = it.get("bytes").and_then(Value::as_u64).unwrap_or(0);
                let mtime = it.get("mtime").and_then(Value::as_u64).unwrap_or(0);
                let session = it.get("session").and_then(Value::as_str);
                let seq = it.get("seq").and_then(Value::as_u64);
                files.push(build_dyj_file_entry(name, size, mtime, session, seq, false));
            }
            // 兼顾已自动/手动上传并删源的云端暂存 .amr：3 秒内快速合并去重
            if let (Some(did), Some(origin)) = (
                resolve_dyj_device_id(&active_dev, meta).await,
                resolve_dyj_server_origin(&active_dev, None).await,
            ) {
                if let Ok(server) = DyjV1ServerClient::new(&origin) {
                    if let Ok(Ok(remote)) =
                        tokio::time::timeout(Duration::from_secs(3), server.list_files(&did)).await
                    {
                        for rf in remote.files {
                            let lower = rf.name.to_ascii_lowercase();
                            if !lower.ends_with(".amr") && !lower.ends_with(".wav") {
                                continue;
                            }
                            if seen_names.insert(rf.name.clone()) {
                                files.push(build_dyj_file_entry(
                                    &rf.name, rf.size, 0, None, None, true,
                                ));
                            }
                        }
                    }
                }
            }
            Ok(Value::Array(files))
        }
        ActiveDevice::BoardV21 { .. } | ActiveDevice::CardV2DfuRecovery { .. } => {
            Ok(Value::Array(Vec::new()))
        }
    }
}

struct ProgressTrackingWriter<W, F> {
    inner: W,
    written: u64,
    last_reported_bytes: u64,
    last_reported_at: std::time::Instant,
    on_progress: F,
}

impl<W, F> ProgressTrackingWriter<W, F>
where
    F: FnMut(u64),
{
    fn new(inner: W, on_progress: F) -> Self {
        Self {
            inner,
            written: 0,
            last_reported_bytes: 0,
            last_reported_at: std::time::Instant::now(),
            on_progress,
        }
    }

    fn written(&self) -> u64 {
        self.written
    }
}

impl<W, F> tokio::io::AsyncWrite for ProgressTrackingWriter<W, F>
where
    W: tokio::io::AsyncWrite + Unpin,
    F: FnMut(u64) + Unpin,
{
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<std::io::Result<usize>> {
        let res = std::pin::Pin::new(&mut self.inner).poll_write(cx, buf);
        if let std::task::Poll::Ready(Ok(n)) = res {
            if n > 0 {
                let prev = self.written;
                self.written += n as u64;
                let now = std::time::Instant::now();
                if prev == 0
                    || self.written.saturating_sub(self.last_reported_bytes) >= 4096
                    || now.duration_since(self.last_reported_at) >= Duration::from_secs(2)
                {
                    let total_written = self.written;
                    self.last_reported_bytes = total_written;
                    self.last_reported_at = now;
                    (self.on_progress)(total_written);
                }
            }
        }
        res
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        std::pin::Pin::new(&mut self.inner).poll_shutdown(cx)
    }
}

fn clean_download_filename(raw_name: &str) -> Result<String, BridgeError> {
    let base = raw_name
        .trim_start_matches('/')
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(raw_name)
        .trim();
    if base.is_empty() || base == "." || base == ".." {
        return Err(BridgeError::from(format!(
            "非法下载文件名: {raw_name:?}"
        )));
    }
    Ok(base.to_string())
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct CardV2TakenFileNaming {
    pub final_file_name: String,
    pub original_name: String,
    pub device_name: Option<String>,
}

pub(crate) fn resolve_card_v2_taken_file_naming(
    requested_name: Option<&str>,
    taken_name: &str,
    fallback_dev_name: &str,
) -> Result<CardV2TakenFileNaming, BridgeError> {
    let trimmed_taken = taken_name.trim();
    let original = match requested_name {
        Some(n) => clean_download_filename(n)?,
        None => {
            if !trimmed_taken.is_empty()
                && reai_card_sdk::RecordingStamp::parse(trimmed_taken).is_none()
            {
                clean_download_filename(trimmed_taken).unwrap_or_else(|_| "oldest.apm".to_string())
            } else if trimmed_taken.is_empty() {
                "oldest.apm".to_string()
            } else {
                "oldest".to_string()
            }
        }
    };
    let firmware_opt = (!trimmed_taken.is_empty()).then_some(trimmed_taken);
    let naming = reai_card_sdk::recording_file_name(&original, firmware_opt);
    let device_name = firmware_opt.map(str::to_owned).or_else(|| {
        (!fallback_dev_name.trim().is_empty()).then(|| fallback_dev_name.to_string())
    });
    Ok(CardV2TakenFileNaming {
        final_file_name: naming.file_name,
        original_name: original,
        device_name,
    })
}

pub(crate) fn should_allow_ble_keep_copy(version_code: u64) -> bool {
    version_code >= 320
}

async fn take_card_v2_file_with_progress(
    device: &CardV2Device,
    requested_name: Option<&str>,
    dir: &str,
    dev_name: &str,
    keep_remote: bool,
    out: Option<Emitter>,
) -> Result<Value, BridgeError> {
    use tokio::io::AsyncWriteExt as _;

    if keep_remote && requested_name.is_none() {
        return Err(BridgeError::from(
            "只读拷贝必须指定文件名，已中止以保护卡上原件".to_owned(),
        ));
    }

    let copy_before_delete = if keep_remote {
        let info = device.raw_command("BASE_INFO", None).await?;
        let version_code = info.get("versionCode").and_then(Value::as_u64).unwrap_or(0);
        if !should_allow_ble_keep_copy(version_code) {
            return Err(BridgeError::from(
                "主控固件低于 0.3.20，蓝牙读取会清理卡内文件，已中止以保护原件".to_owned(),
            ));
        }
        true
    } else {
        #[cfg(target_os = "android")]
        {
            let info = device.raw_command("BASE_INFO", None).await?;
            let version = info.get("version").and_then(Value::as_str).unwrap_or_default();
            if version.trim_start_matches('v') == "0.2.0" {
                return Err(BridgeError::from(
                    "主控 0.2.0 蓝牙取回会在手机校验前删除卡内录音。已保留卡上原件，请先备份或升级至支持保留原件的主控固件（0.3.20 起）。".to_owned()
                ));
            }
            requested_name.is_some()
                && info.get("versionCode").and_then(Value::as_u64).unwrap_or(0) >= 320
        }
        #[cfg(not(target_os = "android"))]
        {
            false
        }
    };
    ensure_sd_on_nrf(device).await;
    let dir_path = Path::new(dir);
    tokio::fs::create_dir_all(dir_path)
        .await
        .map_err(|e| BridgeError::from(format!("创建录音目录失败: {e}")))?;

    let part_seed = match requested_name {
        Some(n) => clean_download_filename(n)?,
        None => "oldest.apm".to_string(),
    };
    // The firmware may remove its source even when a notification never reaches Android.
    // Never truncate a previous attempt, including one left behind by a killed process.
    let mut attempt = 0;
    let (part_path, file) = loop {
        let path = if attempt == 0 {
            dir_path.join(format!("{part_seed}.ble.part"))
        } else {
            dir_path.join(format!("{part_seed}.{attempt}.ble.part"))
        };
        match tokio::fs::File::create_new(&path).await {
            Ok(file) => break (path, file),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => attempt += 1,
            Err(e) => return Err(BridgeError::from(format!("创建临时文件失败: {e}"))),
        }
    };
    let progress_label = part_seed.clone();
    let mut writer = ProgressTrackingWriter::new(file, move |bytes_written| {
        if let Some(emitter) = out {
            emitter.progress(json!({
                "stage": "download",
                "name": progress_label,
                "bytesWritten": bytes_written,
            }));
        }
    });

    let taken_res = match requested_name {
        Some(n) if copy_before_delete => device.copy_file_to(n, &mut writer).await,
        Some(n) => device.take_file_to(n, &mut writer).await,
        None => device.take_oldest_file_to(&mut writer).await,
    };
    let taken = match taken_res {
        Ok(t) => t,
        Err(e) => {
            let received = writer.written();
            let flush = writer.flush().await;
            drop(writer);
            if received == 0 {
                let _ = tokio::fs::remove_file(&part_path).await;
                return Err(BridgeError::from(e));
            }
            if let Err(flush_error) = flush {
                return Err(BridgeError::from(format!("{e}；写入临时文件失败: {flush_error}")));
            }
            return Err(BridgeError::from(format!(
                "{e}；已保留收到的 {received} 字节（{}），录音不完整", part_path.display()
            )));
        }
    };
    writer.flush().await.map_err(|e| BridgeError::from(format!("刷新临时文件失败: {e}")))?;
    drop(writer);

    let resolved = resolve_card_v2_taken_file_naming(requested_name, &taken.name, dev_name)?;
    let final_path = dir_path.join(&resolved.final_file_name);
    tokio::fs::rename(&part_path, &final_path).await
        .map_err(|e| BridgeError::from(format!("重命名录音文件失败: {e}")))?;

    if let Some(name) = requested_name.filter(|_| copy_before_delete) {
        // Keep the on-card copy if committing the verified local file fails.
        let saved = tokio::fs::File::open(&final_path).await
            .map_err(|e| BridgeError::from(format!("确认录音落盘失败: {e}")))?;
        saved.sync_all().await.map_err(|e| BridgeError::from(format!("保存录音失败: {e}")))?;
        if !keep_remote {
            if let Err(err) = device.delete_file(name).await {
                log::warn!("本机录音已保存，卡端原件保留: {err}");
            }
        }
    }

    let seg = reai_card_sdk::RecordingSegmentName::parse(&taken.name);
    let stamp = seg
        .as_ref()
        .map(|s| s.stamp)
        .or_else(|| reai_card_sdk::RecordingStamp::parse(&taken.name))
        .filter(|s| s.synced && (1_577_836_800..=4_102_444_800).contains(&s.timestamp));

    Ok(json!({
        "path": final_path.to_string_lossy(),
        "bytesWritten": taken.bytes_written,
        "originalName": resolved.original_name,
        "deviceName": resolved.device_name,
        "startAt": stamp.map(|s| s.timestamp),
        "timeSynced": stamp.map(|s| s.synced),
        "session": seg.as_ref().and_then(|s| s.session.clone()),
        "seq": seg.as_ref().and_then(|s| s.seq),
        "keptRemote": keep_remote,
    }))
}

#[derive(Debug, Clone)]
pub(crate) struct ValidatedV1Download {
    pub path: std::path::PathBuf,
    pub name: String,
    pub bytes_written: u64,
}

/// 点一机 V1 音频/相机媒体原子落盘与完整性校验：
/// 1. 统一写入 `<dest>.part`；
/// 2. 校验预期字节数非零且实际落盘字节数与预期严格一致；
/// 3. `.amr` 文件强制校验 `#!AMR-WB\n` 魔数头且包含至少 1 字节帧体；
/// 4. 任何下载中断或校验失败一律删除 `<dest>.part`，成功后原子 `rename` 到 `<dest>`。
pub(crate) async fn atomic_write_and_validate_v1_part<F, Fut>(
    dir: &Path,
    raw_name: &str,
    expected_bytes: Option<u64>,
    out: Option<Emitter>,
    stream_fn: F,
) -> Result<ValidatedV1Download, BridgeError>
where
    F: FnOnce(std::path::PathBuf) -> Fut,
    Fut: std::future::Future<Output = Result<u64, BridgeError>>,
{
    let clean_name = clean_download_filename(raw_name)?;
    if let Some(0) = expected_bytes {
        return Err(BridgeError::from(format!(
            "文件 {clean_name} 预期字节数为 0，拒绝落盘空文件"
        )));
    }
    tokio::fs::create_dir_all(dir)
        .await
        .map_err(|e| BridgeError::from(format!("创建下载目录失败: {e}")))?;

    let dest_path = dir.join(&clean_name);
    let part_path = dir.join(format!("{clean_name}.part"));
    let _ = tokio::fs::remove_file(&part_path).await;

    let reported_written = match stream_fn(part_path.clone()).await {
        Ok(w) => w,
        Err(err) => {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(err);
        }
    };

    if let Some(emitter) = out {
        emitter.progress(json!({
            "stage": "download",
            "name": clean_name,
            "bytesWritten": reported_written,
        }));
    }

    let actual_len = match tokio::fs::metadata(&part_path).await {
        Ok(m) => m.len(),
        Err(e) => {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(BridgeError::from(format!(
                "读取临时文件 {clean_name}.part 元数据失败: {e}"
            )));
        }
    };

    if actual_len == 0 || reported_written == 0 || actual_len != reported_written {
        let _ = tokio::fs::remove_file(&part_path).await;
        return Err(BridgeError::from(format!(
            "下载文件 {clean_name} 字节异常（reported={reported_written}, actual={actual_len}）"
        )));
    }

    if let Some(exp) = expected_bytes {
        if actual_len != exp {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(BridgeError::from(format!(
                "下载文件 {clean_name} 长度不完整：预期 {exp} 字节，实际 {actual_len} 字节"
            )));
        }
    }

    if clean_name.to_ascii_lowercase().ends_with(".amr") {
        use tokio::io::AsyncReadExt as _;
        let amr_magic = reai_dyj_sdk::audio::AMR_WB_MAGIC;
        let mut head = [0u8; 16];
        let n = match tokio::fs::File::open(&part_path).await {
            Ok(mut f) => match f.read(&mut head).await {
                Ok(n) => n,
                Err(e) => {
                    let _ = tokio::fs::remove_file(&part_path).await;
                    return Err(BridgeError::from(format!(
                        "校验 {clean_name}.part 文件头失败: {e}"
                    )));
                }
            },
            Err(e) => {
                let _ = tokio::fs::remove_file(&part_path).await;
                return Err(BridgeError::from(format!(
                    "打开 {clean_name}.part 文件头失败: {e}"
                )));
            }
        };
        if !head[..n].starts_with(amr_magic) || (actual_len as usize) <= amr_magic.len() {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(BridgeError::from(format!(
                "点一机录音文件 {clean_name} 缺少合法 #!AMR-WB 头或内容截断"
            )));
        }
    }

    if let Err(e) = tokio::fs::rename(&part_path, &dest_path).await {
        let _ = tokio::fs::remove_file(&part_path).await;
        return Err(BridgeError::from(format!(
            "原子重命名 {clean_name}.part 失败: {e}"
        )));
    }

    Ok(ValidatedV1Download {
        path: dest_path,
        name: clean_name,
        bytes_written: actual_len,
    })
}

pub(crate) async fn atomic_download_dyj_ap_file(
    client: &DyjV1ApClient,
    name: &str,
    dir: &Path,
    fallback_expected_bytes: Option<u64>,
    out: Option<Emitter>,
) -> Result<ValidatedV1Download, BridgeError> {
    use tokio::io::AsyncWriteExt as _;

    let clean_name = clean_download_filename(name)?;
    let ap_expected = client
        .list_files()
        .await
        .ok()
        .and_then(|list| {
            list.files
                .into_iter()
                .find(|f| f.name == clean_name)
                .map(|f| f.bytes)
        })
        .or(fallback_expected_bytes);

    let client = client.clone();
    let req_name = clean_name.clone();
    atomic_write_and_validate_v1_part(dir, &clean_name, ap_expected, out, move |part_path| async move {
        let file = tokio::fs::File::create(&part_path)
            .await
            .map_err(|e| BridgeError::from(format!("创建 {req_name}.part 失败: {e}")))?;
        let progress_name = req_name.clone();
        let mut writer = ProgressTrackingWriter::new(file, move |written| {
            if let Some(emitter) = out {
                emitter.progress(json!({
                    "stage": "download",
                    "name": progress_name,
                    "bytesWritten": written,
                }));
            }
        });
        let saved = client.download_file_to(&req_name, &mut writer).await?;
        writer
            .flush()
            .await
            .map_err(|e| BridgeError::from(format!("刷新 {req_name}.part 失败: {e}")))?;
        Ok(saved.bytes_written.min(writer.written()))
    })
    .await
}

pub(crate) async fn atomic_download_dyj_server_file(
    server: &DyjV1ServerClient,
    device_id: &str,
    name: &str,
    dir: &Path,
    expected_bytes: Option<u64>,
    out: Option<Emitter>,
) -> Result<ValidatedV1Download, BridgeError> {
    use tokio::io::AsyncWriteExt as _;

    let clean_name = clean_download_filename(name)?;
    let resolved_expected = match expected_bytes {
        Some(b) => Some(b),
        None => {
            let list = server.list_files(device_id).await?;
            let hit = list
                .files
                .into_iter()
                .find(|f| f.name == clean_name)
                .ok_or_else(|| {
                    BridgeError::from(format!("上传服务尚未找到文件 {clean_name}"))
                })?;
            Some(hit.size)
        }
    };

    let server = server.clone();
    let did = device_id.to_string();
    let req_name = clean_name.clone();
    atomic_write_and_validate_v1_part(
        dir,
        &clean_name,
        resolved_expected,
        out,
        move |part_path| async move {
            let file = tokio::fs::File::create(&part_path)
                .await
                .map_err(|e| BridgeError::from(format!("创建 {req_name}.part 失败: {e}")))?;
            let progress_name = req_name.clone();
            let mut writer = ProgressTrackingWriter::new(file, move |written| {
                if let Some(emitter) = out {
                    emitter.progress(json!({
                        "stage": "download",
                        "name": progress_name,
                        "bytesWritten": written,
                    }));
                }
            });
            let written = server.download_file_to(&did, &req_name, &mut writer).await?;
            writer
                .flush()
                .await
                .map_err(|e| BridgeError::from(format!("刷新 {req_name}.part 失败: {e}")))?;
            Ok(written)
        },
    )
    .await
}

async fn download_device_file(
    active: &ActiveDevice,
    name: &str,
    dir: &str,
    keep_remote: bool,
    out: Option<Emitter>,
) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, name: dev_name, .. } => {
            take_card_v2_file_with_progress(device, Some(name), dir, dev_name, keep_remote, out).await
        }
        ActiveDevice::DyjV1 {
            device,
            name: dev_name,
            meta,
            ..
        } => {
            let dir_path = Path::new(dir);
            let record_expected_bytes = device
                .record_list()
                .await
                .ok()
                .and_then(|agg| {
                    let clean = clean_download_filename(name).ok()?;
                    agg.get("items")?.as_array()?.iter().find_map(|it| {
                        let it_name = it.get("name")?.as_str()?;
                        (it_name == clean || it_name == name)
                            .then(|| it.get("bytes").and_then(Value::as_u64))
                            .flatten()
                    })
                });

            // 1) 若设备热点已开启且可达，优先走 SoftAP 8788 快传（强制 .part 落盘 + 非零预期字节 + #!AMR-WB 校验）
            if let Ok(ap_st) = device.ap_status().await {
                if ap_st.get("active").and_then(Value::as_bool) == Some(true) {
                    if let Ok(client) = DyjV1ApClient::from_status(&ap_st) {
                        if let Ok(saved) = atomic_download_dyj_ap_file(
                            &client,
                            name,
                            dir_path,
                            record_expected_bytes,
                            out,
                        )
                        .await
                        {
                            let _ = device.record_delete(name).await;
                            return Ok(json!({
                                "path": saved.path.to_string_lossy(),
                                "bytesWritten": saved.bytes_written,
                                "originalName": saved.name,
                                "deviceName": dev_name,
                            }));
                        }
                    }
                }
            }
            // 2) 通过配网上传服务取回：若服务器尚无该文件且设备连了 Wi-Fi，先触发单文件 upload.start 等完成
            let did = resolve_dyj_device_id(device, meta).await.ok_or_else(|| {
                BridgeError::from("未能读取点一机设备标识，请重连后重试同步".to_string())
            })?;
            let origin = resolve_dyj_server_origin(device, None).await.ok_or_else(|| {
                BridgeError::from("点一机未配置上传服务地址，请检查固件上传配置".to_string())
            })?;
            let server = DyjV1ServerClient::new(&origin)?;
            let clean_name = clean_download_filename(name)?;
            let mut server_expected = server
                .list_files(&did)
                .await
                .ok()
                .and_then(|list| {
                    list.files
                        .into_iter()
                        .find(|f| f.name == clean_name)
                        .map(|f| f.size)
                });

            if server_expected.is_none() {
                let wifi_st = device.wifi_status().await.unwrap_or(Value::Null);
                if !is_dyj_wifi_connected(&wifi_st) {
                    return Err(BridgeError::from(
                        "点一机 V1 尚未连接 Wi-Fi，请先在「Wi-Fi 设置」中连接网络后再同步离线录音"
                            .to_string(),
                    ));
                }
                device.upload_start(Some(name)).await?;
                let deadline = tokio::time::Instant::now() + Duration::from_secs(90);
                let mut upload_polls: u64 = 0;
                while tokio::time::Instant::now() < deadline {
                    tokio::time::sleep(Duration::from_millis(800)).await;
                    if let Ok(list) = server.list_files(&did).await {
                        if list
                            .files
                            .iter()
                            .any(|f| f.name == clean_name && f.size > 0)
                        {
                            break;
                        }
                    }
                    if let Ok(st) = device.upload_status().await {
                        let uploading = st.get("uploading").and_then(Value::as_bool).unwrap_or(false);
                        if uploading {
                            upload_polls += 1;
                            if let Some(emitter) = out {
                                emitter.progress(json!({
                                    "stage": "device_upload",
                                    "name": clean_name,
                                    "poll": upload_polls,
                                }));
                            }
                        }
                        let last_err = st
                            .get("last")
                            .and_then(|l| l.get("error"))
                            .and_then(Value::as_str)
                            .filter(|s| !s.is_empty());
                        let last_state = st
                            .get("last")
                            .and_then(|l| l.get("state"))
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        let last_name = st
                            .get("last")
                            .and_then(|l| l.get("name"))
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if (last_name == name || last_name == clean_name) && last_state == "failed" {
                            if let Some(err) = last_err {
                                return Err(BridgeError::from(format!("点一机上传录音失败：{err}")));
                            }
                        }
                        if !uploading {
                            break;
                        }
                    }
                }
                server_expected = server
                    .list_files(&did)
                    .await
                    .ok()
                    .and_then(|list| {
                        list.files
                            .into_iter()
                            .find(|f| f.name == clean_name)
                            .map(|f| f.size)
                    });
            }

            let saved = atomic_download_dyj_server_file(
                &server,
                &did,
                &clean_name,
                dir_path,
                server_expected.or(record_expected_bytes),
                out,
            )
            .await?;
            Ok(json!({
                "path": saved.path.to_string_lossy(),
                "bytesWritten": saved.bytes_written,
                "originalName": saved.name,
                "deviceName": dev_name,
            }))
        }
        ActiveDevice::BoardV21 { .. } => Err(BridgeError::from(
            "语音 AI 键盘无板载录音存储，仅支持实时音频流".to_string(),
        )),
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
        ActiveDevice::External { device, name: dev_name, .. } => {
            if let Some(emitter) = out {
                emitter.progress(json!({"stage": "download", "name": name, "bytesWritten": 0}));
            }
            let saved = device.download_file(name, dir).await?;
            Ok(json!({
                "path": saved.path.to_string_lossy(),
                "bytesWritten": saved.bytes_written,
                "originalName": saved.original_name,
                "deviceName": saved.device_name.or_else(|| Some(dev_name.clone())),
                "startAt": saved.start_at,
                "timeSynced": saved.time_synced,
                "parts": saved.parts,
            }))
        }
    }
}

async fn take_oldest_device_file(
    active: &ActiveDevice,
    dir: &str,
    out: Option<Emitter>,
) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, name: dev_name, .. } => {
            take_card_v2_file_with_progress(device, None, dir, dev_name, false, out).await
        }
        ActiveDevice::DyjV1 { device, .. } => {
            let Value::Array(mut files) = list_device_files(active).await? else {
                return Err(BridgeError::from("设备存储中暂无待取回的录音文件".to_string()));
            };
            files.sort_by_key(|f| f.get("created_at").and_then(Value::as_u64).unwrap_or(u64::MAX));
            let oldest_name = files
                .into_iter()
                .filter_map(|f| f.get("name").and_then(Value::as_str).map(str::to_owned))
                .find(|n| n.to_ascii_lowercase().ends_with(".amr"))
                .ok_or_else(|| BridgeError::from("设备存储中暂无待取回的录音文件".to_string()))?;
            let saved = download_device_file(active, &oldest_name, dir, false, out).await?;
            let _ = device.record_delete(&oldest_name).await;
            Ok(saved)
        }
        ActiveDevice::BoardV21 { .. } => Err(BridgeError::from(
            "语音 AI 键盘无板载录音存储，仅支持实时音频流".to_string(),
        )),
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
        ActiveDevice::External { device, name: dev_name, .. } => {
            let files = device.list_files().await?;
            let first = files.into_iter().next().ok_or_else(|| {
                BridgeError::from("设备存储中暂无待取回的录音文件".to_string())
            })?;
            if let Some(emitter) = out {
                emitter.progress(json!({
                    "stage": "download",
                    "name": first.name,
                    "bytesWritten": 0,
                }));
            }
            let saved = device.download_file(&first.name, dir).await?;
            let _ = device.delete_file(&first.name).await;
            Ok(json!({
                "path": saved.path.to_string_lossy(),
                "bytesWritten": saved.bytes_written,
                "originalName": saved.original_name,
                "deviceName": saved.device_name.or_else(|| Some(dev_name.clone())),
                "startAt": saved.start_at,
                "timeSynced": saved.time_synced,
                "parts": saved.parts,
            }))
        }
    }
}

async fn delete_device_file(active: &ActiveDevice, name: &str) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::External { device, .. } => {
            device.delete_file(name).await?;
            Ok(json!({"deleted": name}))
        }
        ActiveDevice::CardV2 { device, .. } => {
            Ok(device.delete_file(name).await.and_then(to_value)?)
        }
        ActiveDevice::DyjV1 { device, .. } => Ok(device.record_delete(name).await?),
        ActiveDevice::BoardV21 { .. } | ActiveDevice::CardV2DfuRecovery { .. } => {
            Ok(json!({"deleted": false}))
        }
    }
}

async fn camera_list(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::DyjV1 { device, .. } => {
            let (v, _) = dyj_call_with_reconnect(device, |d| async move { d.camera_list().await })
                .await
                .map_err(|(e, _)| BridgeError::from(e))?;
            Ok(v)
        }
        _ => Ok(json!({"total": 0, "items": []})),
    }
}

fn classify_dyj_media_kind(name: &str, kind_hint: Option<&str>) -> Option<&'static str> {
    match kind_hint.map(str::trim) {
        Some("photo") => return Some("photo"),
        Some("video") => return Some("video"),
        _ => {}
    }
    let low = name.trim().to_ascii_lowercase();
    if low.ends_with(".jpg") || low.ends_with(".jpeg") {
        Some("photo")
    } else if low.ends_with(".mp4") || low.ends_with(".mov") {
        Some("video")
    } else {
        None
    }
}

pub(crate) fn should_poll_dyj_upload_status(iter: usize) -> bool {
    iter > 0 && iter % 3 == 0
}

/// 同步点一机 V1 硬件按键拍摄的照片与视频（触发 `upload.start` 并从配网媒体服务拉取媒体到本地 `dir`）。
async fn camera_sync(
    active: &ActiveDevice,
    dir: &str,
    server_origin_override: Option<&str>,
) -> Result<Value, BridgeError> {
    let ActiveDevice::DyjV1 { device, meta, .. } = active else {
        return Ok(json!({"photos": [], "videos": [], "media": [], "pendingOnDevice": 0}));
    };

    let (cam, active_dev) =
        match dyj_call_with_reconnect(device, |d| async move { d.camera_list().await }).await {
            Ok((v, dev)) => (v, dev),
            Err(_) => (Value::Null, device.clone()),
        };
    let items = cam
        .get("items")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut mtime_by_name: HashMap<String, u64> = HashMap::new();
    let mut photo_items: Vec<Value> = Vec::new();
    let mut video_items: Vec<Value> = Vec::new();
    let mut pending_names: HashSet<String> = HashSet::new();
    for it in items {
        let name = it.get("name").and_then(Value::as_str).unwrap_or("");
        let kind_hint = it.get("kind").and_then(Value::as_str);
        let Some(media_kind) = classify_dyj_media_kind(name, kind_hint) else {
            continue;
        };
        if !name.is_empty() {
            pending_names.insert(name.to_string());
        }
        if let Some(m) = it.get("mtime").and_then(Value::as_u64) {
            if !name.is_empty() {
                if let Some(sec) = normalize_mtime_sec(m) {
                    mtime_by_name.insert(name.to_string(), sec);
                }
            }
        }
        if media_kind == "video" {
            video_items.push(it);
        } else {
            photo_items.push(it);
        }
    }

    let device_id = resolve_dyj_device_id(&active_dev, meta).await;
    let origin = resolve_dyj_server_origin(&active_dev, server_origin_override).await;
    let server = origin
        .as_deref()
        .and_then(|o| DyjV1ServerClient::new(o).ok());

    // 若设备上有未上传媒体且已连接 Wi-Fi，触发后台上传；优先用零 BLE 流量的 HTTP 探测落盘，
    // 节流 BLE upload_status 轮询降低 2.4GHz Wi-Fi/BLE 共存冲突。
    if !photo_items.is_empty() || !video_items.is_empty() {
        let (wifi_st, active_dev) =
            match dyj_call_with_reconnect(&active_dev, |d| async move { d.wifi_status().await })
                .await
            {
                Ok((v, dev)) => (v, dev),
                Err(_) => (Value::Null, active_dev.clone()),
            };
        if is_dyj_wifi_connected(&wifi_st) {
            if let Ok((_, active_dev)) = dyj_call_with_reconnect(&active_dev, |d| async move {
                d.upload_start(None).await
            })
            .await
            {
                let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
                let mut iter = 0usize;
                while tokio::time::Instant::now() < deadline {
                    tokio::time::sleep(Duration::from_millis(600)).await;
                    iter += 1;
                    if let (Some(did), Some(srv)) = (device_id.as_deref(), server.as_ref()) {
                        if let Ok(remote) = srv.list_files(did).await {
                            if !pending_names.is_empty()
                                && pending_names.iter().all(|p| {
                                    remote.files.iter().any(|rf| rf.name == *p && rf.size > 0)
                                })
                            {
                                break;
                            }
                        }
                    }
                    if !should_poll_dyj_upload_status(iter) {
                        continue;
                    }
                    if let Ok(st) = active_dev.upload_status().await {
                        if st.get("uploading").and_then(Value::as_bool) != Some(true) {
                            break;
                        }
                    }
                }
            }
        }
    }

    let mut downloaded_photos = Vec::new();
    let mut downloaded_videos = Vec::new();
    let mut downloaded_media = Vec::new();
    let dir_path = Path::new(dir);
    if let (Some(did), Some(server)) = (device_id, server) {
        if let Ok(remote_list) = server.list_files(&did).await {
            for rf in remote_list.files {
                let Some(media_type) = classify_dyj_media_kind(&rf.name, None) else {
                    continue;
                };
                if rf.size == 0 {
                    continue;
                }
                if let Ok(sf) = atomic_download_dyj_server_file(
                    &server,
                    &did,
                    &rf.name,
                    dir_path,
                    Some(rf.size),
                    None,
                )
                .await
                {
                    let captured_at = mtime_by_name.get(&sf.name).copied();
                    let entry = json!({
                        "name": sf.name,
                        "path": sf.path.to_string_lossy(),
                        "bytesWritten": sf.bytes_written,
                        "bytes": sf.bytes_written,
                        "capturedAt": captured_at,
                        "source": "dyj_camera",
                        "mediaType": media_type,
                    });
                    if media_type == "video" {
                        downloaded_videos.push(entry.clone());
                    } else {
                        downloaded_photos.push(entry.clone());
                    }
                    downloaded_media.push(entry);
                }
            }
        }
    }

    Ok(json!({
        "photos": downloaded_photos,
        "videos": downloaded_videos,
        "media": downloaded_media,
        "devicePhotos": photo_items,
        "deviceVideos": video_items,
        "pendingOnDevice": photo_items.len() + video_items.len(),
    }))
}

async fn dyj_button_status(active: &ActiveDevice) -> Result<Value, BridgeError> {
    let ActiveDevice::DyjV1 { device, .. } = active else {
        return Err(BridgeError::from("当前硬件不支持点一机物理按键配置".to_string()));
    };
    Ok(device.button_status().await?)
}

async fn dyj_led_hint(active: &ActiveDevice, mode: &str) -> Result<Value, BridgeError> {
    let ActiveDevice::DyjV1 { device, .. } = active else {
        return Ok(json!({"supported": false}));
    };
    let ok = match mode {
        "listening" => {
            let res = device.led_set("breathe", Some("mid"), Some(850), Some(60)).await;
            if res.is_err() {
                device
                    .led_set("blink", Some("mid"), Some(850), Some(60))
                    .await
                    .is_ok()
            } else {
                true
            }
        }
        "thinking" => device
            .led_set("blink", Some("mid"), Some(850), Some(30))
            .await
            .is_ok(),
        _ => device.led_clear().await.is_ok(),
    };
    Ok(json!({"ok": ok, "mode": mode}))
}

fn parse_card_control_updates(payload: &Value) -> Vec<(ControlInput, ControlAction)> {
    const FIELD_SPECS: [(&str, &str, ControlInput); 6] = [
        ("btnSingle", "btn_single", ControlInput::Button(ButtonGesture::Single)),
        ("btnDouble", "btn_double", ControlInput::Button(ButtonGesture::Double)),
        (
            "btnLongPress",
            "btn_long_press",
            ControlInput::Button(ButtonGesture::LongPress),
        ),
        (
            "btnLongRelease",
            "btn_long_release",
            ControlInput::Button(ButtonGesture::LongRelease),
        ),
        ("switchOn", "switch_on", ControlInput::Switch(SwitchPosition::On)),
        ("switchOff", "switch_off", ControlInput::Switch(SwitchPosition::Off)),
    ];
    let mut updates = Vec::new();
    for (camel, snake, input) in FIELD_SPECS {
        let val = payload
            .get(camel)
            .or_else(|| payload.get(snake))
            .and_then(Value::as_str);
        if let Some(raw) = val {
            updates.push((input, ControlAction::parse(raw.trim())));
        }
    }
    updates
}

const CARD_BUTTON_SWITCH_INPUTS: [ControlInput; 6] = [
    ControlInput::Button(ButtonGesture::Single),
    ControlInput::Button(ButtonGesture::Double),
    ControlInput::Button(ButtonGesture::LongPress),
    ControlInput::Button(ButtonGesture::LongRelease),
    ControlInput::Switch(SwitchPosition::On),
    ControlInput::Switch(SwitchPosition::Off),
];

const CARD_KV_WRITE_SETTLE: Duration = Duration::from_millis(180);
const CARD_KV_PERSIST_RETRY_BACKOFFS: [Duration; 3] = [
    Duration::from_millis(300),
    Duration::from_millis(600),
    Duration::from_millis(1000),
];

#[derive(Debug, Clone, PartialEq, Eq)]
enum CardControlOp {
    Clear(ControlInput),
    Set(ControlInput, ControlAction),
}

fn is_kv_persist_error(err: &CardSdkError) -> bool {
    matches!(err, CardSdkError::Device { code: 4, .. })
}

fn plan_card_control_ops(
    updates: &[(ControlInput, ControlAction)],
    current_raw: &HashMap<ControlInput, Option<String>>,
) -> (Vec<CardControlOp>, usize) {
    let mut last_idx_by_input: HashMap<ControlInput, usize> = HashMap::new();
    for (idx, (input, _)) in updates.iter().enumerate() {
        last_idx_by_input.insert(*input, idx);
    }

    let mut clears = Vec::new();
    let mut sets = Vec::new();
    let mut skipped = 0usize;

    for (idx, (input, action)) in updates.iter().enumerate() {
        if last_idx_by_input.get(input).copied() != Some(idx) {
            continue;
        }
        let existing_raw = current_raw.get(input).and_then(|v| v.as_deref());
        if *action == ControlAction::None {
            if existing_raw.is_none() {
                skipped += 1;
            } else {
                clears.push(CardControlOp::Clear(*input));
            }
        } else if existing_raw.map(str::trim) == Some(action.wire_name()) {
            skipped += 1;
        } else {
            sets.push(CardControlOp::Set(*input, action.clone()));
        }
    }

    clears.extend(sets);
    (clears, skipped)
}

async fn card_controls_get(active: &ActiveDevice) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false}));
    };
    let mut single = ControlAction::None;
    let mut double = ControlAction::None;
    let mut long_press = ControlAction::None;
    let mut long_release = ControlAction::None;
    let mut switch_on = ControlAction::None;
    let mut switch_off = ControlAction::None;

    for input in CARD_BUTTON_SWITCH_INPUTS {
        let action = device.control_action(input).await?;
        match input {
            ControlInput::Button(ButtonGesture::Single) => single = action,
            ControlInput::Button(ButtonGesture::Double) => double = action,
            ControlInput::Button(ButtonGesture::LongPress) => long_press = action,
            ControlInput::Button(ButtonGesture::LongRelease) => long_release = action,
            ControlInput::Switch(SwitchPosition::On) => switch_on = action,
            ControlInput::Switch(SwitchPosition::Off) => switch_off = action,
            ControlInput::Charge(_) => {}
        }
    }

    Ok(json!({
        "supported": true,
        "btnSingle": single.wire_name(),
        "btnDouble": double.wire_name(),
        "btnLongPress": long_press.wire_name(),
        "btnLongRelease": long_release.wire_name(),
        "switchOn": switch_on.wire_name(),
        "switchOff": switch_off.wire_name(),
    }))
}

fn build_kv_code4_error(
    err: CardSdkError,
    input: ControlInput,
    action: &ControlAction,
    written: usize,
    cleared: usize,
    skipped: usize,
    reclaimed_cache: &[&'static str],
) -> BridgeError {
    BridgeError {
        message: err.to_string(),
        detail: Some(json!({
            "command": "CONFIG_SET",
            "code": 4,
            "key": input.config_key(),
            "value": action.wire_name(),
            "written": written,
            "cleared": cleared,
            "skipped": skipped,
            "reclaimedCache": reclaimed_cache,
        })),
    }
}

async fn card_controls_set(active: &ActiveDevice, payload: &Value) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false, "applied": false}));
    };
    let updates = parse_card_control_updates(payload);
    if updates.is_empty() {
        return Ok(json!({
            "supported": true,
            "applied": true,
            "written": 0,
            "cleared": 0,
            "skipped": 0,
        }));
    }

    let mut current_raw: HashMap<ControlInput, Option<String>> = HashMap::new();
    for (input, _) in &updates {
        if !current_raw.contains_key(input) {
            let val = device.config_value(input.config_key()).await?;
            current_raw.insert(*input, val);
        }
    }

    let wants_long_release_non_none = updates
        .iter()
        .rev()
        .find(|(input, _)| *input == ControlInput::Button(ButtonGesture::LongRelease))
        .is_some_and(|(_, action)| *action != ControlAction::None);

    let (ops, skipped) = plan_card_control_ops(&updates, &current_raw);
    let mut written = 0usize;
    let mut cleared = 0usize;
    let mut reclaimed_long_release = false;
    let mut reclaimed_cache: Vec<&'static str> = Vec::new();

    for (idx, op) in ops.into_iter().enumerate() {
        if idx > 0 {
            tokio::time::sleep(CARD_KV_WRITE_SETTLE).await;
        }
        match op {
            CardControlOp::Clear(input) => {
                let mut res = device.clear_control_action(input).await;
                if let Err(err) = &res {
                    if is_kv_persist_error(err) {
                        for delay in CARD_KV_PERSIST_RETRY_BACKOFFS {
                            tokio::time::sleep(delay).await;
                            res = device.clear_control_action(input).await;
                            match &res {
                                Ok(()) => break,
                                Err(next) if is_kv_persist_error(next) => continue,
                                Err(_) => break,
                            }
                        }
                    }
                }
                match res {
                    Ok(()) => cleared += 1,
                    Err(err) => {
                        if is_kv_persist_error(&err) {
                            return Err(BridgeError {
                                message: err.to_string(),
                                detail: Some(json!({
                                    "command": "CONFIG_DEL",
                                    "code": 4,
                                    "key": input.config_key(),
                                    "written": written,
                                    "cleared": cleared,
                                    "skipped": skipped,
                                    "reclaimedCache": reclaimed_cache,
                                })),
                            });
                        }
                        return Err(err.into());
                    }
                }
            }
            CardControlOp::Set(input, action) => {
                match device.set_control_action(input, action.clone()).await {
                    Ok(()) => {
                        written += 1;
                        continue;
                    }
                    Err(err) if is_kv_persist_error(&err) => {}
                    Err(err) => return Err(err.into()),
                }

                // 第 1 次重试前：仅退避等待 SoftDevice 闪存队列空闲
                tokio::time::sleep(CARD_KV_PERSIST_RETRY_BACKOFFS[0]).await;
                match device.set_control_action(input, action.clone()).await {
                    Ok(()) => {
                        written += 1;
                        continue;
                    }
                    Err(err) if is_kv_persist_error(&err) => {}
                    Err(err) => return Err(err.into()),
                }

                // 第 2 次重试前：若不需要长按松手绑定，释放可能由旧版写入 `"none"` 占用的槽位
                if !wants_long_release_non_none && !reclaimed_long_release {
                    reclaimed_long_release = true;
                    if matches!(
                        device
                            .clear_config(ButtonGesture::LongRelease.config_key())
                            .await,
                        Ok(true)
                    ) {
                        reclaimed_cache.push(ButtonGesture::LongRelease.config_key());
                    }
                }
                tokio::time::sleep(CARD_KV_PERSIST_RETRY_BACKOFFS[1]).await;
                match device.set_control_action(input, action.clone()).await {
                    Ok(()) => {
                        written += 1;
                        continue;
                    }
                    Err(err) if is_kv_persist_error(&err) => {}
                    Err(err) => return Err(err.into()),
                }

                // 第 3 次重试前：若仍遇 code 4（高度疑似 16 槽已满），依次回收 App/SDK 自己的被动缓存键
                let mut done = false;
                if matches!(device.clear_config(BLE_WIFI_CRED_SUMMARY_KEY).await, Ok(true)) {
                    reclaimed_cache.push(BLE_WIFI_CRED_SUMMARY_KEY);
                    tokio::time::sleep(CARD_KV_WRITE_SETTLE).await;
                    match device.set_control_action(input, action.clone()).await {
                        Ok(()) => {
                            written += 1;
                            done = true;
                        }
                        Err(err) if is_kv_persist_error(&err) => {}
                        Err(err) => return Err(err.into()),
                    }
                }
                if done {
                    continue;
                }

                if matches!(
                    device
                        .clear_config(reai_card_sdk::BLE_WIFI_VERSION_CONFIG_KEY)
                        .await,
                    Ok(true)
                ) {
                    reclaimed_cache.push(reai_card_sdk::BLE_WIFI_VERSION_CONFIG_KEY);
                    tokio::time::sleep(CARD_KV_WRITE_SETTLE).await;
                    match device.set_control_action(input, action.clone()).await {
                        Ok(()) => {
                            written += 1;
                            continue;
                        }
                        Err(err) if is_kv_persist_error(&err) => {
                            return Err(build_kv_code4_error(
                                err,
                                input,
                                &action,
                                written,
                                cleared,
                                skipped,
                                &reclaimed_cache,
                            ));
                        }
                        Err(err) => return Err(err.into()),
                    }
                }

                tokio::time::sleep(CARD_KV_PERSIST_RETRY_BACKOFFS[2]).await;
                match device.set_control_action(input, action.clone()).await {
                    Ok(()) => {
                        written += 1;
                        continue;
                    }
                    Err(err) if is_kv_persist_error(&err) => {
                        return Err(build_kv_code4_error(
                            err,
                            input,
                            &action,
                            written,
                            cleared,
                            skipped,
                            &reclaimed_cache,
                        ));
                    }
                    Err(err) => return Err(err.into()),
                }
            }
        }
    }

    Ok(json!({
        "supported": true,
        "applied": true,
        "written": written,
        "cleared": cleared,
        "skipped": skipped,
    }))
}

async fn device_config_get(active: &ActiveDevice, payload: &Value) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false}));
    };
    let key = str_field(payload, "key").trim().to_string();
    if key.is_empty() || key.len() > 31 {
        return Err(BridgeError::from("配置键长度须在 1~31 字节之间".to_string()));
    }
    let value = device.config_value(&key).await?;
    Ok(json!({
        "supported": true,
        "key": key,
        "value": value,
    }))
}

async fn device_config_del(active: &ActiveDevice, payload: &Value) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false, "applied": false}));
    };
    let key = str_field(payload, "key").trim().to_string();
    if key.is_empty() || key.len() > 31 {
        return Err(BridgeError::from("配置键长度须在 1~31 字节之间".to_string()));
    }
    let mut res = device.clear_config(&key).await;
    if let Err(err) = &res {
        if is_kv_persist_error(err) {
            for delay in CARD_KV_PERSIST_RETRY_BACKOFFS {
                tokio::time::sleep(delay).await;
                res = device.clear_config(&key).await;
                match &res {
                    Ok(_) => break,
                    Err(next) if is_kv_persist_error(next) => continue,
                    Err(_) => break,
                }
            }
        }
    }
    let deleted = res?;
    Ok(json!({
        "supported": true,
        "applied": true,
        "key": key,
        "deleted": deleted,
    }))
}

async fn device_config_set(active: &ActiveDevice, payload: &Value) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false, "applied": false}));
    };
    let key = str_field(payload, "key").trim().to_string();
    let value = payload
        .get("value")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    let delete_if_empty = payload
        .get("deleteIfEmpty")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if key.is_empty() || key.len() > 31 {
        return Err(BridgeError::from("配置键长度须在 1~31 字节之间".to_string()));
    }
    if value.len() > 63 {
        return Err(BridgeError::from("配置值长度不能超过 63 字节".to_string()));
    }
    if delete_if_empty && value.is_empty() {
        let deleted = device.clear_config(&key).await?;
        return Ok(json!({
            "supported": true,
            "applied": true,
            "key": key,
            "value": "",
            "deleted": deleted,
        }));
    }

    match device.set_config(&key, &value).await {
        Ok(_) => {
            return Ok(json!({
                "supported": true,
                "applied": true,
                "key": key,
                "value": value,
            }));
        }
        Err(err) if is_kv_persist_error(&err) => {}
        Err(err) => return Err(err.into()),
    }

    tokio::time::sleep(CARD_KV_PERSIST_RETRY_BACKOFFS[0]).await;
    match device.set_config(&key, &value).await {
        Ok(_) => {
            return Ok(json!({
                "supported": true,
                "applied": true,
                "key": key,
                "value": value,
            }));
        }
        Err(err) if is_kv_persist_error(&err) => {}
        Err(err) => return Err(err.into()),
    }

    // 若遇 FDS code 4（高度疑似 16 槽已满），回收 App/SDK 被动缓存键后重试
    for cache_key in [
        BLE_WIFI_CRED_SUMMARY_KEY,
        reai_card_sdk::BLE_WIFI_VERSION_CONFIG_KEY,
    ] {
        if cache_key == key {
            continue;
        }
        if matches!(device.clear_config(cache_key).await, Ok(true)) {
            tokio::time::sleep(CARD_KV_WRITE_SETTLE).await;
            match device.set_config(&key, &value).await {
                Ok(_) => {
                    return Ok(json!({
                        "supported": true,
                        "applied": true,
                        "key": key,
                        "value": value,
                    }));
                }
                Err(err) if is_kv_persist_error(&err) => {}
                Err(err) => return Err(err.into()),
            }
        }
    }

    tokio::time::sleep(CARD_KV_PERSIST_RETRY_BACKOFFS[2]).await;
    device.set_config(&key, &value).await?;
    Ok(json!({
        "supported": true,
        "applied": true,
        "key": key,
        "value": value,
    }))
}

fn build_card_display_show_request(payload: &Value) -> Result<DisplayShowRequest, BridgeError> {
    let persistent = payload
        .get("persistent")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let timeout_ms = payload
        .get("timeoutMs")
        .and_then(Value::as_u64)
        .unwrap_or(4000)
        .clamp(1, u64::from(DISPLAY_TIMEOUT_MAX_MS)) as u32;

    if let Some(b64) = payload
        .get("bitmapBase64")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        let bytes = BASE64
            .decode(b64)
            .map_err(|e| BridgeError::from(format!("OLED 位图 Base64 无效: {e}")))?;
        if bytes.len() != DISPLAY_BITMAP_BYTES {
            return Err(BridgeError::from(format!(
                "OLED 位图长度必须为 {DISPLAY_BITMAP_BYTES} 字节，实际 {}",
                bytes.len()
            )));
        }
        return Ok(DisplayShowRequest::bitmap(bytes)
            .persistent(persistent)
            .timeout_ms(timeout_ms));
    }

    let lines: Vec<String> = payload
        .get("lines")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default();
    if lines.is_empty() {
        return Err(BridgeError::from("card_display.show 需要 bitmapBase64 或 lines".to_string()));
    }
    Ok(DisplayShowRequest::text(lines)
        .persistent(persistent)
        .timeout_ms(timeout_ms))
}

async fn card_display_show(active: &ActiveDevice, payload: &Value) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false, "shown": false}));
    };
    let req = build_card_display_show_request(payload)?;
    device.display_show(&req).await?;
    Ok(json!({"supported": true, "shown": true}))
}

async fn card_display_clear(active: &ActiveDevice) -> Result<Value, BridgeError> {
    let ActiveDevice::CardV2 { device, .. } = active else {
        return Ok(json!({"supported": false, "cleared": false}));
    };
    device.display_clear().await?;
    Ok(json!({"supported": true, "cleared": true}))
}

/// 点一机 V1 前向兼容端侧语音播报（`tts.speak`）：
/// - 若固件（如 `0.8.14`）返回 `code=1001`（未知命令），缓存 `tts_supported = Some(false)`，
///   返回干净的 `unsupported` 错误且绝不断开或污染当前 BLE 会话；
/// - 非 V1 硬件同样返回 `unsupported` 错误，供宿主无缝回退至手机扬声器 TTS。
async fn dyj_tts_speak(
    active: &ActiveDevice,
    text: &str,
    interrupt: Option<bool>,
) -> Result<Value, BridgeError> {
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return Err(BridgeError::from("tts.speak 播报文本不能为空".to_string()));
    }
    let ActiveDevice::DyjV1 { device, meta, .. } = active else {
        return Err(BridgeError {
            message: "unsupported: 当前连接设备不支持点一机端侧 tts.speak 语音播报".to_string(),
            detail: Some(json!({
                "code": "unsupported",
                "unsupported": true,
                "command": "tts.speak",
            })),
        });
    };

    let (cached_support, fw_version) = {
        let g = meta.lock().unwrap();
        (g.tts_supported, g.fw_version.clone())
    };
    if cached_support == Some(false) {
        let ver_label = if fw_version.is_empty() {
            "unknown"
        } else {
            fw_version.as_str()
        };
        return Err(BridgeError {
            message: format!(
                "unsupported: 点一机固件（v{ver_label}）暂不支持 tts.speak 语音播报"
            ),
            detail: Some(json!({
                "code": "unsupported",
                "unsupported": true,
                "command": "tts.speak",
                "fwVersion": fw_version,
            })),
        });
    }

    match device.tts_speak(trimmed, interrupt).await {
        Ok(data) => {
            meta.lock().unwrap().tts_supported = Some(true);
            Ok(json!({
                "supported": true,
                "spoken": true,
                "data": data,
            }))
        }
        Err(err) => match dyj_v1_session::classify_tts_speak_error(&err, &fw_version) {
            dyj_v1_session::DyjTtsError::Unsupported { code, message } => {
                meta.lock().unwrap().tts_supported = Some(false);
                Err(BridgeError {
                    message,
                    detail: Some(json!({
                        "code": "unsupported",
                        "unsupported": true,
                        "deviceCode": code,
                        "command": "tts.speak",
                        "fwVersion": fw_version,
                    })),
                })
            }
            dyj_v1_session::DyjTtsError::Other(_) => Err(BridgeError::from(err)),
        },
    }
}

fn map_dyj_sdk_command_error(err: DyjV1SdkError, cmd: &str, meta: &Mutex<DyjV1CachedMeta>) -> BridgeError {
    let fw_version = meta.lock().unwrap().fw_version.clone();
    match &err {
        DyjV1SdkError::Device { code: 1001, msg } => {
            let ver_label = if fw_version.trim().is_empty() {
                "unknown"
            } else {
                fw_version.trim()
            };
            BridgeError {
                message: format!(
                    "unsupported: 点一机固件（v{ver_label}）不支持 {cmd}（code=1001: {msg}）"
                ),
                detail: Some(json!({
                    "code": "unsupported",
                    "unsupported": true,
                    "deviceCode": 1001,
                    "command": cmd,
                    "fwVersion": fw_version,
                })),
            }
        }
        DyjV1SdkError::Device { code, msg } => BridgeError {
            message: format!("点一机 {cmd} 失败（code={code}: {msg}）"),
            detail: Some(json!({
                "deviceCode": code,
                "deviceMessage": msg,
                "command": cmd,
                "fwVersion": fw_version,
            })),
        },
        _ => BridgeError::from(err),
    }
}

fn is_recoverable_dyj_link_err(err: &DyjV1SdkError) -> bool {
    match err {
        DyjV1SdkError::Disconnected { .. } => true,
        DyjV1SdkError::Ble(msg) => {
            let low = msg.to_ascii_lowercase();
            low.contains("disconnected")
                || low.contains("peripheral not found")
                || low.contains("not connected")
                || low.contains("channel closed")
        }
        _ => false,
    }
}

async fn should_retry_dyj_link_err(
    device: &DyjV1Session,
    err: &DyjV1SdkError,
    try_idx: usize,
) -> bool {
    if try_idx >= 3 {
        return false;
    }
    let broken = is_recoverable_dyj_link_err(err)
        || (matches!(err, DyjV1SdkError::Timeout { .. })
            && !device.is_connected().await.unwrap_or(true));
    if broken {
        let _ = tokio::time::timeout(Duration::from_secs(1), device.disconnect()).await;
    }
    broken
}

async fn dyj_call_with_reconnect<F, Fut>(
    initial_dev: &Arc<DyjV1Session>,
    op: F,
) -> Result<(Value, Arc<DyjV1Session>), (DyjV1SdkError, Arc<Mutex<DyjV1CachedMeta>>)>
where
    F: Fn(Arc<DyjV1Session>) -> Fut,
    Fut: std::future::Future<Output = Result<Value, DyjV1SdkError>>,
{
    let mut cur_dev = initial_dev.clone();
    let mut cur_meta: Option<Arc<Mutex<DyjV1CachedMeta>>> = None;
    for try_idx in 0..4 {
        match op(cur_dev.clone()).await {
            Ok(v) => return Ok((v, cur_dev)),
            Err(err) if should_retry_dyj_link_err(&cur_dev, &err, try_idx).await => {
                if let Ok(ActiveDevice::DyjV1 { device, meta, .. }) = active_device().await {
                    cur_dev = device;
                    cur_meta = Some(meta);
                    continue;
                }
                return Err((
                    err,
                    cur_meta.unwrap_or_else(|| Arc::new(Mutex::new(DyjV1CachedMeta::default()))),
                ));
            }
            Err(err) => {
                return Err((
                    err,
                    cur_meta.unwrap_or_else(|| Arc::new(Mutex::new(DyjV1CachedMeta::default()))),
                ));
            }
        }
    }
    Err((
        DyjV1SdkError::Disconnected {
            command: "dyj".into(),
        },
        cur_meta.unwrap_or_else(|| Arc::new(Mutex::new(DyjV1CachedMeta::default()))),
    ))
}

async fn dispatch_dyj_v1_command(kind: &str, payload: &Value) -> Result<Value, BridgeError> {
    let parse_types = || -> Option<Vec<String>> {
        payload
            .get("types")
            .and_then(Value::as_array)
            .map(|arr| {
                arr.iter()
                    .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned))
                    .collect()
            })
            .filter(|v: &Vec<String>| !v.is_empty())
    };

    for try_idx in 0..4 {
        let active = active_device().await?;
        let ActiveDevice::DyjV1 { device, meta, .. } = active else {
            return Err(BridgeError {
                message: format!("unsupported: 当前连接设备不支持点一机扩展命令 {kind}"),
                detail: Some(json!({
                    "code": "unsupported",
                    "unsupported": true,
                    "command": kind,
                })),
            });
        };

        let res: Result<Value, DyjV1SdkError> = match kind {
        "dyj.device.info" => {
            let verbose = payload.get("verbose").and_then(Value::as_bool).unwrap_or(false);
            let info = device.device_info(verbose).await;
            if let Ok(ref v) = info {
                update_dyj_v1_meta_from_info(&meta, v);
            }
            info
        }
        "dyj.device.time" => {
            let epoch_ms = payload
                .get("epochMs")
                .or_else(|| payload.get("epoch_ms"))
                .and_then(Value::as_i64);
            device.device_time(epoch_ms).await
        }
        "dyj.device.reboot" => {
            let confirm = payload.get("confirm").and_then(Value::as_bool).unwrap_or(false);
            device.device_reboot(confirm).await
        }
        "dyj.ota.config.get" => device.ota_config_get().await,
        "dyj.ota.config.set" => {
            let url = payload.get("url").and_then(Value::as_str).unwrap_or("");
            device.ota_config_set(url).await
        }
        "dyj.sensor.status" => device.sensor_status().await,
        "dyj.sensor.read" => {
            let types = parse_types();
            device.sensor_read(types.as_deref()).await
        }
        "dyj.sensor.stream.start" => {
            let types = parse_types();
            let interval_ms = payload
                .get("intervalMs")
                .or_else(|| payload.get("interval_ms"))
                .and_then(Value::as_u64);
            device.sensor_stream_start(types.as_deref(), interval_ms).await
        }
        "dyj.sensor.stream.stop" => device.sensor_stream_stop().await,
        "dyj.location.status" => device.location_status().await,
        "dyj.location.get" => {
            let timeout_s = payload
                .get("timeoutS")
                .or_else(|| payload.get("timeout_s"))
                .and_then(Value::as_u64);
            device.location_get(timeout_s).await
        }
        "dyj.location.stream.start" => {
            let min_interval_s = payload
                .get("minIntervalS")
                .or_else(|| payload.get("min_interval_s"))
                .and_then(Value::as_u64);
            device.location_stream_start(min_interval_s).await
        }
        "dyj.location.stream.stop" => device.location_stream_stop().await,
        "dyj.camera.status" => device.camera_status().await,
        "dyj.camera.capture" => device.camera_capture().await,
        "dyj.camera.record.start" => {
            let max_s = payload
                .get("maxS")
                .or_else(|| payload.get("max_s"))
                .and_then(Value::as_u64);
            let segment_s = payload
                .get("segmentS")
                .or_else(|| payload.get("segment_s"))
                .and_then(Value::as_u64);
            device.camera_record_start(max_s, segment_s).await
        }
        "dyj.camera.record.stop" => device.camera_record_stop().await,
        "dyj.camera.record.status" => device.camera_record_status().await,
        "dyj.camera.delete" => {
            let name = str_field(payload, "name");
            device.camera_delete(&name).await
        }
        "dyj.vibrator.once" => {
            let duration_ms = payload
                .get("durationMs")
                .or_else(|| payload.get("duration_ms"))
                .and_then(Value::as_u64);
            let amplitude = payload
                .get("amplitude")
                .and_then(Value::as_u64)
                .and_then(|v| u8::try_from(v).ok());
            device.vibrator_once(duration_ms, amplitude).await
        }
        "dyj.vibrator.cancel" => device.vibrator_cancel().await,
        "dyj.volume.get" => device.volume_get().await,
        "dyj.volume.set" => {
            let stream = str_field(payload, "stream");
            let value = payload
                .get("value")
                .or_else(|| payload.get("level"))
                .and_then(Value::as_i64)
                .unwrap_or(-1);
            device.volume_set(&stream, value).await
        }
        "dyj.led.status" => device.led_status().await,
        "dyj.led.set" => {
            let pattern = str_field(payload, "pattern");
            let brightness = payload.get("brightness").and_then(Value::as_str);
            let priority = payload
                .get("priority")
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok());
            let timeout_s = payload
                .get("timeoutS")
                .or_else(|| payload.get("timeout_s"))
                .and_then(Value::as_u64);
            device.led_set(&pattern, brightness, priority, timeout_s).await
        }
        "dyj.led.clear" => device.led_clear().await,
        "dyj.button.bind.get" => device.button_bind_get().await,
        "dyj.button.bind.set" => {
            let gesture = str_field(payload, "gesture");
            let action = str_field(payload, "action");
            device.button_bind_set(&gesture, &action).await
        }
        "dyj.asr.status" => device.asr_status().await,
        "dyj.asr.config.get" => device.asr_config_get().await,
        "dyj.asr.config.set" => {
            let attach = payload.get("attach").and_then(Value::as_bool);
            let partial = payload.get("partial").and_then(Value::as_bool);
            device.asr_config_set(attach, partial).await
        }
        "dyj.asr.start" => {
            let mode = payload.get("mode").and_then(Value::as_str);
            let partial = payload.get("partial").and_then(Value::as_bool);
            let max_s = payload
                .get("maxS")
                .or_else(|| payload.get("max_s"))
                .and_then(Value::as_u64)
                .and_then(|v| u32::try_from(v).ok());
            device.asr_start(mode, partial, max_s).await
        }
        "dyj.asr.stop" => device.asr_stop().await,
        "dyj.hfp.status" => device.hfp_status().await,
        "dyj.hfp.enable" => {
            let auto_answer = payload
                .get("autoAnswer")
                .or_else(|| payload.get("auto_answer"))
                .and_then(Value::as_bool);
            let discoverable_sec = payload
                .get("discoverableSec")
                .or_else(|| payload.get("discoverable_sec"))
                .and_then(Value::as_u64);
            device.hfp_enable(auto_answer, discoverable_sec).await
        }
        "dyj.hfp.disable" => device.hfp_disable().await,
        "dyj.hfp.discoverable" => {
            let duration_sec = payload
                .get("durationSec")
                .or_else(|| payload.get("duration_sec"))
                .and_then(Value::as_u64);
            device.hfp_discoverable(duration_sec).await
        }
        "dyj.hfp.speak" => {
            let text = str_field(payload, "text");
            device.hfp_speak(&text).await
        }
        _ => {
            return Err(BridgeError::from(format!("unknown dyj command: {kind}")));
        }
    };

        if let Err(ref err) = res {
            if should_retry_dyj_link_err(&device, err, try_idx).await {
                continue;
            }
        }
        return res.map_err(|e| map_dyj_sdk_command_error(e, kind, &meta));
    }
    Err(BridgeError::disconnected())
}

async fn device_restart(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            let resp = device.restart().await?;
            Ok(json!({
                "ok": true,
                "action": "restart",
                "code": resp.code,
                "message": resp.message,
            }))
        }
        ActiveDevice::DyjV1 { device, meta, .. } => {
            let resp = device
                .device_reboot(true)
                .await
                .map_err(|e| map_dyj_sdk_command_error(e, "device.reboot", meta))?;
            Ok(json!({
                "ok": true,
                "action": "restart",
                "response": resp,
            }))
        }
        _ => Err(BridgeError::from("当前硬件不支持远程重启".to_string())),
    }
}

async fn device_shutdown(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            let resp = device.shutdown().await?;
            Ok(json!({
                "ok": true,
                "action": "shutdown",
                "code": resp.code,
                "message": resp.message,
            }))
        }
        _ => Err(BridgeError::from("当前硬件不支持远程关机".to_string())),
    }
}

/// 轻量级非侵入式蓝牙存活检查（供录音期间 <=12s 快速断连保底接力使用，避免完整 snapshot 5 条命令抢占实时流）。
async fn link_ping(active: &ActiveDevice) -> Result<Value, BridgeError> {
    let realtime_streaming = state()
        .realtime_stop
        .lock()
        .map(|g| g.is_some())
        .unwrap_or(false);
    match active {
        ActiveDevice::CardV2 {
            device, peripheral, ..
        } => {
            let is_conn = tokio::time::timeout(Duration::from_secs(2), peripheral.is_connected())
                .await
                .map_err(|_| BridgeError::disconnected())?
                .map_err(|_| BridgeError::disconnected())?;
            if !is_conn {
                return Err(BridgeError::disconnected());
            }
            if realtime_streaming {
                return Ok(json!({"alive": true, "streaming": true}));
            }
            let rec = tokio::time::timeout(Duration::from_secs(4), device.record_status())
                .await
                .map_err(|_| BridgeError::disconnected())??;
            Ok(json!({
                "alive": true,
                "record": serde_json::to_value(rec).unwrap_or(Value::Null),
            }))
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"alive": true, "dfu": true})),
        ActiveDevice::DyjV1 {
            device,
            realtime_active,
            ..
        } => {
            if !device.is_connected().await.unwrap_or(false) {
                return Err(BridgeError::disconnected());
            }
            if realtime_streaming || realtime_active.load(Ordering::SeqCst) {
                return Ok(json!({"alive": true, "streaming": true}));
            }
            let rec = device.record_status().await?;
            Ok(json!({
                "alive": true,
                "record": {
                    "isRecording": rec.get("recording").and_then(Value::as_bool).unwrap_or(false),
                    "session": rec.get("session"),
                },
            }))
        }
        ActiveDevice::BoardV21 { board, .. } => {
            if !board.is_connected() {
                return Err(BridgeError::disconnected());
            }
            Ok(json!({"alive": true}))
        }
        ActiveDevice::External { device, .. } => {
            let snap = tokio::time::timeout(Duration::from_secs(5), device.snapshot())
                .await
                .map_err(|_| BridgeError::disconnected())??;
            Ok(json!({
                "alive": true,
                "record": snap.record,
            }))
        }
    }
}

async fn camera_capture_and_fetch(
    active: &ActiveDevice,
    dir: &str,
    server_origin_override: Option<&str>,
) -> Result<Value, BridgeError> {
    let ActiveDevice::DyjV1 { device, meta, .. } = active else {
        return Err(BridgeError::from("当前设备不支持拍照识别".to_string()));
    };
    let cap = device.camera_capture().await?;
    let name = cap
        .get("name")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let bytes = cap.get("bytes").and_then(Value::as_u64).unwrap_or(0);
    if name.is_empty() {
        return Err(BridgeError::from("点一机拍照未返回文件名".to_string()));
    }

    let (wifi_st, active_dev) =
        match dyj_call_with_reconnect(device, |d| async move { d.wifi_status().await }).await {
            Ok((v, dev)) => (v, dev),
            Err(_) => (Value::Null, device.clone()),
        };
    if !is_dyj_wifi_connected(&wifi_st) {
        return Ok(json!({
            "name": name,
            "bytes": bytes,
            "wifiConnected": false,
            "downloaded": false,
            "error": "点一机尚未连接 Wi-Fi，照片已保存在设备，配网后可回传识别",
        }));
    }

    let Some(did) = resolve_dyj_device_id(&active_dev, meta).await else {
        return Ok(json!({
            "name": name,
            "bytes": bytes,
            "wifiConnected": true,
            "downloaded": false,
            "error": "未获取到点一机设备标识，请稍后重试",
        }));
    };
    let Some(origin) = resolve_dyj_server_origin(&active_dev, server_origin_override).await else {
        return Ok(json!({
            "name": name,
            "bytes": bytes,
            "wifiConnected": true,
            "downloaded": false,
            "error": "未配置点一机上传服务地址，暂时无法回传照片",
        }));
    };

    let target_name = name.clone();
    let active_dev = match dyj_call_with_reconnect(&active_dev, move |d| {
        let n = target_name.clone();
        async move { d.upload_start(Some(&n)).await }
    })
    .await
    {
        Ok((_, dev)) => dev,
        Err((e, _)) => {
            return Ok(json!({
                "name": name,
                "bytes": bytes,
                "wifiConnected": true,
                "downloaded": false,
                "error": format!("触发照片上传失败: {e}"),
            }));
        }
    };

    let server = DyjV1ServerClient::new(&origin)?;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(12);
    let mut iter = 0usize;
    while tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(500)).await;
        iter += 1;
        if let Ok(list) = server.list_files(&did).await {
            if list.files.iter().any(|f| f.name == name && f.size > 0) {
                break;
            }
        }
        if !should_poll_dyj_upload_status(iter) {
            continue;
        }
        let Ok(st) = active_dev.upload_status().await else {
            continue;
        };
        let last = st.get("last");
        let last_name = last.and_then(|l| l.get("name")).and_then(Value::as_str);
        let last_state = last.and_then(|l| l.get("state")).and_then(Value::as_str);
        if last_name == Some(name.as_str()) && last_state == Some("failed") {
            let err_msg = last
                .and_then(|l| l.get("error"))
                .and_then(Value::as_str)
                .unwrap_or("照片上传失败");
            return Ok(json!({
                "name": name,
                "bytes": bytes,
                "wifiConnected": true,
                "downloaded": false,
                "error": err_msg,
            }));
        }
        if st.get("uploading").and_then(Value::as_bool) != Some(true) {
            break;
        }
    }

    let dir_path = Path::new(dir);
    let expected = (bytes > 0).then_some(bytes);
    let mut saved_res =
        atomic_download_dyj_server_file(&server, &did, &name, dir_path, expected, None).await;
    if saved_res.is_err() {
        tokio::time::sleep(Duration::from_millis(600)).await;
        saved_res =
            atomic_download_dyj_server_file(&server, &did, &name, dir_path, expected, None).await;
    }

    if let Ok(sf) = saved_res {
        return Ok(json!({
            "name": sf.name,
            "path": sf.path.to_string_lossy(),
            "bytes": sf.bytes_written,
            "wifiConnected": true,
            "downloaded": true,
        }));
    }

    Ok(json!({
        "name": name,
        "bytes": bytes,
        "wifiConnected": true,
        "downloaded": false,
        "error": "照片尚未同步到云端暂存，请稍后在时间线查看",
    }))
}

fn extract_origin(url: &str) -> Option<String> {
    let idx = url.find("://")?;
    let rest = &url[idx + 3..];
    let host_end = rest.find('/').unwrap_or(rest.len());
    Some(format!("{}{}", &url[..idx + 3], &rest[..host_end]))
}

fn is_wifi_encryption_secured(encryption: Option<&str>) -> bool {
    let Some(raw) = encryption else {
        return false;
    };
    let trimmed = raw.trim();
    !trimmed.is_empty()
        && !trimmed.eq_ignore_ascii_case("open")
        && !trimmed.eq_ignore_ascii_case("none")
}

fn is_wifi_cred_unsupported_error(err: &CardSdkError) -> bool {
    matches!(err, CardSdkError::Device { code: 1, .. })
}

fn is_retryable_wifi_scan_error(err: &CardSdkError) -> bool {
    matches!(
        err,
        CardSdkError::Device { code: 1, .. } | CardSdkError::Timeout { .. }
    )
}

async fn ensure_wifi_open_card_v2(device: &CardV2Device) -> Result<bool, CardSdkError> {
    let was_open = device.state().await?.wifi_open;
    if !was_open {
        device.open_wifi().await?;
    }
    if !device.access_point_ready() {
        let _ = device.wait_for_ap_ready(Duration::from_secs(6)).await;
    }
    Ok(was_open)
}

async fn wifi_scan(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            ensure_wifi_open_card_v2(device).await?;
            let list = match device.scan_wifi().await {
                Ok(list) => list,
                Err(err) if is_retryable_wifi_scan_error(&err) => {
                    tokio::time::sleep(Duration::from_millis(1200)).await;
                    device.scan_wifi().await?
                }
                Err(err) => return Err(err.into()),
            };
            let items: Vec<Value> = list
                .into_iter()
                .map(|net| {
                    let secured = is_wifi_encryption_secured(net.encryption.as_deref());
                    json!({
                        "index": net.index,
                        "ssid": net.ssid,
                        "rssi": net.rssi,
                        "encryption": net.encryption,
                        "secured": secured,
                    })
                })
                .collect();
            Ok(Value::Array(items))
        }
        ActiveDevice::DyjV1 { device, .. } => {
            let (agg, _) = dyj_call_with_reconnect(device, |d| async move { d.wifi_scan().await })
                .await
                .map_err(|(e, _)| BridgeError::from(e))?;
            let items = agg
                .get("items")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let networks: Vec<Value> = items
                .into_iter()
                .filter(|it| {
                    it.get("frequency")
                        .and_then(Value::as_i64)
                        .is_none_or(|f| f < 5000)
                })
                .map(|it| {
                    let sec = it.get("security").and_then(Value::as_str);
                    json!({
                        "ssid": it.get("ssid").and_then(Value::as_str).unwrap_or_default(),
                        "rssi": it.get("rssi").and_then(Value::as_i64).unwrap_or(-70),
                        "secured": is_wifi_encryption_secured(sec),
                        "frequency": it.get("frequency"),
                    })
                })
                .collect();
            Ok(Value::Array(networks))
        }
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(Value::Array(Vec::new())),
    }
}

const BLE_WIFI_CRED_SUMMARY_KEY: &str = "ble_wcred";

fn encode_ssid_list_kv(ssids: &[String]) -> String {
    let clean: Vec<&str> = ssids
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    let header = format!("{}|", clean.len());
    if clean.is_empty() {
        return header;
    }
    let full = format!("{header}{}", clean.join("\n"));
    if full.len() <= 63 {
        return full;
    }
    let mut end = 63;
    while !full.is_char_boundary(end) {
        end -= 1;
    }
    full[..end].to_owned()
}

fn decode_ssid_list_kv(raw: &str) -> Vec<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let Some((count_str, body)) = trimmed.split_once('|') else {
        return trimmed
            .lines()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
            .collect();
    };
    let count = count_str.trim().parse::<usize>().unwrap_or(0).min(16);
    if count == 0 {
        return Vec::new();
    }
    let mut items: Vec<String> = body
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
        .collect();
    if items.len() > count {
        items.truncate(count);
    }
    while items.len() < count {
        items.push(format!("已保存网络 {}", items.len() + 1));
    }
    items
}

async fn sync_ble_wifi_creds_kv(
    device: &CardV2Device,
    creds: &[reai_card_sdk::WifiCredential],
) {
    let ssids: Vec<String> = creds
        .iter()
        .map(|c| c.ssid.trim().to_owned())
        .filter(|s| !s.is_empty())
        .collect();
    let encoded = encode_ssid_list_kv(&ssids);
    if let Ok(Some(existing)) = device.config_value(BLE_WIFI_CRED_SUMMARY_KEY).await {
        if existing == encoded {
            return;
        }
    }
    let _ = device.set_config(BLE_WIFI_CRED_SUMMARY_KEY, &encoded).await;
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct CardV2AutoConnectOk {
    ssid: String,
    ip: Option<String>,
}

fn parse_autoconnect_ok_payload(val: &Value) -> Option<CardV2AutoConnectOk> {
    let code = val.get("code").and_then(Value::as_i64).unwrap_or(0);
    if code != 0 {
        return None;
    }
    let ssid = val
        .get("ssid")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_owned();
    let ip = val
        .get("ip")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    Some(CardV2AutoConnectOk { ssid, ip })
}

fn should_use_card_v2_autoconnect_for_saved_wifi(
    password: &str,
    ssid: &str,
    saved_ssids: &[String],
) -> bool {
    let target = ssid.trim();
    password.is_empty()
        && !target.is_empty()
        && saved_ssids.iter().any(|s| s.trim() == target)
}

async fn autoconnect_card_v2_wifi(
    device: &CardV2Device,
    out: Option<Emitter>,
) -> Result<Option<CardV2AutoConnectOk>, CardSdkError> {
    let mut events = device.subscribe_events();
    match device.raw_command("WIFI_AUTOCONNECT", None).await {
        Ok(val) => return Ok(parse_autoconnect_ok_payload(&val)),
        Err(CardSdkError::Device { code: 1, .. }) => return Ok(None),
        Err(CardSdkError::Timeout { .. }) => {}
        Err(other) => return Err(other),
    }

    let started = tokio::time::Instant::now();
    let mut deadline = started + Duration::from_secs(15);
    let hard_cap = started + Duration::from_secs(35);

    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            break;
        }
        match tokio::time::timeout(remaining, events.recv()).await {
            Ok(Ok(CardV2Event::Sync(sync)))
                if sync.state == Some(reai_card_sdk::SyncState::Connecting) =>
            {
                if sync.code.is_none() {
                    deadline = hard_cap;
                    if let Some(emitter) = out {
                        if let Some(s) = sync
                            .ssid
                            .as_deref()
                            .or(sync.message.as_deref())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        {
                            emitter.progress(json!({
                                "stage": "wifi",
                                "percent": 8,
                                "text": format!("正在自动连接已保存网络 {s}…"),
                            }));
                        }
                    }
                } else if sync.code == Some(0) {
                    let ssid = sync
                        .ssid
                        .or(sync.message)
                        .map(|s| s.trim().to_owned())
                        .unwrap_or_default();
                    let ip = sync
                        .ip
                        .map(|s| s.trim().to_owned())
                        .filter(|s| !s.is_empty());
                    return Ok(Some(CardV2AutoConnectOk { ssid, ip }));
                } else if sync.code == Some(1) {
                    return Ok(None);
                }
            }
            Ok(Ok(_)) => {}
            Ok(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => {}
            Ok(Err(tokio::sync::broadcast::error::RecvError::Closed)) => {
                return Err(CardSdkError::Disconnected);
            }
            Err(_) => break,
        }
    }

    if let Ok(status) = device.wifi_status().await {
        if status.connected {
            return Ok(Some(CardV2AutoConnectOk {
                ssid: status
                    .ssid
                    .map(|s| s.trim().to_owned())
                    .unwrap_or_default(),
                ip: status
                    .ip
                    .map(|s| s.trim().to_owned())
                    .filter(|s| !s.is_empty()),
            }));
        }
    }
    Ok(None)
}

fn map_dyj_wifi_connect_result(ssid: &str, resp: Value) -> Result<Value, BridgeError> {
    if resp.get("connected").and_then(Value::as_bool) == Some(true) {
        return Ok(resp);
    }
    let phase = resp.get("phase").and_then(Value::as_str).unwrap_or("");
    let msg = match phase {
        "auth" => format!("Wi-Fi「{ssid}」密码错误，请核对后重试"),
        "dhcp" => format!("Wi-Fi「{ssid}」获取 IP 地址失败（DHCP 超时），请重试"),
        "timeout" => format!("连接 Wi-Fi「{ssid}」超时，请确认路由器在 2.4GHz 范围内后重试"),
        _ => format!("连接 Wi-Fi「{ssid}」失败，请确认信号与密码后重试"),
    };
    Err(BridgeError::from(msg))
}

async fn wifi_connect(
    active: &ActiveDevice,
    ssid: &str,
    password: &str,
) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            ensure_wifi_open_card_v2(device).await?;
            if password.is_empty() {
                if let Ok(status) = device.wifi_status().await {
                    if status.connected
                        && status.ssid.as_deref().map(str::trim) == Some(ssid.trim())
                    {
                        return Ok(json!({
                            "code": 0,
                            "message": "already connected",
                            "ssid": ssid,
                            "ip": status.ip,
                        }));
                    }
                }
                let creds = device.list_wifi_credentials().await.unwrap_or_default();
                let saved_ssids: Vec<String> = creds.into_iter().map(|c| c.ssid).collect();
                if should_use_card_v2_autoconnect_for_saved_wifi(password, ssid, &saved_ssids) {
                    if let Some(ok) = autoconnect_card_v2_wifi(device, None).await? {
                        if ok.ssid.is_empty() || ok.ssid.trim() == ssid.trim() {
                            return Ok(json!({
                                "code": 0,
                                "message": "ok",
                                "ssid": ssid,
                                "ip": ok.ip,
                            }));
                        }
                    }
                    return Err(BridgeError::from(format!(
                        "WIFI_SAVED_PASSWORD_REQUIRED|{ssid}|无法通过录音卡已保存凭据自动连上「{ssid}」，请重新输入密码连接"
                    )));
                }
            }
            let connected = device.connect_wifi(ssid, password).await?;
            if let Ok(creds) = device.list_wifi_credentials().await {
                sync_ble_wifi_creds_kv(device, &creds).await;
            }
            Ok(to_value(connected)?)
        }
        ActiveDevice::DyjV1 { device, meta, .. } => {
            let pwd = if password.is_empty() {
                None
            } else {
                Some(password)
            };
            let resp = device.wifi_connect(ssid, pwd, None).await?;
            let ok = map_dyj_wifi_connect_result(ssid, resp)?;
            meta.lock().unwrap().record_saved_ssid(ssid);
            Ok(ok)
        }
        ActiveDevice::BoardV21 { .. } => {
            Err(BridgeError::from("语音 AI 键盘不支持设备端 Wi-Fi 配置".to_string()))
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
        ActiveDevice::External { kind, .. } => Err(BridgeError::from(format!(
            "{} 不支持设备端 Wi-Fi 配置",
            kind.display_model()
        ))),
    }
}

async fn cached_wifi_creds_from_ble_kv(device: &CardV2Device) -> Value {
    let cached = device
        .config_value(BLE_WIFI_CRED_SUMMARY_KEY)
        .await
        .ok()
        .flatten()
        .map(|raw| decode_ssid_list_kv(&raw))
        .unwrap_or_default();
    let arr: Vec<Value> = cached
        .into_iter()
        .map(|ssid| json!({"ssid": ssid}))
        .collect();
    Value::Array(arr)
}

async fn wifi_open(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            let res = device.open_wifi().await?;
            if !device.access_point_ready() {
                let _ = device.wait_for_ap_ready(Duration::from_secs(6)).await;
            }
            Ok(to_value(res)?)
        }
        ActiveDevice::DyjV1 { device, .. } => Ok(device.wifi_status().await?),
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"enabled": false})),
    }
}

async fn wifi_close(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => Ok(device.close_wifi().await.and_then(to_value)?),
        ActiveDevice::DyjV1 { .. }
        | ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"closed": true})),
    }
}

async fn wifi_credentials(active: &ActiveDevice, passive: bool) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            let was_open = device.state().await?.wifi_open;
            if was_open {
                if !device.access_point_ready() {
                    let _ = device.wait_for_ap_ready(Duration::from_secs(6)).await;
                }
                return match device.list_wifi_credentials().await {
                    Ok(creds) => {
                        sync_ble_wifi_creds_kv(device, &creds).await;
                        Ok(to_value(creds)?)
                    }
                    Err(err) if is_wifi_cred_unsupported_error(&err) => {
                        Ok(cached_wifi_creds_from_ble_kv(device).await)
                    }
                    Err(err) => Err(err.into()),
                };
            }
            if passive {
                return Ok(cached_wifi_creds_from_ble_kv(device).await);
            }
            if device
                .record_status()
                .await
                .map(|r| r.is_recording)
                .unwrap_or(false)
            {
                return Err(BridgeError::from(
                    "正在录音中，暂不开启 Wi-Fi 读取凭据".to_string(),
                ));
            }
            device.open_wifi().await?;
            if !device.access_point_ready() {
                let _ = device.wait_for_ap_ready(Duration::from_secs(6)).await;
            }
            let creds = device.list_wifi_credentials().await;
            if let Ok(ref list) = creds {
                sync_ble_wifi_creds_kv(device, list).await;
            }
            close_wifi_quietly(device).await;
            match creds {
                Ok(list) => Ok(to_value(list)?),
                Err(err) if is_wifi_cred_unsupported_error(&err) => {
                    Ok(cached_wifi_creds_from_ble_kv(device).await)
                }
                Err(err) => Err(err.into()),
            }
        }
        ActiveDevice::DyjV1 { device, meta, .. } => {
            let st = device.wifi_status().await.unwrap_or(Value::Null);
            let current_ssid = st
                .get("ssid")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned);
            if let Some(ref s) = current_ssid {
                meta.lock().unwrap().record_saved_ssid(s);
            }
            let saved = meta.lock().unwrap().saved_ssids.clone();
            let creds: Vec<Value> = saved
                .into_iter()
                .map(|ssid| {
                    let connected = current_ssid.as_deref() == Some(ssid.as_str());
                    json!({"ssid": ssid, "connected": connected})
                })
                .collect();
            Ok(Value::Array(creds))
        }
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(Value::Array(Vec::new())),
    }
}

async fn wifi_forget(active: &ActiveDevice, ssid: &str) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            let was_open = device.state().await?.wifi_open;
            if was_open {
                let res = device.delete_wifi_credential(ssid).await;
                if res.is_ok() {
                    if let Ok(creds) = device.list_wifi_credentials().await {
                        sync_ble_wifi_creds_kv(device, &creds).await;
                    }
                }
                return Ok(res.and_then(to_value)?);
            }
            if device
                .record_status()
                .await
                .map(|r| r.is_recording)
                .unwrap_or(false)
            {
                return Err(BridgeError::from(
                    "正在录音中，无法开启 Wi-Fi 删除网络凭据".to_string(),
                ));
            }
            device.open_wifi().await?;
            let _ = device.wait_for_ap_ready(Duration::from_secs(5)).await;
            let res = device.delete_wifi_credential(ssid).await;
            if res.is_ok() {
                if let Ok(creds) = device.list_wifi_credentials().await {
                    sync_ble_wifi_creds_kv(device, &creds).await;
                }
            }
            close_wifi_quietly(device).await;
            Ok(res.and_then(to_value)?)
        }
        ActiveDevice::DyjV1 { device, meta, .. } => {
            let res = device.wifi_forget(Some(ssid)).await?;
            meta.lock().unwrap().remove_saved_ssid(ssid);
            Ok(res)
        }
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"removed": 0})),
    }
}

async fn sync_start(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => Ok(device.start_sync().await.and_then(to_value)?),
        ActiveDevice::DyjV1 { device, .. } => Ok(device.upload_start(None).await?),
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"queued": 0})),
    }
}

async fn sync_status(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => Ok(device.sync_status().await.and_then(to_value)?),
        ActiveDevice::DyjV1 { device, .. } => Ok(device.upload_status().await?),
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"uploading": false})),
    }
}

async fn upload_set_url(active: &ActiveDevice, url: &str) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            Ok(device.set_wifi_upload_url(url).await.and_then(to_value)?)
        }
        ActiveDevice::DyjV1 { device, .. } => {
            let url_owned = url.to_string();
            let (v, _) = dyj_call_with_reconnect(device, move |d| {
                let u = url_owned.clone();
                async move { d.upload_config_set(Some(&u), None).await }
            })
            .await
            .map_err(|(e, _)| BridgeError::from(e))?;
            Ok(v)
        }
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"url": url})),
    }
}

async fn ap_start(
    active: &ActiveDevice,
    ssid: Option<&str>,
    password: Option<&str>,
) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            // Card V2 v0.3.x nRF 固件未实现 AP_START/AP_STOP 透传，热点由 WIFI_OPEN 自动拉起。
            device.open_wifi().await?;
            let ready = tokio::time::timeout(
                Duration::from_secs(12),
                device.wait_for_ap_ready(Duration::from_secs(12)),
            )
            .await
            .map(|r| r.is_ok())
            .unwrap_or(false);
            Ok(json!({
                "active": true,
                "ready": ready,
                "ssid": reai_card_sdk::AP_DEFAULT_SSID,
                "password": "",
                "ip": reai_card_sdk::AP_DEFAULT_IP,
                "port": reai_card_sdk::AP_DEFAULT_PORT,
            }))
        }
        ActiveDevice::DyjV1 { device, .. } => Ok(device.ap_start(ssid, password, true).await?),
        ActiveDevice::BoardV21 { .. } => {
            Err(BridgeError::from("语音 AI 键盘不支持热点模式".to_string()))
        }
        ActiveDevice::CardV2DfuRecovery { .. } => Err(BridgeError::from(
            "录音卡处于恢复模式，请先完成固件升级".to_string(),
        )),
        ActiveDevice::External { kind: DeviceKind::RecpointNote, device, .. } => Ok(device.request_hotspot().await?),
        ActiveDevice::External { kind, .. } => Err(BridgeError::from(format!(
            "{} 不支持热点模式",
            kind.display_model()
        ))),
    }
}

async fn ap_stop(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => {
            device.close_wifi().await?;
            Ok(json!({"active": false}))
        }
        ActiveDevice::DyjV1 { device, .. } => Ok(device.ap_stop().await?),
        ActiveDevice::BoardV21 { .. }
        | ActiveDevice::External { .. }
        | ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"active": false})),
    }
}

pub(crate) fn normalize_ap_file_entry(
    entry: &reai_card_sdk::AccessPointFileEntry,
    index: usize,
) -> Value {
    json!({
        "index": index,
        "name": entry.name,
        "size": entry.size,
        "is_dir": 0,
        "start_at": entry.start_at,
        "synced": entry.synced,
        "session": entry.session,
        "seq": entry.seq,
        "recordingName": entry.recording_name(),
    })
}

async fn ap_list_files(host: &str, port: u16, page_size: u32) -> Result<Value, BridgeError> {
    let client = reai_card_sdk::AccessPointClient::new(host, port)?;
    let mut items = Vec::new();
    let mut page = 1_u32;
    let mut idx = 0_usize;
    loop {
        let resp = client.list_files(page, page_size).await?;
        for entry in &resp.files {
            items.push(normalize_ap_file_entry(entry, idx));
            idx += 1;
        }
        if page >= resp.total_pages || resp.files.is_empty() || page >= 200 {
            break;
        }
        page += 1;
    }
    Ok(Value::Array(items))
}

async fn ap_download_verified(
    host: &str,
    port: u16,
    name: &str,
    dir: &str,
    expected_size: Option<u64>,
    delete_after_verify: bool,
    out: Option<Emitter>,
) -> Result<Value, BridgeError> {
    use tokio::io::AsyncWriteExt as _;

    let clean_name = clean_download_filename(name)?;
    let client = reai_card_sdk::AccessPointClient::new(host, port)?;
    let dir_path = Path::new(dir);
    tokio::fs::create_dir_all(dir_path)
        .await
        .map_err(|e| BridgeError::from(format!("创建 AP 下载目录失败: {e}")))?;

    let part_path = dir_path.join(format!("{clean_name}.part"));
    let _ = tokio::fs::remove_file(&part_path).await;

    let file = tokio::fs::File::create(&part_path)
        .await
        .map_err(|e| BridgeError::from(format!("创建 AP 临时文件失败: {e}")))?;
    let progress_label = clean_name.clone();
    let mut writer = ProgressTrackingWriter::new(file, move |written| {
        if let Some(emitter) = out {
            emitter.progress(json!({
                "stage": "download",
                "name": progress_label,
                "bytesWritten": written,
            }));
        }
    });

    let dl = match client.download_file_to(name, &mut writer).await {
        Ok(res) => res,
        Err(e) => {
            drop(writer);
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(BridgeError::from(e));
        }
    };
    if let Err(e) = writer.flush().await {
        drop(writer);
        let _ = tokio::fs::remove_file(&part_path).await;
        return Err(BridgeError::from(format!("刷新 AP 临时文件失败: {e}")));
    }
    drop(writer);

    let actual_len = tokio::fs::metadata(&part_path)
        .await
        .map(|m| m.len())
        .unwrap_or(0);
    if actual_len == 0 || dl.bytes_written == 0 || actual_len != dl.bytes_written {
        let _ = tokio::fs::remove_file(&part_path).await;
        return Err(BridgeError::from(format!(
            "AP 下载字节异常: reported={}, disk={actual_len}",
            dl.bytes_written
        )));
    }
    if let Some(exp) = expected_size.filter(|&s| s > 0) {
        if actual_len != exp {
            let _ = tokio::fs::remove_file(&part_path).await;
            return Err(BridgeError::from(format!(
                "AP 下载长度不匹配: expected={exp}, actual={actual_len}"
            )));
        }
    }

    let suggested = dl.suggested_name.as_deref().unwrap_or("");
    let resolved = resolve_card_v2_taken_file_naming(Some(&clean_name), suggested, "")?;
    let final_path = dir_path.join(&resolved.final_file_name);
    if let Err(e) = tokio::fs::rename(&part_path, &final_path).await {
        let _ = tokio::fs::remove_file(&part_path).await;
        return Err(BridgeError::from(format!("重命名 AP 下载文件失败: {e}")));
    }

    let seg = if !suggested.is_empty() {
        reai_card_sdk::RecordingSegmentName::parse(suggested)
    } else {
        None
    };
    let stamp = seg.as_ref().map(|s| s.stamp).filter(|s| {
        s.synced && (1_577_836_800..=4_102_444_800).contains(&s.timestamp)
    });

    let deleted_remote = if delete_after_verify {
        client.delete_file(name).await.is_ok()
    } else {
        false
    };

    Ok(json!({
        "path": final_path.to_string_lossy(),
        "bytesWritten": actual_len,
        "originalName": resolved.original_name,
        "startAt": stamp.map(|s| s.timestamp),
        "timeSynced": stamp.map(|s| s.synced),
        "session": seg.as_ref().and_then(|s| s.session.clone()),
        "seq": seg.as_ref().and_then(|s| s.seq),
        "deletedRemote": deleted_remote,
    }))
}

async fn time_sync(active: &ActiveDevice) -> Result<Value, BridgeError> {
    match active {
        ActiveDevice::CardV2 { device, .. } => Ok(device.sync_time_now().await.and_then(to_value)?),
        ActiveDevice::DyjV1 { device, meta, .. } => {
            let now_ms = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_millis() as i64)
                .unwrap_or(0);
            let (v, _) = dyj_call_with_reconnect(device, move |d| async move {
                d.device_time(Some(now_ms)).await
            })
            .await
            .map_err(|(e, retry_meta)| {
                let empty_ver = retry_meta.lock().unwrap().fw_version.is_empty();
                let use_meta = if empty_ver {
                    meta.as_ref()
                } else {
                    retry_meta.as_ref()
                };
                map_dyj_sdk_command_error(e, "device.time", use_meta)
            })?;
            Ok(v)
        }
        ActiveDevice::BoardV21 { .. } => Ok(json!({"synced": true, "hostClock": true})),
        ActiveDevice::CardV2DfuRecovery { .. } => Ok(json!({"synced": false})),
        ActiveDevice::External { device, .. } => Ok(device.sync_time().await?),
    }
}

// ── 固件 OTA（CardV2 双芯 DFU + 点一机 V1 single_ota）────────────

fn format_version_from_code(code: u64) -> String {
    if code == 0 {
        return String::new();
    }
    if code >= 100 {
        format!("{}.{}.{}", code / 10_000, (code % 10_000) / 100, code % 100)
    } else {
        format!("0.0.{code}")
    }
}

fn parse_dyj_ota_info_response(chk: &Value) -> Value {
    let need_update = chk
        .get("need_update")
        .or_else(|| chk.get("needUpdate"))
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let current = chk.get("current").unwrap_or(&Value::Null);
    let current_code = current
        .get("version_code")
        .or_else(|| current.get("versionCode"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let remote = chk.get("remote").unwrap_or(&Value::Null);
    let remote_code = remote
        .get("versionCode")
        .or_else(|| remote.get("version_code"))
        .and_then(Value::as_u64)
        .unwrap_or(0);
    let remote_ver_raw = remote
        .get("versionName")
        .or_else(|| remote.get("version"))
        .or_else(|| remote.get("version_name"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_owned);
    let version = remote_ver_raw.unwrap_or_else(|| format_version_from_code(remote_code));
    let url = remote
        .get("url")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    json!({
        "version": version,
        "versionCode": remote_code,
        "url": url,
        "needUpdate": need_update,
        "currentVersionCode": current_code,
    })
}

async fn dyj_v1_ota_check_primary(device: &DyjV1Session) -> Result<Value, BridgeError> {
    let primary = legacy_upgrade::default_target_ota_info_url();
    let config = device.ota_config_get().await?;
    if config.get("url").and_then(Value::as_str) != Some(primary) {
        // 仅调整升级地址，保持录音接收地址独立。
        let updated = device.ota_config_set(primary).await?;
        if updated.get("url").and_then(Value::as_str) != Some(primary) {
            return Err(BridgeError::from("设备未确认主站升级地址，请重试".to_string()));
        }
    }
    let parsed = parse_dyj_ota_info_response(&device.ota_check().await?);
    if legacy_upgrade::parse_target_ota_spec(&parsed).is_none() {
        return Err(BridgeError::from("设备返回的主站固件清单无效，请重新检查更新".to_string()));
    }
    Ok(parsed)
}

async fn ota_info(payload: &Value) -> Result<Value, BridgeError> {
    let mod_str = payload.get("mod").and_then(Value::as_str);
    match active_device().await {
        Ok(ActiveDevice::DyjV1 { device, .. }) => {
            if mod_str == Some("wifi") {
                return Ok(json!({
                    "version": "",
                    "versionCode": 0,
                    "url": "",
                    "needUpdate": false,
                }));
            }
            let wifi_st = device.wifi_status().await.unwrap_or(Value::Null);
            if !is_dyj_wifi_connected(&wifi_st) {
                return Err(BridgeError::from(
                    "点一机检查固件更新需要先连接 Wi-Fi 网络".to_string(),
                ));
            }
            return dyj_v1_ota_check_primary(&device).await;
        }
        Ok(dev @ (ActiveDevice::BoardV21 { .. } | ActiveDevice::External { .. })) => {
            let kind = dev.kind().display_model();
            return Err(BridgeError {
                message: format!("unsupported: {kind} 不支持从本 App 检查或推送固件升级（otaMode=none，请使用官方客户端）"),
                detail: Some(json!({
                    "code": "unsupported",
                    "unsupported": true,
                    "command": "ota.info",
                })),
            });
        }
        _ => {}
    }

    let module = match mod_str {
        Some("wifi") => OtaModule::Wifi,
        _ => OtaModule::Main,
    };
    let info = OtaInfo::latest(module).await?;
    Ok(to_value(info)?)
}

async fn enter_dfu_mode_tolerating_reboot(device: &CardV2Device) -> Result<(), CardSdkError> {
    match tokio::time::timeout(Duration::from_secs(6), device.enter_dfu_mode()).await {
        Ok(Ok(_)) => Ok(()),
        Ok(Err(CardSdkError::Disconnected)) | Ok(Err(CardSdkError::Timeout { .. })) | Err(_) => {
            Ok(())
        }
        Ok(Err(err)) => Err(err),
    }
}

async fn ota_main(_payload: Value, out: Emitter) -> Result<(), BridgeError> {
    let current_active = match active_device().await {
        Ok(a) => Some(a),
        Err(_) => state().device.lock().await.clone(),
    };
    if let Some(ActiveDevice::DyjV1 { device, name, .. }) = current_active {
        return ota_main_dyj_v1(device, name, out).await;
    }
    if matches!(
        current_active,
        Some(ActiveDevice::BoardV21 { .. } | ActiveDevice::External { .. })
    ) {
        out.fail("当前连接设备不支持双芯 DFU 固件升级");
        return Ok(());
    }

    out.progress(json!({"stage": "checking", "percent": 0, "text": "正在检查主控固件版本…"}));
    let info = match OtaInfo::latest(OtaModule::Main).await {
        Ok(info) => info,
        Err(error) => {
            out.fail(error);
            return Ok(());
        }
    };

    // 正常连接时以实时版本为准。DFU 恢复模式无法读取 BASE_INFO，继续使用主站最新包。
    if let Some(ActiveDevice::CardV2 { device, .. }) = &current_active {
        let installed = device.device_info().await?.version_code;
        if !info.is_newer_than(installed) {
            out.ok(json!({"module": "main", "upToDate": true, "versionCode": installed}));
            return Ok(());
        }
    }

    out.progress(json!({"stage": "downloading", "percent": 2, "text": "正在下载主控固件…", "version": info.version}));
    let bytes = match info.download().await {
        Ok(bytes) => bytes,
        Err(error) => {
            out.fail(error);
            return Ok(());
        }
    };
    let package = match DfuPackage::from_zip_bytes(&bytes) {
        Ok(package) => package,
        Err(error) => {
            out.fail(error);
            return Ok(());
        }
    };

    if let Some(pump) = state().event_pump.lock().await.take() {
        pump.abort();
    }
    let stop = state().realtime_stop.lock().expect("realtime lock").take();
    if let Some(stop) = stop {
        let _ = stop.send(());
    }
    state().last_device_id.lock().expect("device id lock").take();
    let active = state().device.lock().await.take();

    let adapter = match scan_adapter().await {
        Ok(adapter) => adapter,
        Err(error) => {
            out.fail(error.message);
            return Ok(());
        }
    };

    let dfu_budget = match active {
        Some(ActiveDevice::CardV2 { device, .. }) => {
            out.progress(json!({"stage": "dfu", "percent": 5, "text": "设备重启进 bootloader…"}));
            let enter_res = enter_dfu_mode_tolerating_reboot(&device).await;
            let _ = tokio::time::timeout(Duration::from_secs(3), device.disconnect()).await;
            if let Err(error) = enter_res {
                out.fail(error);
                return Ok(());
            }
            Duration::from_secs(20)
        }
        Some(ActiveDevice::CardV2DfuRecovery { .. }) => {
            out.progress(json!({"stage": "dfu", "percent": 5, "text": "正在连接恢复模式 Bootloader…"}));
            Duration::from_secs(12)
        }
        None => {
            let dfu_nearby =
                matches!(card_v2_ble::scan_dfu_peripheral(&adapter, Duration::from_secs(3)).await, Ok(Some(_)));
            if dfu_nearby {
                out.progress(json!({"stage": "dfu", "percent": 5, "text": "发现 Bootloader，正在续传主控固件…"}));
                Duration::from_secs(12)
            } else {
                let saved_target = state()
                    .last_card_v2_target
                    .lock()
                    .expect("card v2 target lock")
                    .clone();
                let Some((tid, tname)) = saved_target else {
                    out.fail("当前未连接录音卡，也未检测到 DFU_DYJ 恢复设备");
                    return Ok(());
                };
                out.progress(json!({"stage": "dfu", "percent": 4, "text": "正在重连录音卡进入升级模式…"}));
                match card_v2_ble::connect_card_v2_on_adapter(
                    &adapter,
                    &tid,
                    Some(&tname),
                    Some(&state().connecting_peripheral),
                )
                .await
                {
                    Ok(CardV2ConnectOutcome::Connected { device, .. }) => {
                        out.progress(json!({"stage": "dfu", "percent": 5, "text": "设备重启进 bootloader…"}));
                        let enter_res = enter_dfu_mode_tolerating_reboot(&device).await;
                        let _ = tokio::time::timeout(Duration::from_secs(3), device.disconnect()).await;
                        if let Err(error) = enter_res {
                            out.fail(error);
                            return Ok(());
                        }
                        Duration::from_secs(20)
                    }
                    Ok(CardV2ConnectOutcome::DfuRecovery { .. }) => {
                        out.progress(json!({"stage": "dfu", "percent": 5, "text": "正在连接恢复模式 Bootloader…"}));
                        Duration::from_secs(12)
                    }
                    Err(error) => {
                        out.fail(error.message);
                        return Ok(());
                    }
                }
            }
        }
        Some(_) => {
            out.fail("当前连接设备不支持双芯 DFU 固件升级");
            return Ok(());
        }
    };

    let ota_out = out;
    let options = reai_card_sdk::DfuOptions::default();
    let report = card_v2_ble::run_dfu_upload_with_resume(
        &package,
        &options,
        move |_attempt| {
            let adapter = adapter.clone();
            async move { card_v2_ble::connect_dfu_target_on_adapter(&adapter, dfu_budget).await }
        },
        move |percent, text, sent, total| {
            ota_out.progress(json!({
                "stage": "dfu",
                "percent": percent,
                "text": text,
                "sent": sent,
                "total": total,
            }));
        },
    )
    .await;

    match report {
        Ok(report) => out.ok(json!({
            "module": "main",
            "version": info.version,
            "firmwareBytes": report.firmware_bytes,
            "objects": report.objects,
            "seconds": report.elapsed.as_secs_f64(),
        })),
        Err(error) => out.fail(error),
    }
    Ok(())
}

enum RecoveredDyjOta {
    Resume(Arc<DyjV1Session>),
    Installing,
    Failed(String),
    TimedOut,
}

async fn recover_dyj_ota_after_disconnect(
    dev_name: &str,
    target_ver: &str,
    target_code: u64,
    deadline: tokio::time::Instant,
    out: Emitter,
) -> RecoveredDyjOta {
    let mut idle_misses = 0u32;
    while tokio::time::Instant::now() < deadline {
        tokio::time::sleep(Duration::from_secs(4)).await;
        let Ok(adapter) = scan_adapter().await else {
            continue;
        };
        let Ok((re_dev, hello)) = DyjV1Session::connect(
            &adapter,
            "",
            dev_name,
            None,
            Some(&state().connecting_peripheral),
        )
        .await
        else {
            continue;
        };
        let hello_ver = hello
            .get("app_version")
            .or_else(|| hello.get("fw_version"))
            .and_then(Value::as_str)
            .unwrap_or("");
        if target_code > 0 && version_code_from_semver(hello_ver) >= target_code {
            let _ = tokio::time::timeout(Duration::from_secs(2), re_dev.disconnect()).await;
            return RecoveredDyjOta::Installing;
        }
        let Ok(st) = re_dev.ota_status().await else {
            let _ = tokio::time::timeout(Duration::from_secs(2), re_dev.disconnect()).await;
            continue;
        };
        match st.get("state").and_then(Value::as_str).unwrap_or("") {
            "downloading" => {
                let raw_pct = st.get("progress").and_then(Value::as_u64).unwrap_or(0);
                let pct = 5 + ((raw_pct.min(100) * 65) / 100) as u8;
                out.progress(json!({
                    "stage": "downloading",
                    "percent": pct,
                    "text": "正在下载系统固件…",
                    "version": target_ver,
                }));
                return RecoveredDyjOta::Resume(re_dev);
            }
            "verifying" | "installing" => {
                out.progress(json!({
                    "stage": "installing",
                    "percent": 90,
                    "text": "正在安装系统固件并重启设备…",
                    "version": target_ver,
                }));
                let _ = tokio::time::timeout(Duration::from_secs(2), re_dev.disconnect()).await;
                return RecoveredDyjOta::Installing;
            }
            "failed" => {
                let err_msg = st
                    .get("error")
                    .and_then(Value::as_str)
                    .filter(|s| !s.trim().is_empty())
                    .unwrap_or("固件下载或校验失败")
                    .to_string();
                let _ = tokio::time::timeout(Duration::from_secs(2), re_dev.disconnect()).await;
                return RecoveredDyjOta::Failed(err_msg);
            }
            _ => {
                if let Ok(info) = re_dev.device_info(false).await {
                    let info_code = info
                        .get("version_code")
                        .or_else(|| info.get("versionCode"))
                        .and_then(Value::as_u64)
                        .unwrap_or(0);
                    let info_ver = info.get("version").and_then(Value::as_str).unwrap_or("");
                    if target_code > 0
                        && (info_code >= target_code
                            || version_code_from_semver(info_ver) >= target_code)
                    {
                        let _ =
                            tokio::time::timeout(Duration::from_secs(2), re_dev.disconnect()).await;
                        return RecoveredDyjOta::Installing;
                    }
                }
                let _ = tokio::time::timeout(Duration::from_secs(2), re_dev.disconnect()).await;
                idle_misses += 1;
                if idle_misses >= 3 {
                    return RecoveredDyjOta::Failed(
                        "升级过程中蓝牙断开且固件任务未在运行，请重试".to_string(),
                    );
                }
            }
        }
    }
    RecoveredDyjOta::TimedOut
}

async fn ota_main_dyj_v1(
    mut device: Arc<DyjV1Session>,
    dev_name: String,
    out: Emitter,
) -> Result<(), BridgeError> {
    out.progress(json!({
        "stage": "checking",
        "percent": 2,
        "text": "正在检查点一机系统固件版本…",
    }));
    let wifi_st = device.wifi_status().await.unwrap_or(Value::Null);
    if !is_dyj_wifi_connected(&wifi_st) {
        out.fail("点一机升级固件需要先连接 Wi-Fi 网络");
        return Ok(());
    }
    let parsed = match dyj_v1_ota_check_primary(&device).await {
        Ok(p) => p,
        Err(e) => {
            out.fail(e.message);
            return Ok(());
        }
    };
    let target_ver = parsed
        .get("version")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let target_code = parsed
        .get("versionCode")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    if parsed.get("needUpdate").and_then(Value::as_bool) != Some(true) {
        out.progress(json!({
            "stage": "done",
            "percent": 100,
            "text": "点一机系统固件已是最新版本",
        }));
        out.ok(json!({
            "module": "main",
            "upToDate": true,
            "version": target_ver,
        }));
        return Ok(());
    }

    if let Some(pump) = state().event_pump.lock().await.take() {
        pump.abort();
    }
    if let Some(stop) = state().realtime_stop.lock().expect("realtime lock").take() {
        let _ = stop.send(());
    }
    let mut events = device.subscribe_events();
    out.progress(json!({
        "stage": "downloading",
        "percent": 5,
        "text": "正在下载系统固件…",
        "version": target_ver,
    }));
    if let Err(e) = device.ota_install(true).await {
        out.fail(BridgeError::from(e).message);
        return Ok(());
    }

    let deadline = tokio::time::Instant::now() + Duration::from_secs(300);
    let mut last_state = String::from("downloading");
    let mut seen_installing = false;
    let mut install_deadline: Option<tokio::time::Instant> = None;

    loop {
        let now = tokio::time::Instant::now();
        let target_deadline = match install_deadline {
            Some(id) if id < deadline => id,
            _ => deadline,
        };
        let remaining = target_deadline.saturating_duration_since(now);
        if remaining.is_zero() {
            if seen_installing {
                break;
            }
            out.fail("点一机系统固件升级超时，请重连设备确认版本后重试");
            return Ok(());
        }
        match tokio::time::timeout(remaining, events.recv()).await {
            Ok(Ok(DyjV1Event::Event { evt, data, .. })) if evt == "ota.progress" => {
                let state_str = data.get("state").and_then(Value::as_str).unwrap_or("");
                if !state_str.is_empty() {
                    last_state = state_str.to_string();
                }
                match state_str {
                    "downloading" => {
                        let raw_pct = data.get("progress").and_then(Value::as_u64).unwrap_or(0);
                        let pct = 5 + ((raw_pct.min(100) * 65) / 100) as u8;
                        out.progress(json!({
                            "stage": "downloading",
                            "percent": pct,
                            "text": "正在下载系统固件…",
                            "version": target_ver,
                        }));
                    }
                    "verifying" => {
                        out.progress(json!({
                            "stage": "verifying",
                            "percent": 75,
                            "text": "正在校验系统固件完整性…",
                            "version": target_ver,
                        }));
                    }
                    "installing" => {
                        seen_installing = true;
                        install_deadline.get_or_insert_with(|| {
                            tokio::time::Instant::now() + Duration::from_secs(4)
                        });
                        out.progress(json!({
                            "stage": "installing",
                            "percent": 90,
                            "text": "正在安装系统固件并重启设备…",
                            "version": target_ver,
                        }));
                    }
                    "failed" => {
                        let err_msg = data
                            .get("error")
                            .and_then(Value::as_str)
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or("固件下载或校验失败");
                        out.fail(format!("点一机系统固件升级失败：{err_msg}"));
                        return Ok(());
                    }
                    _ => {}
                }
            }
            Ok(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => continue,
            Ok(Ok(DyjV1Event::Disconnected)) | Ok(Err(_))
                if !matches!(last_state.as_str(), "verifying" | "installing") && !seen_installing =>
            {
                match recover_dyj_ota_after_disconnect(
                    &dev_name,
                    &target_ver,
                    target_code,
                    deadline,
                    out,
                )
                .await
                {
                    RecoveredDyjOta::Resume(new_dev) => {
                        device = new_dev;
                        events = device.subscribe_events();
                        continue;
                    }
                    RecoveredDyjOta::Installing => break,
                    RecoveredDyjOta::Failed(msg) => {
                        out.fail(format!("点一机系统固件升级失败：{msg}"));
                        return Ok(());
                    }
                    RecoveredDyjOta::TimedOut => {
                        out.fail("升级过程中与点一机连接意外断开且恢复超时，请重连查看版本");
                        return Ok(());
                    }
                }
            }
            Ok(Ok(DyjV1Event::Disconnected)) => {
                if seen_installing || matches!(last_state.as_str(), "verifying" | "installing") {
                    break;
                }
                out.fail("升级过程中与点一机连接意外断开，请重新连接后查看当前固件版本");
                return Ok(());
            }
            Ok(Ok(_)) => continue,
            Ok(Err(_)) => {
                if seen_installing {
                    break;
                }
                out.fail("升级监听通道意外中断，请重新连接设备查看版本");
                return Ok(());
            }
            Err(_) => {
                if seen_installing {
                    break;
                }
                out.fail("点一机系统固件升级超时，请重连设备确认版本后重试");
                return Ok(());
            }
        }
    }

    // 覆盖安装杀进程重启：显式清理本地会话，交由上层重连读取新版本
    release_device().await;
    out.ok(json!({
        "module": "main",
        "upToDate": false,
        "version": target_ver,
    }));
    Ok(())
}

async fn close_wifi_quietly(device: &CardV2Device) {
    let _ = tokio::time::timeout(Duration::from_secs(6), device.close_wifi()).await;
}

fn should_restore_wifi_open(payload: &Value, was_open_now: bool) -> bool {
    payload
        .get("restoreWifiOpen")
        .and_then(Value::as_bool)
        .unwrap_or(was_open_now)
}

fn parse_fallback_wifi_from_payload(payload: &Value) -> Option<(String, String)> {
    let obj = payload.get("fallbackWifi")?.as_object()?;
    let ssid = obj
        .get("ssid")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_owned();
    let password = obj
        .get("password")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())?
        .to_owned();
    Some((ssid, password))
}

async fn ota_wifi(payload: Value, out: Emitter) -> Result<(), BridgeError> {
    let wait = Duration::from_secs(
        payload
            .get("waitSecs")
            .and_then(Value::as_u64)
            .unwrap_or(600),
    );
    let fallback_wifi = parse_fallback_wifi_from_payload(&payload);
    out.progress(json!({"stage": "checking", "percent": 0, "text": "正在检查 Wi-Fi 模块固件…"}));

    let guard = state().device.lock().await;
    let Some(ActiveDevice::CardV2 { device, .. }) = guard.as_ref() else {
        out.fail("当前连接设备不支持 Wi-Fi 模组固件升级");
        return Ok(());
    };
    let device = device.clone();
    drop(guard);

    let was_open_now = device.wifi_module_open().await.unwrap_or(false);
    let prev_status = if was_open_now {
        device.wifi_status().await.ok()
    } else {
        None
    };
    let prev_connected_ssid = prev_status
        .as_ref()
        .filter(|s| s.connected)
        .and_then(|s| s.ssid.clone())
        .filter(|s| !s.trim().is_empty());
    let restore_wifi_open = should_restore_wifi_open(&payload, was_open_now);

    let outcome = ota_wifi_with_device(
        &device,
        wait,
        was_open_now,
        prev_status,
        fallback_wifi,
        out,
    )
    .await;
    let esp32_rebooted = outcome.as_ref().map(|(_, rebooted)| *rebooted).unwrap_or(false);

    // 务必在 emit 终态（final: true）之前把硬件 Wi-Fi 开关改回升级前模式：
    // 否则上层 Dart 收到 final: true 后立刻 refreshFromDevice() 会与关 Wi-Fi 竞态，
    // 且可能导致 SD 总线仍归 ESP32 占用。
    if !restore_wifi_open {
        if outcome.is_ok() {
            out.progress(json!({
                "stage": "wifi",
                "percent": 99,
                "text": "正在恢复 Wi-Fi 开关至升级前状态…",
            }));
        }
        close_wifi_quietly(&device).await;
    } else {
        if !device.wifi_module_open().await.unwrap_or(false) {
            let _ = device.open_wifi().await;
            let _ = device.wait_for_ap_ready(Duration::from_secs(6)).await;
        }
        if esp32_rebooted && prev_connected_ssid.is_some() {
            let _ = autoconnect_card_v2_wifi(&device, None).await;
        }
    }

    match outcome {
        Ok((data, _)) => out.ok(data),
        Err(error) => out.fail(error),
    }
    Ok(())
}

async fn ota_wifi_with_device(
    device: &CardV2Device,
    wait: Duration,
    was_open_now: bool,
    prev_status: Option<reai_card_sdk::WifiStatus>,
    fallback_wifi: Option<(String, String)>,
    out: Emitter,
) -> Result<(Value, bool), String> {
    let server_info = OtaInfo::latest(OtaModule::Wifi)
        .await
        .map_err(|error| format!("无法核对主站 Wi-Fi 正式版本，请检查手机网络后重试。{error}"))?;

    let mut status = match prev_status {
        Some(s) => Some(s),
        None if was_open_now => device.wifi_status().await.ok(),
        None => None,
    };
    if !was_open_now || status.as_ref().is_some_and(|s| s.status == "off" || !s.enabled) {
        out.progress(json!({"stage": "wifi", "percent": 3, "text": "正在自动开启录音卡 Wi-Fi 模块…"}));
        device
            .open_wifi()
            .await
            .map_err(|error| format!("自动开启 Wi-Fi 模块失败：{error}"))?;
        let _ = device.wait_for_ap_ready(Duration::from_secs(6)).await;
        // 等待 ESP32 完成 WIFI_SYNC，把最新 wifiVersion 同步给主控 BASE_INFO。
        tokio::time::sleep(Duration::from_millis(300)).await;
        status = device.wifi_status().await.ok();
    }

    let live_code = match status.as_ref().and_then(|s| s.version_code) {
        Some(code) => Some(code),
        None => device
            .device_info()
            .await
            .ok()
            .and_then(|info| info.wifi_version_code),
    };
    if let Some(code) = live_code {
        if !server_info.is_newer_than(code) {
            out.progress(json!({"stage": "wifi", "percent": 100, "text": "Wi-Fi 模块固件已是最新"}));
            return Ok((
                json!({
                    "module": "wifi",
                    "upToDate": true,
                    "version": status.as_ref().and_then(|s| s.version.clone()),
                    "versionCode": code,
                }),
                false,
            ));
        }
    }

    let mut connected = status.as_ref().is_some_and(|s| s.connected);
    if !connected {
        let creds_res = device.list_wifi_credentials().await;
        let has_saved_creds = match &creds_res {
            Ok(creds) => creds.iter().any(|c| !c.ssid.trim().is_empty()),
            Err(_) => true, // WIFI_CRED_LIST 不受支持或失败时不跳过硬件自动连接
        };
        if has_saved_creds {
            let count_hint = creds_res
                .as_ref()
                .ok()
                .map(|creds| creds.iter().filter(|c| !c.ssid.trim().is_empty()).count())
                .unwrap_or(0);
            let text = if count_hint > 0 {
                format!("正在自动连接已保存网络（共 {count_hint} 个）…")
            } else {
                "正在自动连接已保存的 2.4GHz Wi-Fi…".to_string()
            };
            out.progress(json!({
                "stage": "wifi",
                "percent": 8,
                "text": text,
            }));
            if matches!(autoconnect_card_v2_wifi(device, Some(out)).await, Ok(Some(_))) {
                connected = true;
            }
        }
        if !connected {
            if let Some((ref ssid, ref pwd)) = fallback_wifi {
                out.progress(json!({
                    "stage": "wifi",
                    "percent": 10,
                    "text": format!("正在连接已保存的 2.4GHz Wi-Fi（{ssid}）…"),
                }));
                if device.connect_wifi(ssid, pwd).await.is_ok() {
                    connected = true;
                }
            }
        }
        if !connected {
            let empty_creds = matches!(&creds_res, Ok(creds) if creds.is_empty())
                && fallback_wifi.is_none();
            let msg = if empty_creds {
                "升级 Wi-Fi 芯片需要先连接 2.4GHz Wi-Fi（设备本身没有故障，暂不升级也可正常使用）。请点击「Wi-Fi 设置」连接后再试"
            } else {
                "暂未自动连上已保存的 2.4GHz Wi-Fi（设备本身没有故障，可正常使用）。请点击「Wi-Fi 设置」确认 2.4GHz 网络后再试"
            };
            return Err(CardSdkError::InvalidCommand(msg.to_owned()).to_string());
        }
    }

    out.progress(json!({"stage": "wifi", "percent": 12, "text": "正在向服务器检查 Wi-Fi 固件…"}));
    let check = match device.check_wifi_ota().await {
        Ok(c) => c,
        Err(_) => {
            tokio::time::sleep(Duration::from_millis(1500)).await;
            device.check_wifi_ota().await.map_err(|e| e.to_string())?
        }
    };
    if !check.update_available {
        if live_code.is_some() {
            return Err("录音卡与主站查到的 Wi-Fi 版本不一致，请检查卡端升级地址后重试".to_owned());
        }
        return Ok((
            json!({"module": "wifi", "upToDate": true, "check": check}),
            false,
        ));
    }

    let mut events = device.subscribe_events();
    device.start_wifi_ota().await.map_err(|e| e.to_string())?;

    let deadline = tokio::time::Instant::now() + wait;
    loop {
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            return Err(CardSdkError::Timeout {
                command: "OTA_WIFI".into(),
                seconds: wait.as_secs(),
            }
            .to_string());
        }
        match tokio::time::timeout(remaining, events.recv()).await {
            Ok(Ok(CardV2Event::WifiOtaProgress(progress))) => {
                if progress.status == reai_card_sdk::OtaStatus::Success {
                    out.progress(json!({
                        "stage": "wifi",
                        "percent": 96,
                        "text": "Wi-Fi 固件写入完成，正在重启同步版本…",
                    }));
                    // 等 ESP32 重启并发送 WIFI_AP_START / WIFI_SYNC（最多 10 秒），确保主控更新缓存版本号。
                    let sync_deadline = tokio::time::Instant::now() + Duration::from_secs(10);
                    loop {
                        let rem = sync_deadline.saturating_duration_since(tokio::time::Instant::now());
                        if rem.is_zero() {
                            break;
                        }
                        match tokio::time::timeout(rem, events.recv()).await {
                            Ok(Ok(CardV2Event::AccessPointReady(_))) => break,
                            Ok(Ok(_)) => continue,
                            _ => break,
                        }
                    }
                    tokio::time::sleep(Duration::from_millis(500)).await;
                    let _ = device.wifi_status().await;
                    let _ = device.device_info().await;
                    return Ok((json!({"module": "wifi", "progress": progress}), true));
                }
                if progress.status.is_terminal() {
                    return Err(
                        "本次 Wi-Fi 芯片暂未完成升级（设备没有故障，已保留原版本可正常使用）。请靠近 2.4GHz 路由器后重试"
                            .to_owned(),
                    );
                }
                let percent = (15 + (u16::from(progress.percentage.min(100)) * 80 / 100)) as u8;
                out.progress(json!({
                    "stage": "wifi",
                    "percent": percent,
                    "text": "Wi-Fi 模组写入中，请保持连接…",
                    "detail": progress,
                }));
            }
            Ok(Ok(_)) => continue,
            Ok(Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) => continue,
            Ok(Err(_)) => return Err(CardSdkError::Disconnected.to_string()),
            Err(_) => {
                return Err(CardSdkError::Timeout {
                    command: "OTA_WIFI".into(),
                    seconds: wait.as_secs(),
                }
                .to_string());
            }
        }
    }
}

// ── 小工具 ──────────────────────────────────────────────────

fn to_value<T: serde::Serialize>(value: T) -> Result<Value, CardSdkError> {
    serde_json::to_value(value).map_err(to_sdk)
}

fn to_sdk(error: serde_json::Error) -> CardSdkError {
    CardSdkError::InvalidCommand(format!("serialize: {error}"))
}

fn str_field(payload: &Value, key: &str) -> String {
    payload
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_owned()
}

/// # Safety
/// 指针须为合法 C 字符串。
unsafe fn cstr(ptr: *const c_char) -> String {
    if ptr.is_null() {
        return String::new();
    }
    CStr::from_ptr(ptr).to_string_lossy().into_owned()
}

#[cfg(target_os = "android")]
static ANDROID_VM: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

/// tokio 运行时线程启动钩子：把线程永久附加到 JavaVM。
/// droidplug 从任意线程调 `global_jvm().get_env()`，未附加线程会 `JniCall(ThreadDetached)`
/// （Jelly Star 2026-11-16 实测扫描挂此）。任务可在 worker 间迁移，必须按线程附加。
#[cfg(target_os = "android")]
fn ensure_jvm_thread_attached() {
    use std::sync::atomic::Ordering;
    let raw = ANDROID_VM.load(Ordering::SeqCst) as *mut jni::sys::JavaVM;
    if raw.is_null() {
        return;
    }
    if let Ok(vm) = unsafe { jni::JavaVM::from_raw(raw) } {
        let _ = vm.attach_current_thread_permanently();
    }
}

#[cfg(not(target_os = "android"))]
fn ensure_jvm_thread_attached() {}

#[cfg(target_os = "android")]
#[no_mangle]
pub extern "system" fn JNI_OnLoad(
    vm: *mut jni::sys::JavaVM,
    _reserved: *mut core::ffi::c_void,
) -> jni::sys::jint {
    // Rust log! → logcat（tag "card_bridge"），btleplug/jni 内部错误由此落盘可见。
    // 必须显式 with_max_level，否则默认过滤吞掉 info（2026-11-16 Jelly Star 实测）。
    static LOGGER: std::sync::Once = std::sync::Once::new();
    LOGGER.call_once(|| {
        let _ = android_logger::init_once(
            android_logger::Config::default()
                .with_tag("card_bridge")
                .with_max_level(log::LevelFilter::Info),
        );
        // panic 默认输出到 /dev/null，真机上等于静默死亡——直通 logcat 才能排障。
        let default_hook = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            alog::info(&format!("PANIC: {info}"));
            default_hook(info);
        }));
    });
    let result = std::panic::catch_unwind(|| {
        ANDROID_VM.store(vm as usize, std::sync::atomic::Ordering::SeqCst);
        let vm = unsafe { jni::JavaVM::from_raw(vm)? };
        let env = vm.attach_current_thread()?;
        btleplug::platform::init(&env)?;
        Ok::<(), Box<dyn std::error::Error>>(())
    });
    match result {
        Ok(Ok(())) => log::info!("Android BLE 平台初始化成功"),
        Ok(Err(error)) => log::error!("Android BLE 初始化失败: {error}"),
        Err(_) => log::error!("Android BLE 初始化 panic"),
    }
    jni::sys::JNI_VERSION_1_6
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_server_origin_from_upload_endpoint() {
        assert_eq!(
            extract_origin("https://media.wainao.chat/api/upload"),
            Some("https://media.wainao.chat".to_string())
        );
        assert_eq!(
            extract_origin("http://192.168.43.1:8788/api/files"),
            Some("http://192.168.43.1:8788".to_string())
        );
        assert_eq!(extract_origin("invalid-url"), None);
    }

    #[test]
    fn detects_wifi_encryption_security() {
        assert!(is_wifi_encryption_secured(Some("WPA2")));
        assert!(is_wifi_encryption_secured(Some("WPA/WPA2")));
        assert!(!is_wifi_encryption_secured(Some("OPEN")));
        assert!(!is_wifi_encryption_secured(Some("none")));
        assert!(!is_wifi_encryption_secured(Some("  ")));
        assert!(!is_wifi_encryption_secured(None));
    }

    #[test]
    fn resolves_wifi_restore_mode_from_payload_or_hardware_state() {
        assert!(!should_restore_wifi_open(&json!({}), false));
        assert!(should_restore_wifi_open(&json!({}), true));
        assert!(!should_restore_wifi_open(&json!({"restoreWifiOpen": null}), false));
        assert!(should_restore_wifi_open(&json!({"restoreWifiOpen": null}), true));
        assert!(should_restore_wifi_open(&json!({"restoreWifiOpen": true}), false));
        assert!(!should_restore_wifi_open(&json!({"restoreWifiOpen": false}), true));
    }

    #[test]
    fn encodes_and_decodes_ble_wifi_credential_summary() {
        let empty = encode_ssid_list_kv(&[]);
        assert_eq!(empty, "0|");
        assert!(decode_ssid_list_kv(&empty).is_empty());

        let normal = encode_ssid_list_kv(&["Office-2.4G".into(), "Home".into()]);
        assert_eq!(normal, "2|Office-2.4G\nHome");
        assert_eq!(
            decode_ssid_list_kv(&normal),
            vec!["Office-2.4G".to_string(), "Home".to_string()]
        );

        // UTF-8 multibyte SSIDs truncated within 63-byte nRF KV cap without panicking
        let long = vec![
            "实验室无线路由器一二三四五六七".to_string(),
            "备用路由器甲乙丙丁".to_string(),
            "第三路由器".to_string(),
        ];
        let encoded = encode_ssid_list_kv(&long);
        assert!(encoded.len() <= 63);
        let decoded = decode_ssid_list_kv(&encoded);
        assert_eq!(decoded.len(), 3);
    }

    #[test]
    fn builds_dyj_v1_snapshot_matching_card_snapshot_schema() {
        let meta = DyjV1CachedMeta {
            device_id: Some("C5F96AD5895ADF02".into()),
            fw_version: "0.8.15".into(),
            fw_version_code: 815,
            feature_bits: Some(255),
            model: "DYJ-V1".into(),
            saved_ssids: vec!["CloudOS.com".into()],
            tts_supported: None,
        };
        let batt = json!({"level": 76, "status": "charging", "plugged": "ac"});
        let stor = json!({
            "data_total_bytes": 16u64 * 1024 * 1024 * 1024,
            "data_free_bytes": 12u64 * 1024 * 1024 * 1024,
        });
        let rec = json!({"recording": true, "session": "A1B2C3D4", "files": 3});
        let wifi = json!({"wifi_enabled": true, "state": "completed", "ssid": "CloudOS.com", "ip": "192.168.31.57"});

        let snap = build_dyj_v1_snapshot_json(
            DeviceKind::DyjV1,
            "DYJ_Q2M34R",
            &meta,
            &batt,
            &stor,
            &rec,
            &wifi,
            true,
        );
        assert_eq!(snap["battery"]["level"], 76);
        assert_eq!(snap["battery"]["isCharging"], true);
        assert_eq!(snap["state"]["wifiOpen"], true);
        assert_eq!(snap["state"]["wifiConnected"], true);
        assert_eq!(snap["capabilities"]["hasCameraMedia"], true);
        assert!(is_dyj_wifi_connected(&wifi));
        assert!(is_dyj_battery_charging(&json!({"plugged": "usb"})));
        assert!(!is_dyj_battery_charging(&json!({"plugged": "none", "status": "discharging"})));
        assert_eq!(snap["record"]["isRecording"], true);
        assert_eq!(snap["record"]["realtimeEnabled"], true);
        assert_eq!(snap["record"]["session"], "A1B2C3D4");
        assert_eq!(snap["info"]["version"], "0.8.15");
        assert_eq!(snap["info"]["versionCode"], 815);
        assert_eq!(snap["info"]["deviceName"], "DYJ_Q2M34R");
        assert_eq!(snap["storage"]["total"], 16 * 1024);
        assert_eq!(snap["storage"]["used"], 4 * 1024);

        let meta_087 = DyjV1CachedMeta {
            fw_version: "0.8.7".into(),
            fw_version_code: 807,
            feature_bits: Some(31),
            ..meta
        };
        let snap_087 = build_dyj_v1_snapshot_json(
            DeviceKind::DyjV1,
            "DYJ_YKAUP3",
            &meta_087,
            &batt,
            &stor,
            &rec,
            &wifi,
            false,
        );
        assert_eq!(snap_087["capabilities"]["hasCameraMedia"], false);
    }

    #[test]
    fn builds_dyj_file_entries_and_normalizes_millis_mtime() {
        let e = build_dyj_file_entry(
            "audio_20261026-153000_A1B2C3D4_03.amr",
            48_000,
            1_730_000_000_123,
            None,
            None,
            false,
        );
        assert_eq!(e["name"], "audio_20261026-153000_A1B2C3D4_03.amr");
        assert_eq!(e["size"], 48_000);
        assert_eq!(e["created_at"], 1_730_000_000);
        assert_eq!(e["session"], "A1B2C3D4");
        assert_eq!(e["seq"], 3);
        assert_eq!(e["synced"], false);
    }

    #[test]
    fn maps_dyj_wifi_connect_failures_and_ota_check_schema() {
        assert!(map_dyj_wifi_connect_result("Office", json!({"connected": true, "ip": "1.2.3.4"})).is_ok());
        let auth_err = map_dyj_wifi_connect_result("Office", json!({"connected": false, "phase": "auth"}))
            .err()
            .unwrap();
        assert!(auth_err.message.contains("密码错误"));
        let dhcp_err = map_dyj_wifi_connect_result("Office", json!({"connected": false, "phase": "dhcp"}))
            .err()
            .unwrap();
        assert!(dhcp_err.message.contains("DHCP"));

        let ota = parse_dyj_ota_info_response(&json!({
            "need_update": true,
            "current": {"version_name": "0.8.12", "version_code": 812},
            "remote": {"versionCode": 815, "url": "https://ota.example/app.apk"}
        }));
        assert_eq!(ota["needUpdate"], true);
        assert_eq!(ota["version"], "0.8.15");
        assert_eq!(ota["versionCode"], 815);
        assert_eq!(ota["currentVersionCode"], 812);
        assert_eq!(ota["url"], "https://ota.example/app.apk");
    }

    #[test]
    fn maps_dyj_v1_battery_and_camera_and_record_and_button_events() {
        let batt = map_dyj_v1_event_to_json(
            "battery.changed",
            1000,
            json!({"level": 52, "status": "charging", "plugged": 1}),
            1_700_000_001_000,
        )
        .unwrap();
        assert_eq!(batt["kind"], "power");
        assert_eq!(batt["battery"]["level"], 52);
        assert_eq!(batt["battery"]["isCharging"], true);

        let batt_str = map_dyj_v1_event_to_json(
            "battery.changed",
            1001,
            json!({"level": 60, "status": "discharging", "plugged": "ac"}),
            1_700_000_001_500,
        )
        .unwrap();
        assert_eq!(batt_str["battery"]["isCharging"], true);
        let batt_unplugged = map_dyj_v1_event_to_json(
            "battery.changed",
            1002,
            json!({"level": 60, "status": "discharging", "plugged": "none"}),
            1_700_000_001_600,
        )
        .unwrap();
        assert_eq!(batt_unplugged["battery"]["isCharging"], false);

        let cam = map_dyj_v1_event_to_json(
            "camera.capture",
            2000,
            json!({"name": "img_20261116-200000-001.jpg"}),
            1_700_000_002_000,
        )
        .unwrap();
        assert_eq!(cam["kind"], "camera");

        let sens = map_dyj_v1_event_to_json(
            "sensor.data",
            2100,
            json!({"pressure_hpa": 1013.2}),
            1_700_000_002_100,
        )
        .unwrap();
        assert_eq!(sens["kind"], "sensor");
        assert_eq!(sens["data"]["pressure_hpa"], 1013.2);

        let loc = map_dyj_v1_event_to_json(
            "location.fix",
            2200,
            json!({"has_fix": false}),
            1_700_000_002_200,
        )
        .unwrap();
        assert_eq!(loc["kind"], "location");

        let asr = map_dyj_v1_event_to_json(
            "asr.final",
            2300,
            json!({"seq": 1, "text": "你好世界"}),
            1_700_000_002_300,
        )
        .unwrap();
        assert_eq!(asr["kind"], "asr");
        assert_eq!(asr["evt"], "asr.final");
        assert_eq!(asr["data"]["text"], "你好世界");

        let rec = map_dyj_v1_event_to_json(
            "record.stop",
            3000,
            json!({"session": "DEADBEEF"}),
            1_700_000_003_000,
        )
        .unwrap();
        assert_eq!(rec["kind"], "record");
        assert_eq!(rec["status"]["isRecording"], false);
        assert_eq!(rec["status"]["session"], "DEADBEEF");

        for gesture in [
            "down",
            "up",
            "click",
            "double_click",
            "long_press_start",
            "long_press_end",
        ] {
            let btn = map_dyj_v1_event_to_json(
                "button.event",
                4567,
                json!({"type": gesture, "duration_ms": 1820}),
                1_700_000_004_567,
            )
            .unwrap();
            assert_eq!(btn["kind"], "button");
            assert_eq!(btn["gesture"], gesture);
            assert_eq!(btn["durationMs"], 1820);
            assert_eq!(btn["deviceTs"], 4567);
            assert_eq!(btn["receivedAtMs"], 1_700_000_004_567u64);
        }
        for (evt_name, gesture) in [
            ("button.click", "click"),
            ("button.double_click", "double_click"),
            ("button.long_press", "long_press"),
        ] {
            let btn = map_dyj_v1_event_to_json(evt_name, 5123, json!({}), 1_700_000_005_123).unwrap();
            assert_eq!(btn["kind"], "button");
            assert_eq!(btn["gesture"], gesture);
        }
        assert!(map_dyj_v1_event_to_json(
            "button.event",
            5000,
            json!({"type": "unknown"}),
            1_700_000_005_000,
        )
        .is_none());
    }

    #[test]
    fn card_v2_candidate_matcher_handles_rpa_and_rejects_mismatch() {
        let nus_uuid = uuid::Uuid::parse_str(NUS_SERVICE_UUID).unwrap();
        // 1) RPA 轮换后 ID 变化，但广播名与提示名匹配，命中新外设
        assert_eq!(
            matches_card_v2_candidate(
                "new-rpa-id",
                "old-id",
                Some("DYJV2_T4W25T"),
                Some("DYJV2_T4W25T"),
                &[],
            ),
            Some("DYJV2_T4W25T".to_string())
        );
        // 2) ID 相同但本地名明确指向另一台设备，拒绝误连
        assert_eq!(
            matches_card_v2_candidate(
                "same-id",
                "same-id",
                Some("DYJV2_T4W25T"),
                Some("DYJV2_OTHER"),
                &[nus_uuid],
            ),
            None
        );
        // 3) ID 相同且带有 NUS 服务 UUID（本地名缺失时），允许按 hint 建连
        assert_eq!(
            matches_card_v2_candidate(
                "same-id",
                "same-id",
                Some("DYJV2_T4W25T"),
                None,
                &[nus_uuid],
            ),
            Some("DYJV2_T4W25T".to_string())
        );
        // 4) 不同 ID 且无本地名，即使有 NUS 也不盲连
        assert_eq!(
            matches_card_v2_candidate(
                "other-id",
                "same-id",
                Some("DYJV2_T4W25T"),
                None,
                &[nus_uuid],
            ),
            None
        );
    }

    #[test]
    fn external_candidate_matcher_handles_rpa_for_omi_feishu() {
        let empty_mfd = HashMap::new();
        assert_eq!(
            matches_external_candidate(
                &OmiSdkDriver,
                "new-rpa-omi",
                "old-id",
                Some("Omi-7F20"),
                Some("Omi-7F20"),
                &[],
                &empty_mfd,
            ),
            Some("Omi-7F20".to_string())
        );
        assert_eq!(
            matches_external_candidate(
                &FeishuSdkDriver,
                "new-rpa-feishu",
                "old-id",
                Some("D3200-C3A1"),
                Some("D3200-C3A1"),
                &[],
                &empty_mfd,
            ),
            Some("D3200-C3A1".to_string())
        );
        assert_eq!(
            matches_external_candidate(
                &IflytekSdkDriver,
                "new-rpa-iflytek",
                "old-id",
                Some("讯飞录音笔A1_11E0"),
                Some("讯飞录音笔A1_11E0"),
                &[],
                &empty_mfd,
            ),
            Some("讯飞录音笔A1_11E0".to_string())
        );
        assert!(now_unix_ms() > 0);
    }

    #[test]
    fn known_service_uuids_and_cached_id_matching_cover_all_hardware() {
        let services = known_hardware_service_uuids();
        let nus_uuid = uuid::Uuid::parse_str(NUS_SERVICE_UUID).unwrap();
        let dfu_uuid = uuid::Uuid::parse_str(reai_card_sdk::DFU_SERVICE_UUID).unwrap();
        assert!(services.contains(&nus_uuid));
        assert!(services.contains(&dfu_uuid));
        assert!(services.contains(&reai_board_sdk::kernel::protocol_gatt::SERVICE_UUID));
        assert!(services.contains(&reai_omi_sdk::protocol::SVC_OMI_AUDIO_UUID));
        assert!(services.contains(&reai_omi_sdk::protocol::SVC_FRIEND_PENDANT_UUID));
        assert!(services.contains(&reai_feishu_sdk::SERVICE_UUID));
        assert!(services.contains(&reai_iflytek_sdk::SERVICE_UUID));

        // CoreBluetooth retrievePeripheralsWithIdentifiers 常返回无 local_name 的外设对象，
        // 只要 UUID 命中缓存即应允许按提示名快速直连。
        assert_eq!(
            matches_card_v2_candidate(
                "cached-uuid-1",
                "cached-uuid-1",
                Some("DYJV2_9920"),
                None,
                &[],
            ),
            Some("DYJV2_9920".to_string())
        );
    }

    #[test]
    fn maps_card_v2_button_and_toggle_switch_events() {
        use reai_card_sdk::{ButtonEvent as CardButtonEvent, ToggleSwitchEvent};

        let cases = [
            (ButtonGesture::Single, "click", "single", ControlAction::RecordMark, "record_mark"),
            (ButtonGesture::Double, "double_click", "double", ControlAction::Other("app_sync".into()), "app_sync"),
            (ButtonGesture::LongPress, "long_press", "long_press", ControlAction::Other("agent_voice".into()), "agent_voice"),
            (ButtonGesture::LongRelease, "long_press_end", "long_release", ControlAction::None, "none"),
        ];
        for (gesture, expected_norm, expected_raw, action, expected_act) in cases {
            let mapped = map_card_v2_event_to_json(
                CardV2Event::Button(CardButtonEvent { gesture, action }),
                1_700_000_010_000,
            )
            .expect("mapped button");
            assert_eq!(mapped["kind"], "button");
            assert_eq!(mapped["gesture"], expected_norm);
            assert_eq!(mapped["rawGesture"], expected_raw);
            assert_eq!(mapped["deviceAction"], expected_act);
            assert_eq!(mapped["source"], "card_v2_button");
            assert_eq!(mapped["receivedAtMs"], 1_700_000_010_000u64);
        }

        let sw_on = map_card_v2_event_to_json(
            CardV2Event::ToggleSwitch(ToggleSwitchEvent {
                position: SwitchPosition::On,
                action: ControlAction::RecordStart,
            }),
            1_700_000_020_000,
        )
        .expect("mapped switch on");
        assert_eq!(sw_on["kind"], "toggle_switch");
        assert_eq!(sw_on["position"], "on");
        assert_eq!(sw_on["gesture"], "switch_on");
        assert_eq!(sw_on["deviceAction"], "record_start");
        assert_eq!(sw_on["source"], "card_v2_switch");

        let sw_off = map_card_v2_event_to_json(
            CardV2Event::ToggleSwitch(ToggleSwitchEvent {
                position: SwitchPosition::Off,
                action: ControlAction::RecordStop,
            }),
            1_700_000_030_000,
        )
        .expect("mapped switch off");
        assert_eq!(sw_off["kind"], "toggle_switch");
        assert_eq!(sw_off["position"], "off");
        assert_eq!(sw_off["gesture"], "switch_off");
        assert_eq!(sw_off["deviceAction"], "record_stop");
    }

    #[test]
    fn parses_card_control_input_payload_keys() {
        let updates = parse_card_control_updates(&json!({
            "btnSingle": "record_mark",
            "btnDouble": "app_sync",
            "btn_long_press": "agent_voice",
            "btnLongRelease": "none",
            "switchOn": "record_start",
            "switch_off": "record_stop",
        }));
        assert_eq!(updates.len(), 6);
        assert_eq!(
            updates[0],
            (
                ControlInput::Button(ButtonGesture::Single),
                ControlAction::RecordMark
            )
        );
        assert_eq!(
            updates[1],
            (
                ControlInput::Button(ButtonGesture::Double),
                ControlAction::Other("app_sync".into())
            )
        );
        assert_eq!(
            updates[2],
            (
                ControlInput::Button(ButtonGesture::LongPress),
                ControlAction::Other("agent_voice".into())
            )
        );
        assert_eq!(
            updates[3],
            (
                ControlInput::Button(ButtonGesture::LongRelease),
                ControlAction::None
            )
        );
        assert_eq!(
            updates[4],
            (
                ControlInput::Switch(SwitchPosition::On),
                ControlAction::RecordStart
            )
        );
        assert_eq!(
            updates[5],
            (
                ControlInput::Switch(SwitchPosition::Off),
                ControlAction::RecordStop
            )
        );
    }

    #[test]
    fn decodes_display_show_request_bitmap_and_text() {
        let valid_bytes = vec![0xA5u8; DISPLAY_BITMAP_BYTES];
        let req_bmp = build_card_display_show_request(&json!({
            "bitmapBase64": BASE64.encode(&valid_bytes),
            "persistent": true,
            "timeoutMs": 6500,
        }))
        .expect("bitmap req");
        assert_eq!(req_bmp.bitmap.as_deref(), Some(valid_bytes.as_slice()));
        assert!(req_bmp.persistent);
        assert_eq!(req_bmp.timeout_ms, 6500);

        let bad_len = build_card_display_show_request(&json!({
            "bitmapBase64": BASE64.encode([1u8, 2, 3]),
        }));
        assert!(bad_len.is_err());

        let req_txt = build_card_display_show_request(&json!({
            "lines": ["DYJV2", "T4W25T"],
            "timeoutMs": 0,
        }))
        .expect("text req");
        assert_eq!(req_txt.lines, vec!["DYJV2", "T4W25T"]);
        assert_eq!(req_txt.timeout_ms, 1);
    }

    #[test]
    #[ignore = "requires physical DYJ_* device nearby"]
    fn dyj_v1_live_ble_probe() {
        let rt = &state().runtime;
        rt.block_on(async {
            let find_v1 = |list: &[Value]| {
                list.iter()
                    .find(|d| {
                        d.get("name")
                            .and_then(Value::as_str)
                            .is_some_and(|n| n.starts_with("DYJ_") && !n.starts_with("DYJV2_"))
                    })
                    .cloned()
            };
            let t0 = std::time::Instant::now();
            let mut target = None;
            for attempt in 0..3 {
                let list1 = unified_scan(Duration::from_millis(5000))
                    .await
                    .expect("unified_scan must succeed");
                eprintln!("[probe] scan1[{attempt}] ({:?}): {list1:#?}", t0.elapsed());
                if let Some(found) = find_v1(&list1) {
                    target = Some(found);
                    break;
                }
            }
            let target = target.expect("expected a nearby DYJ_* V1 device in scan1");
            let rssi = target["rssi"].as_i64().unwrap();
            assert!(rssi < 0, "expected real negative RSSI, got {rssi}");

            let id = target["id"].as_str().unwrap().to_string();
            let name = target["name"].as_str().unwrap().to_string();
            let t1 = std::time::Instant::now();
            let conn_res = connect_device(json!({
                "id": id,
                "name": name,
                "deviceKind": "dyj_v1",
            }))
            .await;
            eprintln!("[probe] connect ({:?}): {:?}", t1.elapsed(), conn_res.as_ref().map_err(|e| &e.message));
            if let Err(err) = conn_res {
                assert!(
                    err.message.contains("LEGACY_UPGRADE_REQUIRED")
                        || err.message.contains("v0.7.2")
                        || err.message.contains("v0.8.12")
                        || err.message.contains("固件"),
                    "unexpected connect error: {}",
                    err.message
                );
                assert!(t1.elapsed() < Duration::from_secs(12), "legacy connect took too long: {:?}", t1.elapsed());
            } else {
                let _ = release_device().await;
            }

            tokio::time::sleep(Duration::from_millis(1200)).await;
            let mut found_again = false;
            for attempt in 0..3 {
                let list2 = unified_scan(Duration::from_millis(5000))
                    .await
                    .expect("second unified_scan must succeed");
                eprintln!("[probe] scan2[{attempt}] count={}", list2.len());
                if list2
                    .iter()
                    .any(|d| d.get("name").and_then(Value::as_str) == Some(name.as_str()))
                {
                    found_again = true;
                    break;
                }
            }
            assert!(found_again, "expected {name} to immediately resume advertising after disconnect");
        });
    }

    #[test]
    fn maps_card_v2_button_events_with_normalized_and_raw_fields() {
        use reai_card_sdk::{ButtonEvent, ButtonGesture, ControlAction};

        let single = map_card_v2_button_event_to_json(
            &ButtonEvent {
                gesture: ButtonGesture::Single,
                action: ControlAction::RecordMark,
            },
            1_700_000_010_000,
        );
        assert_eq!(single["kind"], "button");
        assert_eq!(single["gesture"], "click");
        assert_eq!(single["rawGesture"], "single");
        assert_eq!(single["action"], "record_mark");
        assert_eq!(single["button"]["name"], "main");
        assert_eq!(single["button"]["gesture"], "single");
        assert_eq!(single["button"]["action"], "record_mark");
        assert_eq!(single["receivedAtMs"], 1_700_000_010_000u64);

        let double = map_card_v2_button_event_to_json(
            &ButtonEvent {
                gesture: ButtonGesture::Double,
                action: ControlAction::RecordToggle,
            },
            1_700_000_011_000,
        );
        assert_eq!(double["gesture"], "double_click");
        assert_eq!(double["rawGesture"], "double");
        assert_eq!(double["action"], "record_toggle");

        let long_press = map_card_v2_button_event_to_json(
            &ButtonEvent {
                gesture: ButtonGesture::LongPress,
                action: ControlAction::None,
            },
            1_700_000_012_000,
        );
        assert_eq!(long_press["gesture"], "long_press");
        assert_eq!(long_press["rawGesture"], "long_press");
        assert_eq!(long_press["action"], "none");

        let long_release = map_card_v2_button_event_to_json(
            &ButtonEvent {
                gesture: ButtonGesture::LongRelease,
                action: ControlAction::None,
            },
            1_700_000_013_000,
        );
        assert_eq!(long_release["gesture"], "long_press_end");
        assert_eq!(long_release["rawGesture"], "long_release");
        assert_eq!(normalize_button_gesture("long"), "long_press");
        assert_eq!(normalize_button_gesture("single_tap"), "click");
        assert_eq!(normalize_button_gesture("double_tap"), "double_click");

        let ext_click = map_external_button_event_to_json("single_tap", 1_700_000_020_000).unwrap();
        assert_eq!(ext_click["kind"], "button");
        assert_eq!(ext_click["gesture"], "click");
        assert_eq!(ext_click["rawGesture"], "single_tap");
        assert_eq!(ext_click["receivedAtMs"], 1_700_000_020_000u64);

        let ext_double = map_external_button_event_to_json("double_tap", 1_700_000_021_000).unwrap();
        assert_eq!(ext_double["gesture"], "double_click");
        assert!(map_external_button_event_to_json("long_press_start", 1_700_000_022_000).is_none());
        assert!(map_external_button_event_to_json("long_press", 1_700_000_023_000).is_none());
        assert!(map_external_button_event_to_json("long", 1_700_000_024_000).is_none());
        assert!(map_external_button_event_to_json("", 1_700_000_025_000).is_none());
    }

    #[test]
    fn resolves_cached_peripheral_id_from_scan_cache_by_id_or_name() {
        let mut cache: HashMap<String, CachedScanEntry<String>> = HashMap::new();
        cache.insert(
            "uuid-v1-a".to_string(),
            CachedScanEntry {
                name: "DYJ_001A".to_string(),
                kind: DeviceKind::DyjV1,
                peripheral_id: Some("pid-dyj-001a".to_string()),
            },
        );
        cache.insert(
            "uuid-v2-b".to_string(),
            CachedScanEntry {
                name: "DYJV2_9920".to_string(),
                kind: DeviceKind::CardV2,
                peripheral_id: Some("pid-v2-9920".to_string()),
            },
        );

        // 1) Exact id + matching name hits cached PeripheralId immediately
        assert_eq!(
            resolve_cached_peripheral_id(&cache, "uuid-v1-a", Some("DYJ_001A"), DeviceKind::DyjV1),
            Some("pid-dyj-001a".to_string())
        );
        // 2) Empty/stale id but exact (DyjV1, name) still hits cached PeripheralId without 5s rescan
        assert_eq!(
            resolve_cached_peripheral_id(&cache, "", Some("DYJ_001A"), DeviceKind::DyjV1),
            Some("pid-dyj-001a".to_string())
        );
        // 3) Mismatched name or kind never returns wrong device's PeripheralId
        assert_eq!(
            resolve_cached_peripheral_id(&cache, "uuid-v1-a", Some("DYJ_OTHER"), DeviceKind::DyjV1),
            None
        );
        assert_eq!(
            resolve_cached_peripheral_id(&cache, "uuid-v2-b", Some("DYJV2_9920"), DeviceKind::DyjV1),
            None
        );
    }

    #[tokio::test]
    async fn atomic_v1_server_download_validates_amr_header_size_and_cleans_part_on_truncation() {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let dir = std::env::temp_dir().join(format!("rc-v1-atomic-srv-{}", std::process::id()));
        let _ = tokio::fs::remove_dir_all(&dir).await;
        tokio::fs::create_dir_all(&dir).await.unwrap();

        // Case 1: Truncated .amr (expected 42 bytes, server sends only 15 bytes) -> rejects & deletes .part
        {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                let (mut s, _) = listener.accept().unwrap();
                let mut buf = [0u8; 1024];
                let _ = s.read(&mut buf).unwrap();
                let partial = b"#!AMR-WB\n\x7c\x7c\x7c\x7c\x7c\x7c";
                write!(
                    s,
                    "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    partial.len()
                )
                .unwrap();
                s.write_all(partial).unwrap();
            });
            let server = DyjV1ServerClient::new(&format!("http://127.0.0.1:{port}")).unwrap();
            let err = atomic_download_dyj_server_file(
                &server,
                "DEV001",
                "audio_trunc.amr",
                &dir,
                Some(42),
                None,
            )
            .await
            .unwrap_err();
            handle.join().unwrap();
            assert!(err.message.contains("长度不完整"), "unexpected err: {}", err.message);
            assert!(!dir.join("audio_trunc.amr.part").exists());
            assert!(!dir.join("audio_trunc.amr").exists());
        }

        // Case 2: Invalid header .amr (not starting with #!AMR-WB\n) -> rejects & deletes .part
        {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                let (mut s, _) = listener.accept().unwrap();
                let mut buf = [0u8; 1024];
                let _ = s.read(&mut buf).unwrap();
                let bad_body = b"NOT-AMR!!\x7c\x7c\x7c\x7c";
                write!(
                    s,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    bad_body.len()
                )
                .unwrap();
                s.write_all(bad_body).unwrap();
            });
            let server = DyjV1ServerClient::new(&format!("http://127.0.0.1:{port}")).unwrap();
            let err = atomic_download_dyj_server_file(
                &server,
                "DEV001",
                "audio_bad.amr",
                &dir,
                Some(13),
                None,
            )
            .await
            .unwrap_err();
            handle.join().unwrap();
            assert!(err.message.contains("#!AMR-WB"), "unexpected err: {}", err.message);
            assert!(!dir.join("audio_bad.amr.part").exists());
            assert!(!dir.join("audio_bad.amr").exists());
        }

        // Case 3: Zero expected bytes -> rejected upfront without creating corrupt file
        {
            let server = DyjV1ServerClient::new("http://127.0.0.1:9").unwrap();
            let err = atomic_download_dyj_server_file(
                &server,
                "DEV001",
                "img_empty.jpg",
                &dir,
                Some(0),
                None,
            )
            .await
            .unwrap_err();
            assert!(err.message.contains("0"));
            assert!(!dir.join("img_empty.jpg.part").exists());
            assert!(!dir.join("img_empty.jpg").exists());
        }

        // Case 4: Valid .amr and .jpg -> .part atomically renamed to final path
        {
            let valid_amr = b"#!AMR-WB\n\x7c\x7c\x7c\x7c";
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                let (mut s, _) = listener.accept().unwrap();
                let mut buf = [0u8; 1024];
                let _ = s.read(&mut buf).unwrap();
                write!(
                    s,
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    valid_amr.len()
                )
                .unwrap();
                s.write_all(valid_amr).unwrap();
            });
            let server = DyjV1ServerClient::new(&format!("http://127.0.0.1:{port}")).unwrap();
            let saved = atomic_download_dyj_server_file(
                &server,
                "DEV001",
                "audio_ok.amr",
                &dir,
                Some(valid_amr.len() as u64),
                None,
            )
            .await
            .unwrap();
            handle.join().unwrap();
            assert_eq!(saved.bytes_written, valid_amr.len() as u64);
            assert!(!dir.join("audio_ok.amr.part").exists());
            assert_eq!(tokio::fs::read(&saved.path).await.unwrap(), valid_amr);
        }

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn atomic_v1_ap_download_validates_amr_header_and_cleans_part_on_failure() {
        use std::io::{Read, Write};
        use std::net::TcpListener;

        let dir = std::env::temp_dir().join(format!("rc-v1-atomic-ap-{}", std::process::id()));
        let _ = tokio::fs::remove_dir_all(&dir).await;
        tokio::fs::create_dir_all(&dir).await.unwrap();

        // SoftAP serves 2 HTTP requests per atomic_download_dyj_ap_file:
        // 1) list_files() -> falls back to fallback_expected_bytes if 404
        // 2) download_file_to() -> body
        // Case A: Bad .amr header over SoftAP -> deletes .part
        {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                // 1st connection: list_files -> 404 so fallback_expected_bytes is used
                if let Ok((mut s1, _)) = listener.accept() {
                    let mut buf = [0u8; 1024];
                    let _ = s1.read(&mut buf);
                    let _ = s1.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                }
                // 2nd connection: download_file_to -> non-AMR payload
                if let Ok((mut s2, _)) = listener.accept() {
                    let mut buf = [0u8; 1024];
                    let _ = s2.read(&mut buf);
                    let bad = b"CORRUPTED_AMR";
                    let _ = write!(
                        s2,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        bad.len()
                    );
                    let _ = s2.write_all(bad);
                }
            });
            let ap = DyjV1ApClient::new("127.0.0.1", port).unwrap();
            let err = atomic_download_dyj_ap_file(&ap, "ap_bad.amr", &dir, Some(13), None)
                .await
                .unwrap_err();
            handle.join().unwrap();
            assert!(err.message.contains("#!AMR-WB"), "unexpected err: {}", err.message);
            assert!(!dir.join("ap_bad.amr.part").exists());
            assert!(!dir.join("ap_bad.amr").exists());
        }

        // Case B: Valid .amr over SoftAP -> atomically renamed
        {
            let valid_amr = b"#!AMR-WB\n\x04\x11\x22\x33\x44\x55";
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let handle = std::thread::spawn(move || {
                if let Ok((mut s1, _)) = listener.accept() {
                    let mut buf = [0u8; 1024];
                    let _ = s1.read(&mut buf);
                    let _ = s1.write_all(b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                }
                if let Ok((mut s2, _)) = listener.accept() {
                    let mut buf = [0u8; 1024];
                    let _ = s2.read(&mut buf);
                    let _ = write!(
                        s2,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        valid_amr.len()
                    );
                    let _ = s2.write_all(valid_amr);
                }
            });
            let ap = DyjV1ApClient::new("127.0.0.1", port).unwrap();
            let saved = atomic_download_dyj_ap_file(
                &ap,
                "ap_ok.amr",
                &dir,
                Some(valid_amr.len() as u64),
                None,
            )
            .await
            .unwrap();
            handle.join().unwrap();
            assert_eq!(saved.bytes_written, valid_amr.len() as u64);
            assert!(!dir.join("ap_ok.amr.part").exists());
            assert_eq!(tokio::fs::read(&saved.path).await.unwrap(), valid_amr);
        }

        let _ = tokio::fs::remove_dir_all(&dir).await;
    }

    #[tokio::test]
    async fn progress_tracking_writer_emits_monotonic_bytes_written() {
        use tokio::io::AsyncWriteExt as _;

        let mut reported = Vec::new();
        {
            let sink = Vec::<u8>::new();
            let mut writer = ProgressTrackingWriter::new(sink, |n| reported.push(n));
            writer.write_all(&[1u8; 512]).await.unwrap();
            writer.write_all(&[2u8; 5000]).await.unwrap();
            writer.flush().await.unwrap();
            assert_eq!(writer.written(), 5512);
        }
        assert_eq!(reported, vec![512, 5512]);
    }

    #[test]
    fn card_v2_taken_file_naming_preserves_firmware_device_name_and_unstamped_oldest_ext() {
        // 1) Explicit download with firmware synced timestamp: preserves firmware stamp name in deviceName
        let named_synced = resolve_card_v2_taken_file_naming(
            Some("059F19DF.APM"),
            "synced_1792392529.apm",
            "DYJV2_T4W25T",
        )
        .unwrap();
        assert!(
            named_synced.final_file_name.ends_with("_059F19DF.apm"),
            "unexpected final_file_name: {}",
            named_synced.final_file_name
        );
        assert_eq!(named_synced.original_name, "059F19DF.APM");
        assert_eq!(
            named_synced.device_name.as_deref(),
            Some("synced_1792392529.apm")
        );

        // 2) file.takeOldest when CardV2 file has NO .txt timestamp sidecar:
        //    must fall back to cleaned `taken.name` (preserving .apm extension instead of bare "oldest"!)
        let oldest_unstamped =
            resolve_card_v2_taken_file_naming(None, "059F19DF.APM", "DYJV2_T4W25T").unwrap();
        assert_eq!(oldest_unstamped.final_file_name, "059F19DF.APM");
        assert_eq!(oldest_unstamped.original_name, "059F19DF.APM");
        assert_eq!(oldest_unstamped.device_name.as_deref(), Some("059F19DF.APM"));

        // 3) file.takeOldest WITH firmware synced timestamp: formats timestamped _oldest.apm & keeps taken.name
        let oldest_stamped =
            resolve_card_v2_taken_file_naming(None, "synced_1792392529.apm", "DYJV2_T4W25T")
                .unwrap();
        assert!(
            oldest_stamped.final_file_name.ends_with("_oldest.apm"),
            "unexpected final_file_name: {}",
            oldest_stamped.final_file_name
        );
        assert_eq!(oldest_stamped.original_name, "oldest");
        assert_eq!(
            oldest_stamped.device_name.as_deref(),
            Some("synced_1792392529.apm")
        );

        // 4) Empty firmware taken.name falls back to BLE device name for deviceName and keeps .apm ext
        let oldest_empty = resolve_card_v2_taken_file_naming(None, "   ", "DYJV2_T4W25T").unwrap();
        assert_eq!(oldest_empty.final_file_name, "oldest.apm");
        assert_eq!(oldest_empty.device_name.as_deref(), Some("DYJV2_T4W25T"));
    }

    #[test]
    fn lazy_card_v2_bootstrap_guards_fg_ops_and_epoch_races() {
        use std::sync::atomic::{AtomicU64, AtomicUsize};

        let in_flight = AtomicUsize::new(0);
        let epoch = AtomicU64::new(10);

        // Verify command classification covers SD/Wi-Fi/OTA/recording operations
        for cmd in [
            "files",
            "download",
            "file.takeOldest",
            "takeOldest",
            "deleteFile",
            "wifi.open",
            "wifi.scan",
            "wifi.connect",
            "ota.info",
            "ota.main",
            "ota.wifi",
            "record",
            "record.start",
            "record.stop",
        ] {
            assert!(command_counts_as_fg_op(cmd), "{cmd} must count as fg op");
            assert!(
                command_touches_wifi_or_sd(cmd, &Value::Null),
                "{cmd} must bump wifi_or_sd_epoch"
            );
        }
        // Passive wifi.credentials only reads local BLE KV, whereas active wifi.credentials touches ESP32
        assert!(!command_touches_wifi_or_sd(
            "wifi.credentials",
            &json!({"passive": true})
        ));
        assert!(command_touches_wifi_or_sd(
            "wifi.credentials",
            &json!({"passive": false})
        ));
        assert!(!command_counts_as_fg_op("events.pull"));
        assert!(!command_counts_as_fg_op("link.ping"));

        // RAII guard increments & decrements cleanly even across scopes
        assert!(can_start_lazy_v2_bootstrap(&in_flight, false));
        {
            let _guard = ForegroundOpGuard::enter(&in_flight);
            assert_eq!(in_flight.load(Ordering::SeqCst), 1);
            // Case (a): auto-sync (`files`/`download`) in flight at t=3s -> bootstrap skipped!
            assert!(!can_start_lazy_v2_bootstrap(&in_flight, false));
        }
        assert_eq!(in_flight.load(Ordering::SeqCst), 0);
        assert!(can_start_lazy_v2_bootstrap(&in_flight, false));
        assert!(!can_start_lazy_v2_bootstrap(&in_flight, true));

        // Case (b): user opens Wi-Fi setup between t=3s and t=7s (`epoch` advances) -> must NOT close ESP32!
        let epoch_before_open = epoch.load(Ordering::SeqCst);
        assert!(can_close_lazy_v2_bootstrap_wifi(
            false,
            epoch_before_open,
            &in_flight,
            &epoch,
            false,
            false,
        ));
        epoch.fetch_add(1, Ordering::SeqCst);
        assert!(!can_close_lazy_v2_bootstrap_wifi(
            false,
            epoch_before_open,
            &in_flight,
            &epoch,
            false,
            false,
        ));
    }

    #[test]
    fn recognizes_dead_ble_adapter_errors() {
        assert!(is_dead_adapter_error(
            r#"BLE start_scan failed: Other("Channel closed")"#
        ));
        assert!(is_dead_adapter_error("Adapter failed to connect."));
        assert!(!is_dead_adapter_error("BLE permission denied"));
        assert!(!is_dead_adapter_error("Bluetooth powered off"));
    }

    #[test]
    fn extracts_wifi_open_from_legacy_state_info_without_boot_type() {
        assert!(!extract_card_v2_wifi_open(&json!({
            "authState": false,
            "recordRealtimeEnabled": false,
            "wifiOpen": false
        })));
        assert!(extract_card_v2_wifi_open(&json!({
            "wifiOpen": true
        })));
        assert!(extract_card_v2_wifi_open(&json!({
            "wifiEnabled": true
        })));
        assert!(!extract_card_v2_wifi_open(&Value::Null));
    }

    #[test]
    fn plans_card_control_ops_with_diff_clear_first_and_dedup() {
        let updates = vec![
            (ControlInput::Button(ButtonGesture::Single), ControlAction::RecordToggle),
            (ControlInput::Button(ButtonGesture::Double), ControlAction::None),
            (
                ControlInput::Button(ButtonGesture::LongPress),
                ControlAction::Other("agent_voice".into()),
            ),
            (
                ControlInput::Button(ButtonGesture::LongRelease),
                ControlAction::None,
            ),
            (ControlInput::Switch(SwitchPosition::On), ControlAction::RecordStart),
            (ControlInput::Switch(SwitchPosition::Off), ControlAction::None),
            // 重复键以最后一次为准
            (ControlInput::Button(ButtonGesture::Single), ControlAction::RecordMark),
        ];

        let current_raw = HashMap::from([
            // 已经一致 -> skip
            (
                ControlInput::Button(ButtonGesture::Single),
                Some("record_mark".to_string()),
            ),
            // 未占槽 (None) 且目标是 None -> skip (不写 "none")
            (ControlInput::Button(ButtonGesture::Double), None),
            // 需要更新为 agent_voice -> Set
            (
                ControlInput::Button(ButtonGesture::LongPress),
                Some("record_mark".to_string()),
            ),
            // 旧版残留的 "none" 占槽 -> Clear 释放槽位
            (
                ControlInput::Button(ButtonGesture::LongRelease),
                Some("none".to_string()),
            ),
            // 未配置且要设为 record_start -> Set
            (ControlInput::Switch(SwitchPosition::On), None),
            // 旧绑定被改为 None -> Clear 释放槽位
            (
                ControlInput::Switch(SwitchPosition::Off),
                Some("record_stop".to_string()),
            ),
        ]);

        let (ops, skipped) = plan_card_control_ops(&updates, &current_raw);
        assert_eq!(skipped, 2);
        assert_eq!(
            ops,
            vec![
                // Clear 必须排在 Set 之前以先释放槽位
                CardControlOp::Clear(ControlInput::Button(ButtonGesture::LongRelease)),
                CardControlOp::Clear(ControlInput::Switch(SwitchPosition::Off)),
                CardControlOp::Set(
                    ControlInput::Button(ButtonGesture::LongPress),
                    ControlAction::Other("agent_voice".into()),
                ),
                CardControlOp::Set(
                    ControlInput::Switch(SwitchPosition::On),
                    ControlAction::RecordStart,
                ),
            ]
        );
    }

    #[test]
    fn detects_kv_persist_code4_error() {
        let code4 = CardSdkError::Device {
            command: "CONFIG_SET".into(),
            code: 4,
            message: "persist failed".into(),
        };
        let code3 = CardSdkError::Device {
            command: "CONFIG_GET".into(),
            code: 3,
            message: "not found".into(),
        };
        let timeout = CardSdkError::Timeout {
            command: "CONFIG_SET".into(),
            seconds: 10,
        };
        assert!(is_kv_persist_error(&code4));
        assert!(!is_kv_persist_error(&code3));
        assert!(!is_kv_persist_error(&timeout));
    }

    #[test]
    fn parses_card_v2_autoconnect_payload_and_saved_ssid_routing() {
        assert_eq!(
            parse_autoconnect_ok_payload(&json!({
                "code": 0,
                "ssid": "Studio-2.4G",
                "ip": "192.168.1.42"
            })),
            Some(CardV2AutoConnectOk {
                ssid: "Studio-2.4G".to_string(),
                ip: Some("192.168.1.42".to_string()),
            })
        );
        assert_eq!(
            parse_autoconnect_ok_payload(&json!({"code": 1, "message": "all_failed"})),
            None
        );
        assert_eq!(parse_autoconnect_ok_payload(&json!({"code": 0})), None);

        let saved = vec!["Studio-2.4G".to_string(), "HomeWiFi".to_string()];
        assert!(should_use_card_v2_autoconnect_for_saved_wifi(
            "",
            "Studio-2.4G",
            &saved
        ));
        assert!(!should_use_card_v2_autoconnect_for_saved_wifi(
            "secret123",
            "Studio-2.4G",
            &saved
        ));
        assert!(!should_use_card_v2_autoconnect_for_saved_wifi(
            "",
            "Cafe-Open",
            &saved
        ));
    }

    #[test]
    fn known_ble_services_and_plausible_mtime_checks() {
        let services = known_ble_service_uuids();
        assert!(services.contains(&reai_omi_sdk::protocol::SVC_OMI_AUDIO_UUID));
        assert!(services.contains(&reai_omi_sdk::protocol::SVC_FRIEND_PENDANT_UUID));
        assert!(services.contains(&reai_feishu_sdk::SERVICE_UUID));
        assert!(services.contains(&reai_iflytek_sdk::SERVICE_UUID));
        assert!(services.contains(&reai_ae20_sdk::SERVICE_UUID));
        assert!(services.contains(&reai_pocket_sdk::ADVERTISED_SERVICE_5536));
        assert!(services.contains(&reai_limitless_sdk::SERVICE_UUID));
        assert!(services.contains(&reai_board_sdk::kernel::protocol_gatt::SERVICE_UUID));
        assert!(services.contains(&uuid::Uuid::parse_str("0000fe60-0000-1000-8000-00805f9b34fb").unwrap()));
        assert!(services.contains(&uuid::Uuid::parse_str(NUS_SERVICE_UUID).unwrap()));
        assert!(services.contains(&uuid::Uuid::parse_str("0000fe59-0000-1000-8000-00805f9b34fb").unwrap()));
        assert!(services.contains(&uuid::Uuid::parse_str("0000ff10-0000-1000-8000-00805f9b34fb").unwrap()));

        assert_eq!(normalize_mtime_sec(0), None);
        assert_eq!(normalize_mtime_sec(1_000_000_000), None);
        assert_eq!(normalize_mtime_sec(1_730_000_000), Some(1_730_000_000));
        assert_eq!(normalize_mtime_sec(1_730_000_000_123), Some(1_730_000_000));
    }

    #[test]
    fn resamples_pdm_drift_15578hz_to_16000hz_batch_and_streaming() {
        // 1 秒 15,578 Hz -> 16,000 Hz 样本数校准
        let src_len = 15_578usize;
        let input: Vec<i16> = (0..src_len)
            .map(|i| (((i as f64) * 2.0 * std::f64::consts::PI * 440.0 / 15_578.0).sin() * 12_000.0) as i16)
            .collect();
        let batch = resample_mono_i16(&input, CARD_V2_UNCALIBRATED_PDM_HZ, 16_000.0);
        assert!(
            (batch.len() as isize - 16_000).abs() <= 1,
            "expected ~16000 samples, got {}",
            batch.len()
        );
        // 与同率输入相比应零损失复制
        assert_eq!(resample_mono_i16(&input[..64], 16_000.0, 16_000.0), input[..64].to_vec());

        let mut streaming = StreamingLinearResampler::new(CARD_V2_UNCALIBRATED_PDM_HZ, 16_000.0);
        let mut streamed_out = Vec::new();
        for chunk in input.chunks(320) {
            streamed_out.extend(streaming.process(chunk));
        }
        assert!(
            (streamed_out.len() as isize - 16_000).abs() <= 2,
            "streamed length mismatch: {}",
            streamed_out.len()
        );
        let compare_len = batch.len().min(streamed_out.len());
        let max_diff = batch[..compare_len]
            .iter()
            .zip(streamed_out[..compare_len].iter())
            .map(|(a, b)| (i32::from(*a) - i32::from(*b)).abs())
            .max()
            .unwrap_or(0);
        assert!(max_diff <= 2, "batch vs streaming max sample diff = {max_diff}");
    }

    #[test]
    fn normalizes_card_v2_segment_metadata_and_ap_file_entry() {
        let seg = reai_card_sdk::RecordingSegmentName::parse("synced_1792392529_0140A9CA_02.apm")
            .expect("segment name should parse");
        assert!(seg.stamp.synced);
        assert_eq!(seg.stamp.timestamp, 1792392529);
        assert_eq!(seg.session.as_deref(), Some("0140A9CA"));
        assert_eq!(seg.seq, Some(2));

        let entry = reai_card_sdk::AccessPointFileEntry {
            name: "0140A9CA.APM".to_string(),
            size: 4_812_800,
            size_formatted: None,
            timestamp: None,
            date: None,
            session: Some("0140A9CA".to_string()),
            seq: Some(3),
            start_at: Some(1792393129),
            synced: Some(true),
        };
        let normalized = normalize_ap_file_entry(&entry, 0);
        assert_eq!(normalized["name"], "0140A9CA.APM");
        assert_eq!(normalized["session"], "0140A9CA");
        assert_eq!(normalized["seq"], 3);
        assert_eq!(normalized["synced"], true);
        assert_eq!(
            normalized["recordingName"],
            "synced_1792393129_0140A9CA_03.apm"
        );
    }

    #[test]
    fn classifies_dyj_camera_photos_and_videos() {
        assert_eq!(
            classify_dyj_media_kind("IMG_001.JPG", None),
            Some("photo")
        );
        assert_eq!(
            classify_dyj_media_kind("shot.jpeg", None),
            Some("photo")
        );
        assert_eq!(
            classify_dyj_media_kind("video_20261126-100000_ABCD_01.mp4", None),
            Some("video")
        );
        assert_eq!(
            classify_dyj_media_kind("clip.MOV", None),
            Some("video")
        );
        assert_eq!(
            classify_dyj_media_kind("raw_blob", Some("video")),
            Some("video")
        );
        assert_eq!(
            classify_dyj_media_kind("raw_blob", Some("photo")),
            Some("photo")
        );
        assert_eq!(
            classify_dyj_media_kind("audio_20261126-100000.amr", None),
            None
        );
    }

    #[test]
    fn throttles_dyj_upload_status_ble_polling_and_clamps_connect_budget() {
        assert!(!should_poll_dyj_upload_status(0));
        assert!(!should_poll_dyj_upload_status(1));
        assert!(!should_poll_dyj_upload_status(2));
        assert!(should_poll_dyj_upload_status(3));
        assert!(!should_poll_dyj_upload_status(4));
        assert!(!should_poll_dyj_upload_status(5));
        assert!(should_poll_dyj_upload_status(6));

        assert_eq!(
            clamp_dyj_connect_budget(None, false),
            (Duration::from_secs(26), 3)
        );
        assert_eq!(
            clamp_dyj_connect_budget(None, true),
            (Duration::from_secs(16), 2)
        );
        assert_eq!(
            clamp_dyj_connect_budget(Some(5_000), false),
            (Duration::from_secs(12), 2)
        );
        assert_eq!(
            clamp_dyj_connect_budget(Some(60_000), false),
            (Duration::from_secs(30), 3)
        );
        assert_eq!(
            clamp_dyj_connect_budget(Some(30_000), true),
            (Duration::from_secs(18), 2)
        );
    }

    #[test]
    fn event_feed_clear_items_keeps_monotonic_seq() {
        let mut feed = EventFeed::new();
        feed.push(json!({"kind": "disconnected"}));
        feed.push(json!({"kind": "button", "gesture": "click"}));
        assert_eq!(feed.since(0)["seq"], json!(2));
        assert_eq!(feed.since(0)["events"].as_array().map(|a| a.len()), Some(2));

        feed.clear_items_keep_seq();
        let after_clear = feed.since(0);
        assert_eq!(after_clear["seq"], json!(2));
        assert_eq!(after_clear["events"].as_array().map(|a| a.len()), Some(0));

        feed.push(json!({"kind": "power", "battery": {"level": 90}}));
        let fresh = feed.since(2);
        assert_eq!(fresh["seq"], json!(3));
        assert_eq!(fresh["events"].as_array().map(|a| a.len()), Some(1));
        assert_eq!(fresh["events"][0]["event"]["kind"], json!("power"));
    }

    #[test]
    fn wifi_cred_and_scan_retry_and_fallback_payload_helpers() {
        let code1 = CardSdkError::Device {
            command: "WIFI_CRED_LIST".to_owned(),
            code: 1,
            message: "Unknown command".to_owned(),
        };
        let code4 = CardSdkError::Device {
            command: "WIFI_CRED_LIST".to_owned(),
            code: 4,
            message: "flash busy".to_owned(),
        };
        let timeout = CardSdkError::Timeout {
            command: "WIFI_SCAN".to_owned(),
            seconds: 10,
        };
        assert!(is_wifi_cred_unsupported_error(&code1));
        assert!(!is_wifi_cred_unsupported_error(&code4));
        assert!(!is_wifi_cred_unsupported_error(&timeout));

        assert!(is_retryable_wifi_scan_error(&code1));
        assert!(is_retryable_wifi_scan_error(&timeout));
        assert!(!is_retryable_wifi_scan_error(&code4));

        assert_eq!(parse_fallback_wifi_from_payload(&json!({})), None);
        assert_eq!(
            parse_fallback_wifi_from_payload(&json!({
                "fallbackWifi": {"ssid": "  ", "password": "123"}
            })),
            None
        );
        assert_eq!(
            parse_fallback_wifi_from_payload(&json!({
                "fallbackWifi": {"ssid": "Office-2.4G", "password": ""}
            })),
            None
        );
        assert_eq!(
            parse_fallback_wifi_from_payload(&json!({
                "fallbackWifi": {"ssid": " Office-2.4G ", "password": " secret "}
            })),
            Some(("Office-2.4G".to_owned(), "secret".to_owned()))
        );
    }

    #[test]
    fn card_v2_charging_power_event_includes_battery_object() {
        let mapped = map_card_v2_event_to_json(
            CardV2Event::Power(reai_card_sdk::PowerEvent::Charging {
                charging: true,
                level: Some(68),
            }),
            1234,
        )
        .expect("charging event should map");
        assert_eq!(mapped["kind"], json!("power"));
        assert_eq!(mapped["battery"]["isCharging"], json!(true));
        assert_eq!(mapped["battery"]["charging"], json!(true));
        assert_eq!(mapped["battery"]["level"], json!(68));
        assert!(mapped["power"].is_object());
    }

    #[test]
    fn ble_keep_copy_requires_v320_or_newer() {
        assert!(!should_allow_ble_keep_copy(0));
        assert!(!should_allow_ble_keep_copy(200));
        assert!(!should_allow_ble_keep_copy(317));
        assert!(!should_allow_ble_keep_copy(319));
        assert!(should_allow_ble_keep_copy(320));
        assert!(should_allow_ble_keep_copy(321));
    }
}
