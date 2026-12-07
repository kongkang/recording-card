# AGENTS.md · 录音卡项目协作规则

给接手本项目的工程师与 AI 协作者。全局通用规范见用户级 `~/.codex/AGENTS.md`，此处只写本项目特有约定。

## 当前阶段：语音转写 / 增量润色 / 分段总结（2026-11-08 起）

PR #7 已把正式版基线（真实 BLE 桥 + OAuth + 模型网关 + 真实总结 + 导出）合并进 master（`664211f`）。
本阶段在 `stage/asr-polish-timeline` 上实现「设备文件 → 本地切片 → 本地转写 → 云端窗口改写 → 话题分段 → 三处展示」，
完整计划见 `docs/handoff/handoff-2026-11-08-asr-polish-plan.md`（owner 已确认，2026-11-08）；**2026-11-13 设计升级（声纹标记、三元记忆图谱、睡前日记、4~6 格梦境漫画与 Skill 养成、物理按键 × 灵动岛 × A/B 双推送）与待 owner 回复确认的 12 项疑问清单见 `docs/handoff/handoff-2026-11-13-memory-diary-agent.md`**。

- `app/` 是 Flutter 工程（主交付物）。分层参考 reai_mobile_app：`lib/core`（config/models/theme/store）、`lib/services`、`lib/pages`、`lib/widgets`；测试在 `app/test/`。
- **验收基准 = `prototype/verify.cjs`**（以脚本最新 checks 为准）：Flutter 侧在 `app/test/` 建等价 widget/集成测试逐项对齐，命名与检查项一一对应。
- `prototype/` 采用**双版本单服务设计真源 + 发版快照**机制（`current.html` 当前版本 + `index.html` 目标版本 + `releases/vX.Y.Z.html` 发版快照）：严格遵循下方「设计稿双版本、进度标记（`NC`/`TBC`）与发版快照开发规范」节。
- 本阶段硬约束：
  - **本地转写优先**（SenseVoice + Silero VAD）；云端只做润色与分段总结。模型缺失时音频入库排队，**不上传音频、不编造文本**。
  - 说话人由声纹聚类推测，展示「说话人 1 / 2（推测）」；低置信度「未区分」，**不断言真实身份**。
  - 音频切片、转写文本、声纹 embedding 默认只在本机；云端只上行润色/总结所需的文本。
  - V1 走文件拉取，**延迟 20~35 分钟是 BLE 3~8 KB/s 的物理上限**；不做实时流。界面用「正在录音」状态块如实区分已转写 / 处理中 / 等待处理。
  - 失败必须如实呈现（未连接、未登录、模型缺失、润色失败），不静默降级成编造内容。
- 推翻设计基线（下一节）前先与 owner 确认，不顺手改。

## 目录职责

- `app/`——Flutter 工程（主交付物）。分层参考 reai_mobile_app：`lib/core`（config / models / theme / store）、`lib/services`（transcribe / polish / segment / recordings / net）、`lib/pages`、`lib/widgets`；测试在 `app/test/`。
- `prototype/`——设计真源目录（单文件内联 CSS/JS，无构建、无外部资源、`file://` 与同一本地 HTTP 服务均可直接打开）：
  - `prototype/current.html`：**当前版本**（与 `app/` 已落地能力对齐，零 `TBC`；待确认开发的新设计标 `NC`）。
  - `prototype/index.html`：**目标版本**（始终包含当前版本全部能力 + 待落地的未来 `TBC` 特性）。
  - `prototype/README.md`：双版本架构与 `NC` / `TBC` 标记管理说明。
  - `prototype/releases/vX.Y.Z.html`：**发版快照**（每次对外发版归档当时的 `current.html`，只读留存真实进度）。
  - `prototype/verify.cjs`：双版本自动化验收脚本（覆盖 `index.html` 86 项检查与 `current.html` 基线检查）。
