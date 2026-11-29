//! Limitless Pendant (`LSPT01`) 手写 Proto3 线协议与 BLE 分片重组层（零 `protoc` 依赖）。

use std::collections::HashMap;

use reai_ext_sdk::SdkError;
use uuid::Uuid;

pub const SERVICE_UUID: Uuid = Uuid::from_u128(0x632de001_604c_446b_a80f_7963e950f3fb);
pub const CHAR_WRITE_UUID: Uuid = Uuid::from_u128(0x632de002_604c_446b_a80f_7963e950f3fb);
pub const CHAR_NOTIFY_UUID: Uuid = Uuid::from_u128(0x632de003_604c_446b_a80f_7963e950f3fb);
pub const BAS_BATTERY_LEVEL_UUID: Uuid = Uuid::from_u128(0x00002a19_0000_1000_8000_00805f9b34fb);

/// 默认安全分片载荷（兼容 iOS/Android ATT MTU）。
pub const DEFAULT_FRAGMENT_PAYLOAD: usize = 180;

pub fn matches_limitless_advertisement(
    local_name: Option<&str>,
    services: &[Uuid],
    _manufacturer_data: &HashMap<u16, Vec<u8>>,
) -> bool {
    if services.iter().any(|u| *u == SERVICE_UUID) {
        return true;
    }
    let Some(name) = local_name.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    lower == "pendant"
        || lower.starts_with("pendant-")
        || lower.starts_with("pendant_")
        || lower.starts_with("pendant ")
        || lower.starts_with("limitless")
}

// ── Minimal Proto3 Wire Primitives ──

fn encode_varint(mut v: u64, out: &mut Vec<u8>) {
    while v > 0x7F {
        out.push(((v & 0x7F) as u8) | 0x80);
        v >>= 7;
    }
    out.push((v & 0x7F) as u8);
}

fn encode_tag(field: u32, wire_type: u8, out: &mut Vec<u8>) {
    encode_varint((u64::from(field) << 3) | u64::from(wire_type), out);
}

fn encode_bytes_field(field: u32, data: &[u8], out: &mut Vec<u8>) {
    encode_tag(field, 2, out);
    encode_varint(data.len() as u64, out);
    out.extend_from_slice(data);
}

fn encode_uint_field(field: u32, val: u64, out: &mut Vec<u8>) {
    encode_tag(field, 0, out);
    encode_varint(val, out);
}

fn encode_bool_field(field: u32, val: bool, out: &mut Vec<u8>) {
    if val {
        encode_uint_field(field, 1, out);
    }
}

fn decode_varint(buf: &[u8], pos: &mut usize) -> Result<u64, SdkError> {
    let mut res = 0u64;
    let mut shift = 0u32;
    loop {
        if *pos >= buf.len() {
            return Err(SdkError::Protocol("Proto3 varint 截断".into()));
        }
        let b = buf[*pos];
        *pos += 1;
        res |= u64::from(b & 0x7F) << shift;
        if (b & 0x80) == 0 {
            return Ok(res);
        }
        shift += 7;
        if shift > 63 {
            return Err(SdkError::Protocol("Proto3 varint 溢出".into()));
        }
    }
}

fn skip_field(wire_type: u8, buf: &[u8], pos: &mut usize) -> Result<(), SdkError> {
    match wire_type {
        0 => {
            let _ = decode_varint(buf, pos)?;
            Ok(())
        }
        1 => {
            if *pos + 8 > buf.len() {
                return Err(SdkError::Protocol("Proto3 fixed64 截断".into()));
            }
            *pos += 8;
            Ok(())
        }
        2 => {
            let len = decode_varint(buf, pos)? as usize;
            if *pos + len > buf.len() {
                return Err(SdkError::Protocol("Proto3 length-delimited 截断".into()));
            }
            *pos += len;
            Ok(())
        }
        5 => {
            if *pos + 4 > buf.len() {
                return Err(SdkError::Protocol("Proto3 fixed32 截断".into()));
            }
            *pos += 4;
            Ok(())
        }
        _ => Err(SdkError::Protocol(format!("未知 Proto3 wire_type: {wire_type}"))),
    }
}

