//! `reai-ae20-sdk` —— 公模开放协议（`0xAE20`）AI 录音卡 ReAI 风格第三方蓝牙 SDK。
//!
//! 兼容声云 Pnote / SNUGOGO CB08 / QS668 等采用统一 `0xAE20` GATT 服务与
//! `0x5A + SEQ + CRC16-XMODEM` 帧协议的蓝牙录音卡：
//! - 免配对、免账号、免云端密钥直连
//! - 实时 16kHz 单声道裸 Opus 推流（`TYPE=1`，40B/20ms 帧）
//! - 离线分页文件列表（兼容 `2-18` 与 1.2s 空闲收尾）、原子 36B 断点续传下载与单文件删除
//! - 机身物理按键事件（`0xAE23` 独立组帧）与远程录停控制

pub mod protocol;
pub mod session;

pub use protocol::SERVICE_UUID;
pub use session::Ae20SdkDriver;