- `docs/handoff/`——阶段交接文档（含开发期启动指令与 owner 硬约束）。
- `docs/SDK-CAPABILITY.md`——上游 SDK 能力对照（reai-card-sdk v0.0.6 @ 32a1b86，异步 Rust + btleplug，非 Flutter 插件）。
- `docs/RELEASE.md`——上架发布手册与 TestFlight 分发信息（App Apple ID `6834316655`、内外部测试组 ID、公开邀请链接 `https://testflight.apple.com/join/fMWkZSv5` 与外部构建记录）。
- `docs/gen-evidence/`——原型生成证据链（Flash prompt/output 留存、核验结果、旧版验收脚本）。**只读**。
- `archive/`——旧版原型与截图。**只读**，不作为当前结构的依据。

## 设计稿双版本、进度标记（NC / NT / TBC）与发版快照开发规范（2026-11-19 更新）

1. **同一服务、两页隔离存储**：同一本地 HTTP 服务运行 `prototype/`，顶栏 `[ 当前版 | 目标版 ]` 互跳（有快照时显示 `▾`）；存储键严格隔离（`current.html`: `rc-*-cur-v1`，`index.html`: `rc-*-v1`，快照按版本隔离）。
2. **三进度标签语义（`NC` / `NT` / `TBC`）**：
   - **`NC`（Need Confirm · 当前版待确认开发）**：当前版本已完成原型设计、待 owner 确认后立即在 `app/` 开发的功能；先改 `current.html` 并同步 `index.html`，标注 `NC` 与顶栏 `NC·N` 清单，获确认前不提前改 `app/`，开发对齐测试后摘除 `NC`。
   - **`NT`（Need Test · 已开发待补设计与测试）**：功能已在 `app/` 开发完成，但仍需继续细化设计并完成真机/专项测试验证的功能；在 `current.html` 与 `index.html` 对应入口及子页标注紫色 `NT` 徽章（`.nt-badge`）与顶栏 `NT·N` 清单（`[data-testid="nt-btn"]`），测试闭环后再摘除 `NT`。
   - **`TBC`（To Be Confirmed · 目标版未来规划）**：仅存在于 `index.html` 的未来演进能力，标注 `TBC` 并列入顶栏 `目标版·M` 清单；`current.html` 严格保持零 `TBC`。
3. **归属与同步流程**：
   - **默认归属当前版**：owner 未明示仅改目标版时，默认改 `current.html` 并同步 `index.html`（若与既有 `TBC` 冲突先确认方案）；推进 PR 合并确认设计后开发 `app/`、对齐 `app/test/`、去标 `NC`、跑 `verify.cjs` 与 `flutter analyze && flutter test` 后合并。
   - **仅改目标版 / 功能晋升**：明确仅规划未来时只改 `index.html` 与 `TBC` 清单；owner 确认晋升某 `TBC` 后，移出 `TBC` 清单并合入 `current.html`（开发前标 `NC`，落地后去标）。
4. **发版快照（`prototype/releases/vX.Y.Z.html`）**：对外发版打 Tag 时运行 `node prototype/snapshot-release.mjs vX.Y.Z` 归档只读快照并写入 `RELEASE_SNAPSHOTS`（日常 PR 不生成）。

## 设计基线（2026-11-07 v3 打磨，完整规格见 `docs/design-baseline.md`）

- 详细 UI / 交互 / 路由栈 / `TBC` 规划基线已拆至 [docs/design-baseline.md](docs/design-baseline.md)，修改界面、原型或 PRD 时按需查阅；推翻设计基线前先与 owner 确认，不顺手改。
- Tab 结构为「全部 / 记录 / 总结」，总结结果提供 Markdown 与可交互 HTML 两种视图（均基于真实数据；旧本地预置口径已于 2026-11-08 作废）。

## 真实性红线（2026-11-08 起：全链路转真实，预置数据退役）

owner 明确要求「做正式发布版，所有问题都要解决」，旧口径（业务数据一律用本地预置示例）**已作废**，改为：