fn read_bytes<'a>(buf: &'a [u8], pos: &mut usize) -> Result<&'a [u8], SdkError> {
    let len = decode_varint(buf, pos)? as usize;
    if *pos + len > buf.len() {
        return Err(SdkError::Protocol("Proto3 bytes 越界".into()));
    }
    let slice = &buf[*pos..*pos + len];
    *pos += len;
    Ok(slice)
}

// ── BLE Fragment Wrapper ──

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BleFragment {
    pub index: u32,
    pub seq: u32,
    pub num_fragments: u32,
    pub payload: Vec<u8>,
}

pub fn encode_ble_fragment(index: u32, seq: u32, num_fragments: u32, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(payload.len() + 16);
    encode_uint_field(1, u64::from(index), &mut out);
    encode_uint_field(2, u64::from(seq), &mut out);
    encode_uint_field(3, u64::from(num_fragments), &mut out);
    encode_bytes_field(4, payload, &mut out);
    out
}

pub fn fragment_message(index: u32, payload: &[u8], max_chunk: usize) -> Vec<Vec<u8>> {
    let chunk_size = max_chunk.max(20);
    if payload.is_empty() {
        return vec![encode_ble_fragment(index, 0, 1, &[])];
    }
    let chunks: Vec<&[u8]> = payload.chunks(chunk_size).collect();
    let total = chunks.len() as u32;
    chunks
        .into_iter()
        .enumerate()
        .map(|(seq, part)| encode_ble_fragment(index, seq as u32, total, part))
        .collect()
}

pub fn decode_ble_fragment(buf: &[u8]) -> Result<BleFragment, SdkError> {
    let mut index = 0u32;
    let mut seq = 0u32;
    let mut num_fragments = 0u32;
    let mut payload = Vec::new();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => index = decode_varint(buf, &mut pos)? as u32,
            (2, 0) => seq = decode_varint(buf, &mut pos)? as u32,
            (3, 0) => num_fragments = decode_varint(buf, &mut pos)? as u32,
            (4, 2) => payload = read_bytes(buf, &mut pos)?.to_vec(),
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(BleFragment {
        index,
        seq,
        num_fragments,
        payload,
    })
}

#[derive(Default)]
struct PendingAssembly {
    num_fragments: u32,
    parts: HashMap<u32, Vec<u8>>,
}

#[derive(Default)]
pub struct FragmentReassembler {
    pending: HashMap<u32, PendingAssembly>,
}

impl FragmentReassembler {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(&mut self, raw_notif: &[u8]) -> Result<Option<Vec<u8>>, SdkError> {
        let frag = decode_ble_fragment(raw_notif)?;
        let entry = self.pending.entry(frag.index).or_default();
        if frag.num_fragments > 0 && entry.num_fragments == 0 {
            entry.num_fragments = frag.num_fragments;
        }
        entry.parts.insert(frag.seq, frag.payload);
        if entry.num_fragments > 0 && entry.parts.len() >= entry.num_fragments as usize {
            let num = entry.num_fragments;
            let entry = self.pending.remove(&frag.index).unwrap_or_default();
            let mut full = Vec::new();
            for seq in 0..num {
                if let Some(p) = entry.parts.get(&seq) {
                    full.extend_from_slice(p);
                } else {
                    return Ok(None);
                }
            }
            return Ok(Some(full));
        }
        Ok(None)
    }
}

// ── Outbound ServerCommandMsg Builders ──

pub enum ServerCommand<'a> {
    SetCurrentTime { unix_timestamp_ms: u64 },
    DeleteFlashPage { older_than_or_equal_to_index: u32 },
    DownloadFlashPages { batch_mode_enabled: bool, real_time_mode_enabled: bool },
    GetDeviceInfo,
    StartRecording,
    StopRecording,
    GetDeviceStatus,
    SetServerPublicKey { server_pub_key: &'a [u8] },
}

