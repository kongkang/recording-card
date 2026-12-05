# Issue #165「01｜时间轴」可重复回放基线与改动前后对比报告（2026-12-06）

关联 Issue：[#165 `[V1 冻结基准 / 创始人 TODO] Recording Card 收口、三 Tab 验收与库存回款`](https://github.com/kongkang/recording-card/issues/165)

## 1. 回放样本集（脱敏可重复夹具）

固化位置：[timeline_v1_replay_corpus.dart](../../app/test/fixtures/timeline_v1_replay_corpus.dart)，验收测试：[timeline_v1_replay_acceptance_test.dart](../../app/test/timeline_v1_replay_acceptance_test.dart)。

| 样本 | 对应场景 | 覆盖难点 |
| --- | --- | --- |
| **Sample A** (`alwaysOnFullDaySample`) | Always On 全天录音 | 静音 ASR 幻觉（`그.` / `Yeah.`）、`嗯，好的` 标题反例、跨分片 RPA+Computer Use 同一事件合并、35 秒短视频外放插播、独立话题切换（3D 公寓电梯预加载） |
| **Sample B** (`onDemandMeetingSample`) | 随用随开会议录音 | 主动起停 `explicitSessionEnd: true` 会话边界、会后 10 秒另起独立备忘不误合并、首屏直接读懂主题与 3 条结论/待办、不依赖手动生成总结 |
| **Sample C** (`bleReconnectContinuousSample`) | 断连重连连续对话 | 蓝牙意外断连/重连生成新 `sessionId`（无 `explicitSessionEnd`），12 秒空档不断裂成碎片卡 |

## 2. 改动前后对比（PR #167 / #169 / #170 / #171 + PR #2）

| 验收维度 | 改动前问题（基线） | 改动后表现 | 相关 PR |
| --- | --- | --- | --- |
| **无意义标题 & Title↔Brief 一致性** | 句首口水直接抽成 `嗯，好的` 标题；空 `sections: []` 回退为 `录音整理` 脏卡；多段合并时只取首段标题导致文题不符 | `utterance_builder.dart` + `SectionCopy.resolveConsistent` + 空 `sections` 区分 `null`/`[]`，杜绝 `嗯，好的`/`录音整理` 伪标题；Title 与 Brief/Overview 严格同源 | #167, #169 |
| **Always On 归类与视频外放隔离** | 短视频外放被提示词强行并入工作卡；同批相邻段落偶发嵌套 5 秒碎片卡 | `AudioSourceClassifier` + 标量声纹特征隔离 `media` 与 `conversation` 并标「疑似视频/媒体」；段内小间隙吸收与互斥分段保护消除嵌套碎片 | #167, #170 |
| **断开防丢录与会话边界** | 录音中点「断开连接」无条件停录，丢掉支持板载离线录音设备的后续数据；仅靠 `sessionId` 判断会导致断连换号误切分 | 支持板载存储设备弹出「保持录音并断开 / 停止录音并断开 / 取消」；仅显式停录打 `explicitSessionEnd` 隔离跨会话，断连重连继续语义缝合 | #171 |
| **随用随开首屏结论与原始证据回溯** | 详情页只展示段内概览、缺少结构化结论要点；单分片局部卡音频时长/seek 与分段区间错位 | 复用既有清洗轮次输出 1~3 条有据可查的 `conclusions` + 结论优先 `brief`；`DetailPage` 顶部展示可收起的「主题与结论」卡（空/静音/低价值严格隐藏）；单分片音频裁剪与 seek 对齐 | #170, 本轮 PR #2 |

## 3. 自动化验证结果

- `cd app && flutter analyze`：0 issues
- `cd app && flutter test`：全量通过（含 `title_split_and_media_tagging_test.dart`、`disconnect_and_session_boundary_test.dart`、`timeline_v1_replay_acceptance_test.dart`、`detail_real_data_test.dart` 等）

## 4. 真机人工最终签收清单（待真机执行 2 组场景即可勾完 01）

1. **Always On 真机回放**：在设置 → 存量清洗与验证中对 `2026-12-02`（或最近全天数据）执行一次按日重洗，确认无「嗯，好的」/「录音整理」脏卡、视频外放隔离合理、点击原始数据回放与秒数定位准确。
2. **随用随开 + 断开防丢录真机实测**：
   - 使用录音卡 V2 或点一机 V1 开始录音，点击状态弹层「断开连接」确认出现三态提示，选择「保持录音并断开」后继续说话，重连后确认离线片段完整同步；
   - 正常停录结束一场沟通，确认首屏卡片与详情页「主题与结论」直接可读懂核心结论与待办，且不与下一场独立录音粘连。