- **硬件**：经 `app/rust/card_bridge`（C ABI，`card_bridge_command` 单一入口）接 reai-card-sdk v0.0.6 真实 BLE——扫描/连接/电量/固件版本/存储/录音控制/打点/文件列表与下载/AP→WAV 转码/Wi-Fi 扫描与凭据/同步上传/两阶段 OTA。桥不可用（模拟器）时**显式失败**，不回退预置假数据。
- **转写与总结**：真实调用后端模型网关（`RC_API_BASE` 默认 `https://block2-api.wainao.chat`；ASR `/api/model-gateway/v1/audio/transcriptions`，总结 `/chat/completions`），鉴权走真实 OAuth2（PKCE S256 + 系统浏览器授权 + Keychain 存 token）。未配置/未登录时给出**明确错误并可重试**，绝不展示编造内容。
- **仍未接**：声纹/说话人分离（ASR 不返回，界面按「未区分」呈现，不编造 A/B 身份）。本阶段 P2 起改为本地聚类推测，展示仍必须标「推测」。
- 界面仍按真实上线形态呈现，不出现「模拟/演示/未接云端」标注；但真实失败（未连接、未登录、服务不可用）必须如实提示。
- 交互视图只允许预置安全内容，不执行任意 HTML/脚本（WebView 场景禁用，Flutter 侧用原生组件还原）。

## 修改约定

- **「提交代码」= 全流程（commit → push → PR → merge）**：当 owner 说「提交代码」时，代表完整执行 `commit → push → PR → merge` 全流程（仅当 owner 明确指定「先做 commit / 仅本地 commit」时才只执行本地 `git commit`）。
- Flutter 侧测试锚点用 `Key('data-testid 同名')`：`prototype/verify.cjs` 的 `data-testid` 是需求语义，App 与测试两侧改名必须同步。
- 验收流程顺序与页面导航强相关（如：详情页内先看原始数据再返回），改交互流时同步改测试。
- Flutter 改完必跑 `cd app && flutter analyze && flutter test`，结果如实贴出；失败不隐瞒。
- 真机验证：`flutter test integration_test/hardware_probe_test.dart -d <deviceId>`（硬件在环探针）、`flutter test integration_test/recording_pipeline_test.dart -d <deviceId>`（取回→转 WAV）与 `flutter drive --driver=test_driver/integration_test.dart --target=integration_test/ui_flow_test.dart -d <deviceId>`（界面动线 + 截图，产物在 /tmp/rc-shots）。
- 本地转写全链路（会移动设备文件，只取一个）：`flutter test integration_test/pipeline_device_test.dart -d <deviceId> --dart-define=RC_SPIKE_WAIT_FOR_MODELS=true`；开发期模型用 `devicectl` 拷到应用容器 `Library/Application Support/models/`（见 `docs/ASR-PIPELINE.md` §6）。重装后 iOS TCC 会重置，首次需在真机点「允许蓝牙 / 允许本地网络」。
- 本地 ASR 模型开发期 sideload：SenseVoice 取自 `~/Library/Application Support/reai-vibe-board/models/sensevoice-int8/`，VAD 取自 `reai_mobile_app/assets/models/silero_vad.onnx`；生产必须走 `RC_MODEL_MANIFEST`/`RC_MODEL_BASE` 下载，**不把 237MB 模型提交进仓库**。
- 转写/润色的时间语义一律用「相对录音起点的毫秒」存储，展示时再叠加设备 `start_at`；不用本地墙钟推算设备时间。
- Rust 桥构建必须用 rustup 工具链（`app/rust/build-ios.sh` 已固定 1.94.0）：本机 PATH 里 Homebrew 的 rustc 会遮住 rustup，而它没有 iOS std。
- SDK 未决项（固件 OTA 接口、Wi-Fi 是否仅 2.4GHz）不编造：按设计稿交互实现 + 代码 `TODO` + `docs/SDK-CAPABILITY.md` 对照表登记，不阻塞主线。
- OAuth 借鉴 reai_mobile_app 仓库（路径位于 `reai_mobile_app/lib/...`）：`reai_mobile_app/lib/core/config/auth_mode.dart`、`reai_mobile_app/lib/core/config/remote/endpoint_resolver.dart`、`reai_mobile_app/lib/core/config/remote/client_config.dart`、`reai_mobile_app/lib/main_mobile.dart`；登录 UI 按真实上线形态做，凭据/端点配置走 `--dart-define`。
- CI 使用规范：本仓库开源（GNU AGPL-3.0），GitHub Actions CI 主要用于构建打包、自动测试与版本分发，请正常、克制地使用 CI 资源（避免高频空跑、死循环触发或无关大产物缓存滥用）。
