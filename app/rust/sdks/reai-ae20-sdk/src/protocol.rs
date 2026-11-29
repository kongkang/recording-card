//! 公模 `0xAE20` 录音卡（声云 / CB08 / QS668）二进制帧协议、CRC-16/XMODEM 与文件列表解析。

use std::collections::HashMap;

use chrono::{Datelike, Local, NaiveDateTime, TimeZone, Timelike};
use uuid::Uuid;

pub const SERVICE_UUID: Uuid = Uuid::from_u128(0x0000ae20_0000_1000_8000_00805f9b34fb);
pub const CHAR_WRITE_UUID: Uuid = Uuid::from_u128(0x0000ae21_0000_1000_8000_00805f9b34fb);
pub const CHAR_NOTIFY_UUID: Uuid = Uuid::from_u128(0x0000ae22_0000_1000_8000_00805f9b34fb);
pub const CHAR_KEY_NOTIFY_UUID: Uuid = Uuid::from_u128(0x0000ae23_0000_1000_8000_00805f9b34fb);

pub const FRAME_HEADER: u8 = 0x5A;
pub const MAX_FRAME_PAYLOAD_LEN: usize = 8192;

pub const TYPE_CTRL: u8 = 0;
pub const TYPE_AUDIO: u8 = 1;
pub const TYPE_FILE: u8 = 2;
pub const TYPE_KEY_OR_ACK: u8 = 3;

// TYPE 0: 控制通道
pub const CTRL_SYNC_TIME: u8 = 0;
pub const CTRL_GET_CAPACITY: u8 = 1;
pub const CTRL_CAPACITY_RSP: u8 = 2;
pub const CTRL_GET_BATTERY: u8 = 3;
pub const CTRL_BATTERY_RSP: u8 = 4;
pub const CTRL_GET_VERSION: u8 = 10;
pub const CTRL_VERSION_RSP: u8 = 11;
pub const CTRL_GET_MAC: u8 = 12;
pub const CTRL_MAC_RSP: u8 = 13;
pub const CTRL_DEVICE_MODE: u8 = 14;

// TYPE 1: 实时音频通道
pub const AUDIO_START: u8 = 0;
pub const AUDIO_DATA: u8 = 1;
pub const AUDIO_STOP: u8 = 2;
pub const AUDIO_PAUSE_RESUME: u8 = 3;
pub const AUDIO_STATE_EVT: u8 = 4;

// TYPE 2: 文件通道
pub const FILE_LIST_REQ: u8 = 0;
pub const FILE_LIST_RSP: u8 = 1;
pub const FILE_DOWNLOAD_REQ: u8 = 2;
pub const FILE_DOWNLOAD_START: u8 = 3;
pub const FILE_DOWNLOAD_DATA: u8 = 4;
pub const FILE_DOWNLOAD_END: u8 = 5;
pub const FILE_DOWNLOAD_ALL_END: u8 = 6;
pub const FILE_DOWNLOAD_ABORT: u8 = 7;
pub const FILE_DELETE_ONE_REQ: u8 = 8;
pub const FILE_DELETE_ONE_RSP: u8 = 13;
pub const FILE_LIST_DONE: u8 = 18;

// TYPE 3: 按键与录音状态
pub const KEY_EVT_START: u8 = 1;
pub const KEY_EVT_STOP: u8 = 3;
pub const KEY_EVT_PAUSE: u8 = 5;
pub const KEY_EVT_RESUME: u8 = 7;
pub const KEY_GET_REC_STATE: u8 = 19;
pub const KEY_REC_STATE_RSP: u8 = 20;

/// 裸 Opus 每帧 40 字节（20ms @ 16kHz 单声道 16kbps）。
pub const RAW_OPUS_FRAME_BYTES: usize = 40;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub seq: u8,
    pub data_type: u8,
    pub cmd: Option<u8>,
    pub params: Vec<u8>,
    pub crc_zero_legacy: bool,
}

