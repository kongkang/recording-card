//! `reai-pocket-sdk` —— Hey Pocket AI (`PKT01`) 录音卡 ReAI 风格第三方蓝牙 SDK。
//!
//! 基于公开逆向协议（`APP&`/`MCU&` ASCII 控制面 + `001120a1` 明文 16kHz MP3 数据面）实现：
//! - 严格通过 `PKT01*` 或 `(0x5536 && 0x2222)` 广播匹配，杜绝与讯飞 A1 (`001120a0`) 冲突
//! - 永不订阅 `0xFFD2`（避免 1.8 固件断连）
//! - 支持自定义/设备级 16 字符 session key 鉴权，硬件重置后一键首绑接管
//! - 支持日期目录分页列表、BLE 明文 MP3 拉取与实时录音监听转码为 16kHz 单声道 PCM/WAV

pub mod protocol;
pub mod session;

pub use protocol::{ADVERTISED_SERVICE_2222, ADVERTISED_SERVICE_5536, AUDIO_SERVICE_UUID};
pub use session::{set_session_key_override, PocketSdkDriver};