pub fn encode_server_command(request_id: i64, cmd: ServerCommand<'_>) -> Vec<u8> {
    let mut out = Vec::with_capacity(64);
    // request_data = field 30 { request_id = 1 }
    let mut req_data = Vec::with_capacity(12);
    encode_uint_field(1, request_id as u64, &mut req_data);
    encode_bytes_field(30, &req_data, &mut out);

    match cmd {
        ServerCommand::SetCurrentTime { unix_timestamp_ms } => {
            let mut body = Vec::new();
            encode_uint_field(1, unix_timestamp_ms, &mut body);
            encode_bytes_field(6, &body, &mut out);
        }
        ServerCommand::DeleteFlashPage {
            older_than_or_equal_to_index,
        } => {
            let mut body = Vec::new();
            encode_uint_field(1, u64::from(older_than_or_equal_to_index), &mut body);
            encode_bytes_field(7, &body, &mut out);
        }
        ServerCommand::DownloadFlashPages {
            batch_mode_enabled,
            real_time_mode_enabled,
        } => {
            let mut body = Vec::new();
            encode_bool_field(1, batch_mode_enabled, &mut body);
            encode_bool_field(2, real_time_mode_enabled, &mut body);
            encode_bytes_field(8, &body, &mut out);
        }
        ServerCommand::GetDeviceInfo => {
            encode_bytes_field(14, &[], &mut out);
        }
        ServerCommand::StartRecording => {
            encode_bytes_field(17, &[], &mut out);
        }
        ServerCommand::StopRecording => {
            encode_bytes_field(18, &[], &mut out);
        }
        ServerCommand::GetDeviceStatus => {
            encode_bytes_field(21, &[], &mut out);
        }
        ServerCommand::SetServerPublicKey { server_pub_key } => {
            let mut body = Vec::new();
            encode_bytes_field(1, server_pub_key, &mut body);
            encode_bytes_field(28, &body, &mut out);
        }
    }
    out
}

// ── Inbound PendantAllMsg & FlashPage Decoders ──

#[derive(Debug, Clone, Default)]
pub struct PendantDeviceInfo {
    pub serial_num: String,
    pub firmware_ver: String,
    pub oldest_flash_page: i32,
    pub newest_flash_page: i32,
    pub battery_percent: i32,
    pub device_audio_encryption_pub_key: Vec<u8>,
    pub is_recording: Option<bool>,
    pub is_charging: Option<bool>,
}

#[derive(Debug, Clone, Default)]
pub struct PendantStorageBuffer {
    pub session: i32,
    pub index: i32,
    pub flash_page: Vec<u8>,
    pub flash_page_error: i32,
}

#[derive(Debug, Clone, Default)]
pub struct PendantDeviceStatus {
    pub oldest_flash_page: Option<u32>,
    pub newest_flash_page: Option<i32>,
    pub free_capture_pages: Option<u32>,
    pub total_capture_pages: Option<u32>,
    pub is_recording: Option<bool>,
    pub battery_percent: Option<u8>,
    pub is_charging: Option<bool>,
}

#[derive(Debug, Clone, Default)]
pub struct PendantMessage {
    pub request_id: Option<i64>,
    pub error_message: Option<String>,
    pub device_info: Option<PendantDeviceInfo>,
    pub storage_buffer: Option<PendantStorageBuffer>,
    pub device_status: Option<PendantDeviceStatus>,
    pub battery_percent: Option<u8>,
    pub battery_charging: Option<bool>,
    pub button_event: Option<u32>,
}

#[derive(Debug, Clone, Default)]
pub struct EncryptedAudioChunk {
    pub nonce: Vec<u8>,
    pub ciphertext: Vec<u8>,
    pub tag: Vec<u8>,
    pub packet_offsets: Vec<i32>,
}

#[derive(Debug, Clone, Default)]
pub struct FlashAudioData {
    pub codec_beamforming_data: Vec<u8>,
    pub codec_manual_beamforming_data: Vec<u8>,
    pub encrypted: Option<EncryptedAudioChunk>,
}

#[derive(Debug, Clone, Default)]
pub struct FlashPage {
    pub absolute_timestamp_ms: u64,
    pub audio_chunks: Vec<FlashAudioData>,
}