impl Frame {
    pub fn is_ack(&self) -> bool {
        self.data_type == TYPE_KEY_OR_ACK && self.cmd.is_none()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Ae20FileEntry {
    pub display_name: String,
    pub raw_name: String,
    pub duration_or_time: u32,
    pub size: u32,
    pub raw_entry_28: Option<[u8; 28]>,
}

/// 标准 CRC-16/XMODEM（多项式 0x1021，初值 0x0000）。
pub fn crc16_xmodem(data: &[u8]) -> u16 {
    let mut crc: u16 = 0x0000;
    for &b in data {
        crc ^= u16::from(b) << 8;
        for _ in 0..8 {
            if (crc & 0x8000) != 0 {
                crc = (crc << 1) ^ 0x1021;
            } else {
                crc <<= 1;
            }
        }
    }
    crc
}

/// 编码命令帧：`5A | SEQ | CRC_LE | LEN_LE | TYPE | CMD | PARAMS...`
pub fn encode_cmd_frame(seq: u8, data_type: u8, cmd: u8, params: &[u8]) -> Vec<u8> {
    let payload_len = 2 + params.len();
    let len_le = (payload_len as u16).to_le_bytes();
    let mut crc_input = Vec::with_capacity(2 + payload_len);
    crc_input.extend_from_slice(&len_le);
    crc_input.push(data_type);
    crc_input.push(cmd);
    crc_input.extend_from_slice(params);
    let crc_le = crc16_xmodem(&crc_input).to_le_bytes();

    let mut frame = Vec::with_capacity(6 + payload_len);
    frame.push(FRAME_HEADER);
    frame.push(seq);
    frame.extend_from_slice(&crc_le);
    frame.extend_from_slice(&crc_input);
    frame
}

/// 编码 ACK 帧：`5A | SEQ | CRC_LE | 01 00 | 03`
pub fn encode_ack_frame(seq: u8) -> Vec<u8> {
    let crc_input = [0x01u8, 0x00, TYPE_KEY_OR_ACK];
    let crc_le = crc16_xmodem(&crc_input).to_le_bytes();
    vec![
        FRAME_HEADER,
        seq,
        crc_le[0],
        crc_le[1],
        0x01,
        0x00,
        TYPE_KEY_OR_ACK,
    ]
}

/// 编码同步时间参数（7B：year_le u16, month, day, hour, minute, second）。
pub fn encode_sync_time_params(now: chrono::DateTime<Local>) -> [u8; 7] {
    let year = (now.year().clamp(2000, 2099) as u16).to_le_bytes();
    [
        year[0],
        year[1],
        now.month() as u8,
        now.day() as u8,
        now.hour() as u8,
        now.minute() as u8,
        now.second() as u8,
    ]
}

/// 编码 `2-2` 原子 36 字节下载帧：`offset_LE32 + filename_fixed_24B`（不足补 0）。
/// 调用方必须通过单次 GATT 写入发往 `0xAE21`，不能分包。
pub fn encode_download_request_frame(seq: u8, offset: u32, filename: &str) -> Vec<u8> {
    let mut params = Vec::with_capacity(28);
    params.extend_from_slice(&offset.to_le_bytes());
    let mut name_buf = [0u8; 24];
    let raw = filename.as_bytes();
    let take = raw.len().min(24);
    name_buf[..take].copy_from_slice(&raw[..take]);
    params.extend_from_slice(&name_buf);
    encode_cmd_frame(seq, TYPE_FILE, FILE_DOWNLOAD_REQ, &params)
}

/// 编码 `2-8` 单文件删除参数：优先使用列表原始 28 字节记录，否则 `4B 0x00 + filename`。
pub fn encode_delete_one_params(raw_entry_28: Option<[u8; 28]>, filename: &str) -> Vec<u8> {
    if let Some(entry) = raw_entry_28 {
        return entry.to_vec();
    }
    let mut out = Vec::with_capacity(4 + filename.len() + 1);
    out.extend_from_slice(&[0u8; 4]);
    out.extend_from_slice(filename.as_bytes());
    out.push(0);
    out
}

/// 独立通道流式拆包器（`AE22` 与 `AE23` 必须各自持有独立实例）。
#[derive(Default)]
pub struct FrameAssembler {
    buf: Vec<u8>,
}

impl FrameAssembler {
    pub fn new() -> Self {
        Self { buf: Vec::new() }
    }

    pub fn feed(&mut self, chunk: &[u8]) -> Vec<Frame> {
        self.buf.extend_from_slice(chunk);
        let mut frames = Vec::new();
        loop {
            let Some(start) = self.buf.iter().position(|&b| b == FRAME_HEADER) else {
                self.buf.clear();
                break;
            };
            if start > 0 {
                self.buf.drain(..start);
            }
            if self.buf.len() < 6 {
                break;
            }
            let seq = self.buf[1];
            let crc_rx = u16::from_le_bytes([self.buf[2], self.buf[3]]);
            let payload_len = u16::from_le_bytes([self.buf[4], self.buf[5]]) as usize;
            if payload_len == 0 || payload_len > MAX_FRAME_PAYLOAD_LEN {
                self.buf.drain(..1);
                continue;
            }
            let total_len = 6 + payload_len;
            if self.buf.len() < total_len {
                break;
            }
            let computed = crc16_xmodem(&self.buf[4..total_len]);
            let crc_zero_legacy = crc_rx == 0x0000 && computed != 0x0000;
            if crc_rx != computed && crc_rx != 0x0000 {
                // CRC 不匹配，按噪声滑动 1 字节继续找帧头
                self.buf.drain(..1);
                continue;
            }
            let payload = &self.buf[6..total_len];
            let data_type = payload[0];
            let (cmd, params) = if payload.len() >= 2 {
                (Some(payload[1]), payload[2..].to_vec())
            } else {
                (None, Vec::new())
            };
            frames.push(Frame {
                seq,
                data_type,
                cmd,
                params,
                crc_zero_legacy,
            });
            self.buf.drain(..total_len);
        }
        frames
    }
}

/// 解析 `2-1` 文件列表响应负载。
/// 同时兼容两种公模固件布局：
/// 1. 固定 28 字节记录：`duration_or_time(BE32) + size(BE32) + name(20B)`
/// 2. 变长 `.` 结尾记录：`duration_or_time(BE32) + size(BE32) + name(..='.')`（或 `\0` 结尾）
pub fn parse_file_list_payload(params: &[u8]) -> Vec<Ae20FileEntry> {
    if params.len() < 4 {
        return Vec::new();
    }
    let count = u32::from_be_bytes([params[0], params[1], params[2], params[3]]) as usize;
    let body = &params[4..];
    if count == 0 || body.is_empty() {
        return Vec::new();
    }

    // 优先判断是否为标准固定 28B 布局
    if body.len() == count.saturating_mul(28) {
        let mut out = Vec::with_capacity(count);
        for chunk in body.chunks_exact(28) {
            let duration_or_time = u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
            let size = u32::from_be_bytes([chunk[4], chunk[5], chunk[6], chunk[7]]);
            let raw_bytes = &chunk[8..28];
            let end = raw_bytes.iter().position(|&b| b == 0).unwrap_or(raw_bytes.len());
            let raw_name = String::from_utf8_lossy(&raw_bytes[..end]).trim().to_string();
            let display_name = normalize_display_filename(&raw_name);
            let mut raw_28 = [0u8; 28];
            raw_28.copy_from_slice(chunk);
            if !raw_name.is_empty() {
                out.push(Ae20FileEntry {
                    display_name,
                    raw_name,
                    duration_or_time,
                    size,
                    raw_entry_28: Some(raw_28),
                });
            }
        }
        return out;
    }

    // 变长记录：每条 8 字节头 + 直到 `.` (0x2E) 或 `\0` 结束
    let mut out = Vec::with_capacity(count.min(256));
    let mut pos = 0usize;
    while pos + 8 < body.len() && out.len() < count {
        let duration_or_time =
            u32::from_be_bytes([body[pos], body[pos + 1], body[pos + 2], body[pos + 3]]);
        let size = u32::from_be_bytes([body[pos + 4], body[pos + 5], body[pos + 6], body[pos + 7]]);
        pos += 8;
        let start = pos;
        while pos < body.len() {
            let b = body[pos];
            pos += 1;
            if b == b'.' || b == 0 {
                break;
            }
        }
        let slice = &body[start..pos];
        let trimmed = slice
            .iter()
            .copied()
            .take_while(|&b| b != 0)
            .collect::<Vec<_>>();
        let raw_name = String::from_utf8_lossy(&trimmed).trim().to_string();
        if !raw_name.is_empty() {
            let display_name = normalize_display_filename(&raw_name);
            out.push(Ae20FileEntry {
                display_name,
                raw_name,
                duration_or_time,
                size,
                raw_entry_28: None,
            });
        }
    }
    out
}

pub fn normalize_display_filename(raw_name: &str) -> String {
    let trimmed = raw_name.trim();
    if let Some(stem) = trimmed.strip_suffix('.') {
        format!("{stem}.opus")
    } else if trimmed.contains('.') {
        trimmed.to_string()
    } else {
        format!("{trimmed}.opus")
    }
}

/// 生成下载候选文件名：当列表原始名以 `.` 截断时依次试 `.wav` → `.opus` → 原名。
pub fn candidate_download_names(raw_or_display: &str) -> Vec<String> {
    let trimmed = raw_or_display.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let push_uniq = |list: &mut Vec<String>, s: String| {
        if !s.is_empty() && !list.contains(&s) {
            list.push(s);
        }
    };
    if let Some(stem) = trimmed.strip_suffix('.') {
        push_uniq(&mut out, format!("{stem}.wav"));
        push_uniq(&mut out, format!("{stem}.opus"));
        push_uniq(&mut out, trimmed.to_string());
    } else if let Some(stem) = trimmed.strip_suffix(".opus") {
        push_uniq(&mut out, format!("{stem}.wav"));
        push_uniq(&mut out, trimmed.to_string());
        push_uniq(&mut out, format!("{stem}."));
    } else {
        push_uniq(&mut out, trimmed.to_string());
    }
    out
}

/// 将设备发出的裸 Opus 字节流按 40 字节帧切分（兼容单帧 40B 与 160B=4×40B 组合包）。
pub fn split_raw_opus_frames(bytes: &[u8]) -> Vec<&[u8]> {
    if bytes.is_empty() {
        return Vec::new();
    }
    if bytes.len() >= RAW_OPUS_FRAME_BYTES && bytes.len() % RAW_OPUS_FRAME_BYTES == 0 {
        bytes.chunks_exact(RAW_OPUS_FRAME_BYTES).collect()
    } else {
        vec![bytes]
    }
}

/// 尝试从公模文件名解析开始时间戳（秒），例如 `note20260710-162938.opus` 或 `note 2026-07-10_16-29-38.opus`。
pub fn parse_timestamp_from_filename(name: &str) -> Option<i64> {
    let digits: String = name.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() < 14 {
        return None;
    }
    let dt = NaiveDateTime::parse_from_str(&digits[..14], "%Y%m%d%H%M%S").ok()?;
    let ts = Local
        .from_local_datetime(&dt)
        .single()
        .map(|d| d.timestamp())?;
    (ts >= 1_577_836_800).then_some(ts)
}

pub fn matches_ae20_advertisement(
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
    let upper = name.to_ascii_uppercase();
    upper == "CB08"
        || upper.starts_with("CB08-")
        || upper.starts_with("CB08_")
        || upper.starts_with("CB08 ")
        || upper == "QS668"
        || upper.starts_with("QS668-")
        || upper.starts_with("QS668_")
        || upper.starts_with("QS668 ")
        || upper.starts_with("PNOTE")
        || upper.starts_with("SONICLOUD")
        || upper.starts_with("WB-RC100")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crc16_xmodem_matches_standard_vector() {
        assert_eq!(crc16_xmodem(b"123456789"), 0x31C3);
    }

    #[test]
    fn download_frame_matches_qs668_spec_example() {
        let frame = encode_download_request_frame(0x03, 0, "note20260710-162938.wav");
        assert_eq!(frame.len(), 36);
        let expected: [u8; 36] = [
            0x5a, 0x03, 0x9e, 0x20, 0x1e, 0x00, 0x02, 0x02, 0x00, 0x00, 0x00, 0x00, 0x6e, 0x6f,
            0x74, 0x65, 0x32, 0x30, 0x32, 0x36, 0x30, 0x37, 0x31, 0x30, 0x2d, 0x31, 0x36, 0x32,
            0x39, 0x33, 0x38, 0x2e, 0x77, 0x61, 0x76, 0x00,
        ];
        assert_eq!(frame.as_slice(), &expected);
    }

    #[test]
    fn assembler_handles_fragmented_valid_and_legacy_zero_crc_frames() {
        let mut asm = FrameAssembler::new();
        // Real battery response from spec: 5a 00 0c 89 03 00 00 04 5f (battery=95%)
        let bat = [0x5a, 0x00, 0x0c, 0x89, 0x03, 0x00, 0x00, 0x04, 0x5f];
        assert!(asm.feed(&[0xFF, 0xAA, 0x5a, 0x00]).is_empty());
        let f1 = asm.feed(&bat[2..]);
        assert_eq!(f1.len(), 1);
        assert_eq!(f1[0].data_type, TYPE_CTRL);
        assert_eq!(f1[0].cmd, Some(CTRL_BATTERY_RSP));
        assert_eq!(f1[0].params, vec![95]);
        assert!(!f1[0].crc_zero_legacy);

        // Legacy frame with CRC=0x0000 must still parse
        let legacy = [0x5a, 0x07, 0x00, 0x00, 0x03, 0x00, 0x00, 0x04, 0x6E];
        let f2 = asm.feed(&legacy);
        assert_eq!(f2.len(), 1);
        assert!(f2[0].crc_zero_legacy);
        assert_eq!(f2[0].params, vec![110]);
    }

    #[test]
    fn parses_fixed_20b_and_variable_dot_file_lists() {
        // 1. Fixed 28B entry
        let mut fixed = Vec::new();
        fixed.extend_from_slice(&1u32.to_be_bytes());
        fixed.extend_from_slice(&120u32.to_be_bytes());
        fixed.extend_from_slice(&4096u32.to_be_bytes());
        fixed.extend_from_slice(b"note20260710-162938.");
        let list = parse_file_list_payload(&fixed);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].raw_name, "note20260710-162938.");
        assert_eq!(list[0].display_name, "note20260710-162938.opus");
        assert!(list[0].raw_entry_28.is_some());
        assert_eq!(
            candidate_download_names(&list[0].raw_name),
            vec![
                "note20260710-162938.wav",
                "note20260710-162938.opus",
                "note20260710-162938."
            ]
        );

        // 2. Variable `.`-terminated entry
        let mut var = Vec::new();
        var.extend_from_slice(&2u32.to_be_bytes());
        var.extend_from_slice(&60u32.to_be_bytes());
        var.extend_from_slice(&2048u32.to_be_bytes());
        var.extend_from_slice(b" note 2026-07-10_16-29-38.");
        var.extend_from_slice(&90u32.to_be_bytes());
        var.extend_from_slice(&3072u32.to_be_bytes());
        var.extend_from_slice(b"note20251020-104111.");
        let vlist = parse_file_list_payload(&var);
        assert_eq!(vlist.len(), 2);
        assert_eq!(vlist[0].display_name, "note 2026-07-10_16-29-38.opus");
        assert_eq!(vlist[1].display_name, "note20251020-104111.opus");
    }

    #[test]
    fn splits_raw_opus_bundles_and_matches_advertisements() {
        let bundle = vec![0xAAu8; 160];
        let chunks = split_raw_opus_frames(&bundle);
        assert_eq!(chunks.len(), 4);
        assert!(chunks.iter().all(|c| c.len() == 40));

        let empty = HashMap::new();
        assert!(matches_ae20_advertisement(None, &[SERVICE_UUID], &empty));
        assert!(matches_ae20_advertisement(Some("CB08-8821"), &[], &empty));
        assert!(matches_ae20_advertisement(Some("QS668_01"), &[], &empty));
        assert!(!matches_ae20_advertisement(Some("DYJV2_ABC"), &[], &empty));
    }
}
