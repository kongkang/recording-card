# 2026-12-09 Agent 上下文审计与清理记录

## 1. 背景与定位

本文档记录 2026-12-07 至 2026-12-09 对本仓库 `AGENTS.md` 进行的去矛盾、无损拆瘦及关联 worktree 清理记录。存放在 `docs/` 下供排查与回溯，不进入根提示词。

## 2. 本次改动清单

| PR / 动作 | 合并 Commit | 改动范围 | 具体变更 |
| :--- | :--- | :--- | :--- |
| [kongkang/recording-card#177](https://github.com/kongkang/recording-card/pull/177) | `9a6ce72268` | `AGENTS.md`<br>`docs/design-baseline.md` | 1. 消除 `AGENTS.md` 同一文件内「总结结果均本地预置」与「旧预置数据口径已作废」的前后矛盾。<br>2. 将长篇 UI / 交互 / 路由栈 / `TBC` 设计基线从 `AGENTS.md` 无损拆出至 `docs/design-baseline.md`，改 UI/原型时按需读取。<br>3. 修正 `~/.Codex/AGENTS.md` 大小写为 `~/.codex/AGENTS.md`，并将 OAuth 借鉴路径明确标注为跨仓 `reai_mobile_app/lib/...`。 |
| 本地 worktree 清理 | — | 顶层 worktree `recpoint-sample` | 核验工作区零改动且相对 `origin/master` 零未合并提交后安全移除。 |

## 3. 验证结果

- 纯文档拆分与口径修正，无 `app/` 或 `prototype/` 代码变更；提交前核对 `git status` 仅包含 `AGENTS.md` 与新增 `docs/design-baseline.md`。

## 4. 明确未动的内容与原因

- **`AGENTS.md` 硬约束与红线**：完整保留本地转写优先、BLE 延迟物理边界、真实性红线、`NC/NT/TBC` 标记规范、`prototype/verify.cjs` 验收基准及 Flutter 修改约定。
- **`prototype/verify.cjs` 与 `app/test/`**：未改动现有验收脚本与测试用例。

## 5. 复盘：做对了什么 / 发现或踩过哪些坑

- **做对了什么**：解决了文档内同一事实两个相反口径的“精神分裂”问题，并把 ~15 KB 细节需求从每次必读的根文件拆入 `docs/design-baseline.md`，降低常规开发上下文负担。
- **后续建议**：设计基线中大量通用规则（如 `current.html` 零 `TBC`、`--page-pad-b: 48px`）后续若出现反复漏改，优先写入 `prototype/verify.cjs` 静态断言而非继续加长文档。

## 6. 后续异常排查与回退指南

- **可能征兆**：AI 开发 UI 或原型时未遵循 `v3` 布局/胶囊弹层/灵动岛细节规范。
- **排查与回退**：确认工作前是否按 `AGENTS.md` 索引读取了 `docs/design-baseline.md`；本次拆分内容 100% 保留于该文件内，可核对 PR `#177`（合并提交 `9a6ce72268`）逐条比对或局部回退。
