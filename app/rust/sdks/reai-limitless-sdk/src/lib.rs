//! `reai-limitless-sdk` —— Limitless Pendant (`LSPT01`) ReAI 风格第三方蓝牙 SDK。
//!
//! 基于 `MAkcanca/pendant-cli` 协议分析零外部 `protoc` 依赖手写实现：
//! - BLE GATT (`632de001` / `632de002` / `632de003`) + Proto3 分片重组传输层
//! - 分页 Flash Ring 目录映射（`LIMITLESS_PAGES_{start}_{end}.wav`）与单批删除
//! - 支持明文 Opus 与可选 ECDH P-256 + HKDF-SHA256 + AES-128-GCM 加密音频解密转码为 16kHz WAV
//! - 物理按键单击打点（`SdkDeviceEvent::Button { gesture: "single" }`）与远程录停控制

pub mod crypto;
pub mod proto;
pub mod session;

pub use proto::SERVICE_UUID;
pub use session::LimitlessSdkDriver;
