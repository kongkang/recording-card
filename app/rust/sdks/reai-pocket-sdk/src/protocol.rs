//! Hey Pocket AI (`PKT01`) `APP&` / `MCU&` ASCII BLE 协议解析与防冲突匹配。

use std::collections::HashMap;

use chrono::{NaiveDateTime, TimeZone, Utc};
use uuid::Uuid;

pub const ADVERTISED_SERVICE_5536: Uuid = Uuid::from_u128(0x00005536_0000_1000_8000_00805f9b34fb);
pub const ADVERTISED_SERVICE_2222: Uuid = Uuid::from_u128(0x00002222_0000_1000_8000_00805f9b34fb);

pub const AUDIO_SERVICE_UUID: Uuid = Uuid::from_u128(0x001120a0_2233_4455_6677_889912345678);
pub const AUDIO_DATA_CHAR_UUID: Uuid = Uuid::from_u128(0x001120a1_2233_4455_6677_889912345678);
pub const CMD_WRITE_ALT_CHAR_UUID: Uuid = Uuid::from_u128(0x001120a2_2233_4455_6677_889912345678);
pub const CMD_META_CHAR_UUID: Uuid = Uuid::from_u128(0x001120a3_2233_4455_6677_889912345678);

/// 讯飞 A1 厂商数据 Company ID（LE `"23"`），用于严格互斥防撞。
pub const IFLYTEK_MFD_COMPANY_ID: u16 = 0x3332;

/// 32 kbps MP3 固定码率：4000 字节/秒（144B @ 16kHz mono）。
pub const MP3_BYTES_PER_SECOND: u64 = 4_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PocketFileMeta {
    pub date: String,
    pub name: String,
    pub duration_secs: u64,
}

impl PocketFileMeta {
    pub fn full_key(&self) -> String {
        format!("{}/{}", self.date, self.name)
    }

    pub fn estimated_bytes(&self) -> u64 {
        self.duration_secs.saturating_mul(MP3_BYTES_PER_SECOND)
    }
}

/// 严格按广播名 `PKT01*` 或 `(0x5536 && 0x2222)` 匹配 Pocket AI，绝不单独靠 `001120a0` 匹配。
pub fn matches_pocket_advertisement(
    local_name: Option<&str>,
    services: &[Uuid],
    manufacturer_data: &HashMap<u16, Vec<u8>>,
) -> bool {
    if manufacturer_data.contains_key(&IFLYTEK_MFD_COMPANY_ID) {
        return false;
    }
    if let Some(name) = local_name.map(str::trim).filter(|s| !s.is_empty()) {
        let upper = name.to_ascii_uppercase();
        if upper.starts_with("IFLYTEK")
            || upper.starts_with("IFLYREC")
            || name.starts_with("讯飞")
            || name.starts_with("訊飛")
        {
            return false;
        }
        if upper.starts_with("PKT01") {
            return true;
        }
    }
    services.contains(&ADVERTISED_SERVICE_5536) && services.contains(&ADVERTISED_SERVICE_2222)
}