fn decode_battery_status(buf: &[u8]) -> Result<(Option<u8>, Option<bool>), SdkError> {
    // shared.proto BatteryStatus: state=1 (CHARGING=2), voltage=2, percentage=3 (or soc/level)
    let mut pos = 0usize;
    let mut charging = None;
    let mut pct = None;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => {
                let st = decode_varint(buf, &mut pos)?;
                charging = Some(st == 1 || st == 2);
            }
            (2, 0) | (3, 0) => {
                let v = decode_varint(buf, &mut pos)?;
                if v <= 100 && pct.is_none() {
                    pct = Some(v as u8);
                }
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok((pct, charging))
}

fn decode_recording_status(buf: &[u8]) -> Result<Option<bool>, SdkError> {
    // shared.proto RecordingStatus: field 1 = state enum (RECORDING=1/2) or mode
    let mut pos = 0usize;
    let mut rec = None;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => {
                let v = decode_varint(buf, &mut pos)?;
                rec = Some(v == 1 || v == 2);
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(rec)
}

fn decode_storage_state(buf: &[u8], dst: &mut PendantDeviceStatus) -> Result<(), SdkError> {
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => dst.oldest_flash_page = Some(decode_varint(buf, &mut pos)? as u32),
            (2, 0) => dst.newest_flash_page = Some(decode_varint(buf, &mut pos)? as i32),
            (4, 0) => dst.free_capture_pages = Some(decode_varint(buf, &mut pos)? as u32),
            (5, 0) => dst.total_capture_pages = Some(decode_varint(buf, &mut pos)? as u32),
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(())
}

fn decode_device_status(buf: &[u8]) -> Result<PendantDeviceStatus, SdkError> {
    let mut out = PendantDeviceStatus::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (5, 2) => {
                let b = read_bytes(buf, &mut pos)?;
                decode_storage_state(b, &mut out)?;
            }
            (7, 2) => {
                let b = read_bytes(buf, &mut pos)?;
                out.is_recording = decode_recording_status(b)?;
            }
            (9, 2) => {
                let b = read_bytes(buf, &mut pos)?;
                let (pct, chg) = decode_battery_status(b)?;
                out.battery_percent = pct;
                out.is_charging = chg;
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

fn decode_device_info(buf: &[u8]) -> Result<PendantDeviceInfo, SdkError> {
    let mut out = PendantDeviceInfo::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (2, 2) => {
                out.serial_num = String::from_utf8_lossy(read_bytes(buf, &mut pos)?).to_string()
            }
            (3, 2) => {
                out.firmware_ver = String::from_utf8_lossy(read_bytes(buf, &mut pos)?).to_string()
            }
            (10, 0) => out.oldest_flash_page = decode_varint(buf, &mut pos)? as i32,
            (11, 0) => out.newest_flash_page = decode_varint(buf, &mut pos)? as i32,
            (12, 0) => out.battery_percent = decode_varint(buf, &mut pos)? as i32,
            (14, 2) => {
                let st = decode_device_status(read_bytes(buf, &mut pos)?)?;
                out.is_recording = st.is_recording;
                out.is_charging = st.is_charging;
            }
            (15, 2) => {
                out.device_audio_encryption_pub_key = read_bytes(buf, &mut pos)?.to_vec();
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

fn decode_storage_buffer(buf: &[u8]) -> Result<PendantStorageBuffer, SdkError> {
    let mut out = PendantStorageBuffer::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (2, 0) => out.session = decode_varint(buf, &mut pos)? as i32,
            (5, 0) => out.index = decode_varint(buf, &mut pos)? as i32,
            (6, 2) => out.flash_page = read_bytes(buf, &mut pos)?.to_vec(),
            (7, 0) => out.flash_page_error = decode_varint(buf, &mut pos)? as i32,
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

fn decode_button_status(buf: &[u8]) -> Result<Option<u32>, SdkError> {
    let mut pos = 0usize;
    let mut event = None;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => event = Some(decode_varint(buf, &mut pos)? as u32),
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(event)
}

fn decode_response_data(buf: &[u8]) -> Result<(Option<i64>, Option<String>), SdkError> {
    let mut pos = 0usize;
    let mut req_id = None;
    let mut err_msg = None;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => req_id = Some(decode_varint(buf, &mut pos)? as i64),
            (2, 2) => {
                let err_buf = read_bytes(buf, &mut pos)?;
                let mut epos = 0usize;
                while epos < err_buf.len() {
                    let etag = decode_varint(err_buf, &mut epos)?;
                    let ef = (etag >> 3) as u32;
                    let ewt = (etag & 0x07) as u8;
                    if (ef, ewt) == (2, 2) {
                        let s = String::from_utf8_lossy(read_bytes(err_buf, &mut epos)?).to_string();
                        if !s.is_empty() {
                            err_msg = Some(s);
                        }
                    } else {
                        skip_field(ewt, err_buf, &mut epos)?;
                    }
                }
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok((req_id, err_msg))
}

pub fn decode_pendant_all_msg(buf: &[u8]) -> Result<PendantMessage, SdkError> {
    let mut out = PendantMessage::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 2) => out.device_info = Some(decode_device_info(read_bytes(buf, &mut pos)?)?),
            (2, 2) => {
                out.storage_buffer = Some(decode_storage_buffer(read_bytes(buf, &mut pos)?)?)
            }
            (5, 2) => out.device_status = Some(decode_device_status(read_bytes(buf, &mut pos)?)?),
            (6, 2) => {
                let (rid, err) = decode_response_data(read_bytes(buf, &mut pos)?)?;
                out.request_id = rid;
                out.error_message = err;
            }
            (7, 2) => {
                let (pct, chg) = decode_battery_status(read_bytes(buf, &mut pos)?)?;
                out.battery_percent = pct;
                out.battery_charging = chg;
            }
            (8, 2) => out.button_event = decode_button_status(read_bytes(buf, &mut pos)?)?,
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

fn decode_encrypted_bytes(buf: &[u8]) -> Result<EncryptedAudioChunk, SdkError> {
    let mut out = EncryptedAudioChunk::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 2) => out.nonce = read_bytes(buf, &mut pos)?.to_vec(),
            (2, 2) => out.ciphertext = read_bytes(buf, &mut pos)?.to_vec(),
            (3, 2) => out.tag = read_bytes(buf, &mut pos)?.to_vec(),
            (4, 0) => out.packet_offsets.push(decode_varint(buf, &mut pos)? as i32),
            (4, 2) => {
                let packed = read_bytes(buf, &mut pos)?;
                let mut p = 0usize;
                while p < packed.len() {
                    out.packet_offsets.push(decode_varint(packed, &mut p)? as i32);
                }
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

fn decode_audio_data(buf: &[u8]) -> Result<FlashAudioData, SdkError> {
    let mut out = FlashAudioData::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (4, 2) => out.codec_beamforming_data = read_bytes(buf, &mut pos)?.to_vec(),
            (5, 2) => out.codec_manual_beamforming_data = read_bytes(buf, &mut pos)?.to_vec(),
            (13, 2) => out.encrypted = Some(decode_encrypted_bytes(read_bytes(buf, &mut pos)?)?),
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

pub fn decode_flash_page(buf: &[u8]) -> Result<FlashPage, SdkError> {
    let mut out = FlashPage::default();
    let mut pos = 0usize;
    while pos < buf.len() {
        let tag = decode_varint(buf, &mut pos)?;
        let field = (tag >> 3) as u32;
        let wt = (tag & 0x07) as u8;
        match (field, wt) {
            (1, 0) => out.absolute_timestamp_ms = decode_varint(buf, &mut pos)?,
            (3, 2) => {
                let chunk_buf = read_bytes(buf, &mut pos)?;
                let mut cpos = 0usize;
                while cpos < chunk_buf.len() {
                    let ctag = decode_varint(chunk_buf, &mut cpos)?;
                    let cf = (ctag >> 3) as u32;
                    let cwt = (ctag & 0x07) as u8;
                    if (cf, cwt) == (2, 2) {
                        out.audio_chunks
                            .push(decode_audio_data(read_bytes(chunk_buf, &mut cpos)?)?);
                    } else {
                        skip_field(cwt, chunk_buf, &mut cpos)?;
                    }
                }
            }
            _ => skip_field(wt, buf, &mut pos)?,
        }
    }
    Ok(out)
}

/// 将页范围格式化为标准分块文件名 `LIMITLESS_PAGES_{start}_{end}.wav`。
pub fn format_page_range_name(start: i32, end: i32) -> String {
    format!("LIMITLESS_PAGES_{start}_{end}.wav")
}

/// 解析 `LIMITLESS_PAGES_{start}_{end}.wav` 返回 `(start, end)`。
pub fn parse_page_range_name(name: &str) -> Option<(i32, i32)> {
    let stem = name
        .strip_prefix("LIMITLESS_PAGES_")?
        .strip_suffix(".wav")?;
    let (s, e) = stem.split_once('_')?;
    Some((s.parse::<i32>().ok()?, e.parse::<i32>().ok()?))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fragments_and_reassembles_multi_part_payload() {
        let payload = vec![0x42u8; 410];
        let frags = fragment_message(9, &payload, DEFAULT_FRAGMENT_PAYLOAD);
        assert_eq!(frags.len(), 3);

        let mut reasm = FragmentReassembler::new();
        assert!(reasm.push(&frags[2]).unwrap().is_none());
        assert!(reasm.push(&frags[0]).unwrap().is_none());
        let full = reasm.push(&frags[1]).unwrap().expect("reassembled");
        assert_eq!(full, payload);
    }

    #[test]
    fn encodes_server_command_and_decodes_pendant_msg_and_flash_page() {
        let cmd = encode_server_command(42, ServerCommand::GetDeviceInfo);
        assert!(!cmd.is_empty());

        // Build synthetic PendantAllMsg with request_id=42 + DeviceInfoMsg
        let mut dev_info = Vec::new();
        encode_bytes_field(2, b"LSPT-SN-001", &mut dev_info);
        encode_bytes_field(3, b"1.1.20", &mut dev_info);
        encode_uint_field(10, 10, &mut dev_info);
        encode_uint_field(11, 25, &mut dev_info);
        encode_uint_field(12, 87, &mut dev_info);

        let mut resp_data = Vec::new();
        encode_uint_field(1, 42, &mut resp_data);

        let mut all_msg = Vec::new();
        encode_bytes_field(1, &dev_info, &mut all_msg);
        encode_bytes_field(6, &resp_data, &mut all_msg);

        let parsed = decode_pendant_all_msg(&all_msg).unwrap();
        assert_eq!(parsed.request_id, Some(42));
        let info = parsed.device_info.unwrap();
        assert_eq!(info.serial_num, "LSPT-SN-001");
        assert_eq!(info.firmware_ver, "1.1.20");
        assert_eq!(info.oldest_flash_page, 10);
        assert_eq!(info.newest_flash_page, 25);
        assert_eq!(info.battery_percent, 87);

        // Synthetic FlashPage with plaintext Opus audio
        let mut audio = Vec::new();
        encode_bytes_field(4, &[1, 2, 3, 4], &mut audio);
        let mut chunk = Vec::new();
        encode_bytes_field(2, &audio, &mut chunk);
        let mut page = Vec::new();
        encode_uint_field(1, 1_730_000_000_000, &mut page);
        encode_bytes_field(3, &chunk, &mut page);
        let fp = decode_flash_page(&page).unwrap();
        assert_eq!(fp.absolute_timestamp_ms, 1_730_000_000_000);
        assert_eq!(fp.audio_chunks.len(), 1);
        assert_eq!(fp.audio_chunks[0].codec_beamforming_data, vec![1, 2, 3, 4]);
    }

    #[test]
    fn page_range_and_advertisement_matching() {
        let name = format_page_range_name(12, 43);
        assert_eq!(name, "LIMITLESS_PAGES_12_43.wav");
        assert_eq!(parse_page_range_name(&name), Some((12, 43)));

        let empty = HashMap::new();
        assert!(matches_limitless_advertisement(None, &[SERVICE_UUID], &empty));
        assert!(matches_limitless_advertisement(Some("Pendant-9C02"), &[], &empty));
        assert!(matches_limitless_advertisement(Some("Limitless Pendant"), &[], &empty));
        assert!(!matches_limitless_advertisement(Some("Omi-7F20"), &[], &empty));
    }
}