/// 规范化或派生 16 字符字母数字 session key（供硬件重置后首绑及后续重连一致发送）。
pub fn resolve_session_key(override_key: Option<&str>, ble_name: &str, device_id: &str) -> String {
    if let Some(k) = override_key.map(str::trim).filter(|s| s.len() >= 16) {
        return k.chars().take(16).collect();
    }
    let seed = if !ble_name.trim().is_empty() {
        ble_name.trim()
    } else {
        device_id.trim()
    };
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in seed.as_bytes() {
        hash ^= u64::from(*b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let mut out = String::with_capacity(16);
    let mut state = hash ^ 0x5245_4149_504B_5431; // "REAIPKT1"
    for _ in 0..16 {
        state ^= state >> 12;
        state ^= state << 25;
        state ^= state >> 27;
        let idx = ((state.wrapping_mul(0x2545F4914F6CDD1D)) >> 59) as usize & 31;
        out.push(ALPHABET[idx] as char);
    }
    out
}

pub fn parse_mcu_line(raw: &[u8]) -> Option<String> {
    let text = String::from_utf8_lossy(raw)
        .trim_matches(|c: char| c == '\0' || c.is_whitespace())
        .to_string();
    if text.starts_with("MCU&") {
        Some(text)
    } else {
        None
    }
}

pub fn parse_battery_reply(line: &str) -> Option<u8> {
    let rest = line.strip_prefix("MCU&BAT&")?;
    rest.trim().parse::<u8>().ok().map(|v| v.min(100))
}

pub fn parse_fw_reply(line: &str) -> Option<String> {
    line.strip_prefix("MCU&FW&").map(|s| s.trim().to_string())
}

pub fn parse_space_reply(line: &str) -> Option<(u64, u64)> {
    let rest = line.strip_prefix("MCU&SPA&")?;
    let mut parts = rest.split('&');
    let free_mb = parts.next()?.trim().parse::<u64>().ok()?;
    let total_mb = parts.next()?.trim().parse::<u64>().ok()?;
    Some((free_mb, total_mb))
}

pub fn parse_state_reply(line: &str) -> Option<u32> {
    line.strip_prefix("MCU&STE&")?
        .trim()
        .parse::<u32>()
        .ok()
}

pub fn parse_dir_entry(line: &str) -> Option<String> {
    let d = line.strip_prefix("MCU&DIRS&")?.trim();
    if d.is_empty() {
        None
    } else {
        Some(d.to_string())
    }
}

pub fn parse_dirs_sum(line: &str) -> Option<usize> {
    line.strip_prefix("MCU&DIRS_SUM&")?
        .trim()
        .parse::<usize>()
        .ok()
}

pub fn parse_file_entry(line: &str) -> Option<PocketFileMeta> {
    let rest = line.strip_prefix("MCU&F&")?;
    let mut parts = rest.split('&');
    let date = parts.next()?.trim().to_string();
    let name = parts.next()?.trim().to_string();
    let duration_secs = parts.next()?.trim().parse::<u64>().ok().unwrap_or(0);
    if date.is_empty() || name.is_empty() {
        return None;
    }
    Some(PocketFileMeta {
        date,
        name,
        duration_secs,
    })
}

pub fn parse_list_count(line: &str) -> Option<usize> {
    line.strip_prefix("MCU&LIST&")?
        .trim()
        .parse::<usize>()
        .ok()
}

pub fn parse_transfer_size(line: &str) -> Option<usize> {
    let val = line.strip_prefix("MCU&U&")?.trim();
    if val == "WIFI" {
        return None;
    }
    val.parse::<usize>().ok()
}

/// 拆分 `YYYY-MM-DD/name`（兼容 `YYYYMMDDHHmmss` 与 `PHYYMMDDHHmmss`）。
pub fn split_file_key(key: &str) -> Option<(&str, &str)> {
    let (date, name) = key.split_once('/')?;
    if date.is_empty() || name.is_empty() {
        return None;
    }
    Some((date, name))
}

/// 尽力从 Pocket 文件名（UTC）或日期推导秒级 Unix 时间戳；未知格式安全返回 None。
pub fn parse_start_at_from_name(name: &str) -> Option<i64> {
    let trimmed = name.trim();
    if trimmed.len() == 14 && trimmed.bytes().all(|b| b.is_ascii_digit()) {
        let dt = NaiveDateTime::parse_from_str(trimmed, "%Y%m%d%H%M%S").ok()?;
        return Some(Utc.from_utc_datetime(&dt).timestamp());
    }
    if let Some(rest) = trimmed.strip_prefix("PH") {
        if rest.len() == 12 && rest.bytes().all(|b| b.is_ascii_digit()) {
            let full = format!("20{rest}");
            let dt = NaiveDateTime::parse_from_str(&full, "%Y%m%d%H%M%S").ok()?;
            return Some(Utc.from_utc_datetime(&dt).timestamp());
        }
    }
    None
}

/// 在缓冲区中定位完整 MP3 帧边界（MPEG-2 Layer 3 16kHz mono 32kbps = 144B），返回可解码前缀长度。
pub fn split_complete_mp3_bytes(buf: &[u8]) -> usize {
    if buf.len() < 4 {
        return 0;
    }
    // 查找最后一个合法 MPEG sync (`0xFF 0xF3` / `0xFF 0xFB` / `0xFF 0xF2`)，保留尾部未完整帧给下一轮
    let mut last_sync = None;
    let mut i = 0usize;
    while i + 4 <= buf.len() {
        if buf[i] == 0xFF && (buf[i + 1] & 0xE0) == 0xE0 {
            last_sync = Some(i);
            // 针对 Pocket 固定的 MPEG-2 Layer 3 32kbps 16kHz 144B 步进加速
            if buf[i + 1] == 0xF3 && buf[i + 2] == 0x48 && i + 144 <= buf.len() {
                i += 144;
                continue;
            }
        }
        i += 1;
    }
    match last_sync {
        Some(pos) if pos + 144 <= buf.len() && buf[pos + 1] == 0xF3 && buf[pos + 2] == 0x48 => {
            pos + 144
        }
        Some(pos) if pos > 0 => pos,
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_mcu_responses_including_ph_call_names() {
        assert_eq!(parse_battery_reply("MCU&BAT&58"), Some(58));
        assert_eq!(parse_fw_reply("MCU&FW&1.8"), Some("1.8".into()));
        assert_eq!(
            parse_space_reply("MCU&SPA&060846&061032"),
            Some((60846, 61032))
        );
        assert_eq!(parse_dir_entry("MCU&DIRS&2026-03-28"), Some("2026-03-28".into()));
        assert_eq!(parse_dirs_sum("MCU&DIRS_SUM&003"), Some(3));
        assert_eq!(parse_list_count("MCU&LIST&020"), Some(20));

        let f1 = parse_file_entry("MCU&F&2026-03-28&20260328001919&6222").unwrap();
        assert_eq!(f1.full_key(), "2026-03-28/20260328001919");
        assert_eq!(f1.estimated_bytes(), 6222 * 4000);
        assert!(parse_start_at_from_name(&f1.name).is_some());

        let f2 = parse_file_entry("MCU&F&2026-10-02&PH261002211958&120").unwrap();
        assert_eq!(f2.full_key(), "2026-10-02/PH261002211958");
        assert!(parse_start_at_from_name(&f2.name).is_some());

        assert_eq!(parse_transfer_size("MCU&U&167798"), Some(167798));
        assert_eq!(parse_transfer_size("MCU&U&WIFI"), None);
    }

    #[test]
    fn prevents_001120a0_collision_with_iflytek_a1() {
        let empty = HashMap::new();
        // Shared UUID alone MUST NOT match Pocket AI
        assert!(!matches_pocket_advertisement(
            None,
            &[AUDIO_SERVICE_UUID],
            &empty
        ));
        // PKT01 name or (5536 + 2222) services match Pocket AI
        assert!(matches_pocket_advertisement(
            Some("PKT01_GREY_1234ABCD"),
            &[AUDIO_SERVICE_UUID],
            &empty
        ));
        assert!(matches_pocket_advertisement(
            None,
            &[ADVERTISED_SERVICE_5536, ADVERTISED_SERVICE_2222],
            &empty
        ));

        // iFlytek MFD 0x3332 never matches Pocket AI
        let mut a1_mfd = HashMap::new();
        a1_mfd.insert(IFLYTEK_MFD_COMPANY_ID, b"03051401437265".to_vec());
        assert!(!matches_pocket_advertisement(
            Some("讯飞录音笔A1_11E0"),
            &[AUDIO_SERVICE_UUID],
            &a1_mfd
        ));
    }

    #[test]
    fn deterministic_16_char_key_generation() {
        let k1 = resolve_session_key(None, "PKT01_GREY_1234", "id1");
        let k2 = resolve_session_key(None, "PKT01_GREY_1234", "id1");
        assert_eq!(k1, k2);
        assert_eq!(k1.len(), 16);
        assert_eq!(
            resolve_session_key(Some("CUSTOM16CHARKEY!"), "PKT01_GREY_1234", "id1"),
            "CUSTOM16CHARKEY!"
        );
    }
}
