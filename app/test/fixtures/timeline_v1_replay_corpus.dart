/// Issue #165「01｜时间轴」可重复回放真实样本夹具（脱敏，取材自办公室全天录音与随用随开会议典型模式）。
///
/// 覆盖三类核心验收场景：
/// - Sample A (`alwaysOnFullDaySample`): Always On 全天录音片段（含静音幻觉/`嗯，好的` 反例、跨分片同主题、多人对话、短视频外放干扰、话题切换）；
/// - Sample B (`onDemandMeetingSample`): 随用随开显式起停会议录音（带明确结论/待办及显式 `explicitSessionEnd` 会话边界）；
/// - Sample C (`bleReconnectContinuousSample`): 蓝牙意外断连重连产生新 `sessionId` 但无显式停录的连续对话样本。
library;

import 'package:recording_card/core/models/recording.dart';

class TimelineV1ReplayCorpus {
  const TimelineV1ReplayCorpus._();

  /// Sample A：Always On 全天连续录音代表样本（4 个物理切片）。
  static List<RecordingFile> alwaysOnFullDaySample({required int dayBaseMs}) {
    // 09:50:00 切片 0：片头静音 ASR 幻觉 + RPA/Computer Use 方案探讨前半段
    final s0Start = dayBaseMs;
    // 09:55:00 切片 1：同主题续说 + 确认最终架构决策
    final s1Start = dayBaseMs + 5 * 60 * 1000;
    // 10:02:00 切片 2：短暂刷到 35 秒科普短视频外放（必须与工作讨论硬隔离）
    final s2Start = dayBaseMs + 12 * 60 * 1000;
    // 10:04:00 切片 3：切回工作讨论另一个独立话题（3D 公寓电梯预加载）+ 末尾「嗯，好的」
    final s3Start = dayBaseMs + 14 * 60 * 1000;

    return [
      RecordingFile(
        deviceName: 'AO_SAMPLE_01.APM',
        session: 'SES_AO_01',
        seq: 1,
        startAtMs: s0Start,
        apmPath: '',
        createdAtMs: s0Start,
        durationMs: 300000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: 'ao_01', index: 0, startMs: 0, endMs: 300000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'ao_u0',
            sliceId: 'ao_01',
            startMs: 1000,
            endMs: 2500,
            text: '그.',
            speakerLabel: '未区分',
          ),
          RawUtterance(
            id: 'ao_u1',
            sliceId: 'ao_01',
            startMs: 3000,
            endMs: 4200,
            text: 'Yeah.',
            speakerLabel: '未区分',
          ),
          RawUtterance(
            id: 'ao_u2',
            sliceId: 'ao_01',
            startMs: 6000,
            endMs: 9000,
            text: '嗯，好的。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.90,
          ),
          RawUtterance(
            id: 'ao_u3',
            sliceId: 'ao_01',
            startMs: 12000,
            endMs: 48000,
            text: '纯 RPA 遇到页面按钮改版就会失效，但纯 AI 执行成本太高，所以我们要用 Computer Use 做老师先跑通流程。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.92,
          ),
          RawUtterance(
            id: 'ao_u4',
            sliceId: 'ao_01',
            startMs: 50000,
            endMs: 82000,
            text: '对，跑通之后把规则沉淀成 RPA 脚手架日常执行，成本能压到原来的四分之一左右。',
            speakerLabel: '说话人 2',
            spkConfidence: 0.89,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-ao-1',
            sessionId: 'SES_AO_01',
            index: 0,
            startAtMs: s0Start,
            endAtMs: s0Start + 300000,
            title: '嗯，好的',
            brief: '嗯，好的',
            status: SegmentStatus.closed,
            sliceIds: const ['ao_01'],
          ),
        ],
      ),
      RecordingFile(
        deviceName: 'AO_SAMPLE_02.APM',
        session: 'SES_AO_01',
        seq: 2,
        startAtMs: s1Start,
        apmPath: '',
        createdAtMs: s1Start,
        durationMs: 180000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: 'ao_02', index: 0, startMs: 0, endMs: 180000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'ao_u5',
            sliceId: 'ao_02',
            startMs: 3000,
            endMs: 36000,
            text: '如果后续网站改版导致 RPA 报错，再由 Agent 自动介入兜底重学，中间沙箱负责同机多进程隔离。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.91,
          ),
          RawUtterance(
            id: 'ao_u6',
            sliceId: 'ao_02',
            startMs: 39000,
            endMs: 65000,
            text: '那就先按这套双模型方案出第一版技术验证原型，周五前确认成本边界。',
            speakerLabel: '说话人 2',
            spkConfidence: 0.88,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-ao-2',
            sessionId: 'SES_AO_01',
            index: 0,
            startAtMs: s1Start,
            endAtMs: s1Start + 180000,
            title: '实时切片 #2',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['ao_02'],
          ),
        ],
      ),
      RecordingFile(
        deviceName: 'AO_SAMPLE_03.APM',
        session: 'SES_AO_01',
        seq: 3,
        startAtMs: s2Start,
        apmPath: '',
        createdAtMs: s2Start,
        durationMs: 45000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: 'ao_03', index: 0, startMs: 0, endMs: 45000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'ao_u7',
            sliceId: 'ao_03',
            startMs: 1000,
            endMs: 22000,
            text: '没想到有人直接把整套桌面工具打包成单文件，速度整整快了 10 倍，看完我的解读记得点赞收藏。',
            speakerLabel: '说话人 3',
            spkConfidence: 0.72,
          ),
          RawUtterance(
            id: 'ao_u8',
            sliceId: 'ao_03',
            startMs: 23000,
            endMs: 40000,
            text: '点击下方小黄车了解更多细节，关注我下期见。',
            speakerLabel: '说话人 3',
            spkConfidence: 0.70,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-ao-3',
            sessionId: 'SES_AO_01',
            index: 0,
            startAtMs: s2Start,
            endAtMs: s2Start + 45000,
            title: '实时切片 #3',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['ao_03'],
          ),
        ],
      ),
      RecordingFile(
        deviceName: 'AO_SAMPLE_04.APM',
        session: 'SES_AO_01',
        seq: 4,
        startAtMs: s3Start,
        apmPath: '',
        createdAtMs: s3Start,
        durationMs: 120000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: 'ao_04', index: 0, startMs: 0, endMs: 120000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'ao_u9',
            sliceId: 'ao_04',
            startMs: 2000,
            endMs: 36000,
            text: '另外 3D 公寓的电梯逻辑要改一下，升降过程中非目标楼层不用把门模型全加载，只渲染楼板和天花板就行。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.91,
          ),
          RawUtterance(
            id: 'ao_u10',
            sliceId: 'ao_04',
            startMs: 38000,
            endMs: 65000,
            text: '好的，楼层切换时提前预加载目标层，并把摄像头遮挡墙体做成半透明。',
            speakerLabel: '说话人 2',
            spkConfidence: 0.89,
          ),
          RawUtterance(
            id: 'ao_u11',
            sliceId: 'ao_04',
            startMs: 68000,
            endMs: 70000,
            text: '嗯，好的。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.90,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-ao-4',
            sessionId: 'SES_AO_01',
            index: 0,
            startAtMs: s3Start,
            endAtMs: s3Start + 120000,
            title: '嗯，好的',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['ao_04'],
          ),
        ],
      ),
    ];
  }

  /// Sample B：随用随开显式起停会议录音（`explicitSessionEnd: true`），随后隔 10 秒另开一段独立口述备忘。
  static List<RecordingFile> onDemandMeetingSample({required int dayBaseMs}) {
    final mStart = dayBaseMs;
    final nextStart = dayBaseMs + 190 * 1000;
    return [
      RecordingFile(
        deviceName: 'MEET_DEMO_01.WAV',
        session: 'SES_MEET_01',
        seq: 1,
        startAtMs: mStart,
        apmPath: '',
        createdAtMs: mStart,
        durationMs: 180000,
        stage: RecordingStage.ready,
        explicitSessionEnd: true,
        slices: const [
          AudioSlice(id: 'm_01', index: 0, startMs: 0, endMs: 180000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'm_u0',
            sliceId: 'm_01',
            startMs: 2000,
            endMs: 38000,
            text: '客户希望下周开始试用三代硬件配合 Recording Card，重点关注随用随开会议后能不能直接拿到重点结论和待办。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.93,
          ),
          RawUtterance(
            id: 'm_u1',
            sliceId: 'm_01',
            startMs: 42000,
            endMs: 85000,
            text: '那我们定一下：周三前把专业会议纪要 App 的输出格式定稿，周四安排第一批三位试用客户真机交付。',
            speakerLabel: '说话人 2',
            spkConfidence: 0.90,
          ),
          RawUtterance(
            id: 'm_u2',
            sliceId: 'm_01',
            startMs: 90000,
            endMs: 120000,
            text: '同意，点一机 V1 与录音卡 V2 的差异边界文档也同步更新给销售同学。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.92,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-meet-1',
            sessionId: 'SES_MEET_01',
            index: 0,
            startAtMs: mStart,
            endAtMs: mStart + 180000,
            title: '客户试用与交付沟通',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['m_01'],
            explicitSessionEnd: true,
          ),
        ],
      ),
      RecordingFile(
        deviceName: 'SOLO_NOTE_02.WAV',
        session: 'SES_SOLO_02',
        seq: 1,
        startAtMs: nextStart,
        apmPath: '',
        createdAtMs: nextStart,
        durationMs: 45000,
        stage: RecordingStage.ready,
        explicitSessionEnd: true,
        slices: const [
          AudioSlice(id: 's_01', index: 0, startMs: 0, endMs: 45000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 's_u0',
            sliceId: 's_01',
            startMs: 1000,
            endMs: 30000,
            text: '顺便提醒自己明天上午去核对仓库库存包装盒数量。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.92,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-solo-2',
            sessionId: 'SES_SOLO_02',
            index: 0,
            startAtMs: nextStart,
            endAtMs: nextStart + 45000,
            title: '仓库库存包装盒核对提醒',
            brief: '提醒明天上午核对仓库库存包装盒数量。',
            status: SegmentStatus.closed,
            sliceIds: const ['s_01'],
            explicitSessionEnd: true,
          ),
        ],
      ),
    ];
  }

  /// Sample C：蓝牙意外断连重连产生不同 `sessionId`（无 `explicitSessionEnd`），语义连续。
  static List<RecordingFile> bleReconnectContinuousSample({
    required int dayBaseMs,
  }) {
    final p1Start = dayBaseMs;
    final p2Start = dayBaseMs + 72 * 1000; // 前段 60s + 断连重连空档 12s
    return [
      RecordingFile(
        deviceName: 'LIVE_DROP_01.WAV',
        session: 'SES_BLE_DROP_A',
        seq: 1,
        startAtMs: p1Start,
        apmPath: '',
        createdAtMs: p1Start,
        durationMs: 60000,
        stage: RecordingStage.ready,
        explicitSessionEnd: false,
        slices: const [
          AudioSlice(id: 'dr_01', index: 0, startMs: 0, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'dr_u0',
            sliceId: 'dr_01',
            startMs: 2000,
            endMs: 55000,
            text: '关于三代硬件报价，先按存量库存清理定价，不含复杂订阅捆绑。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.91,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-drop-1',
            sessionId: 'SES_BLE_DROP_A',
            index: 0,
            startAtMs: p1Start,
            endAtMs: p1Start + 60000,
            title: '三代硬件库存报价策略',
            brief: '明确按库存清理定价，不捆绑复杂订阅。',
            status: SegmentStatus.closed,
            sliceIds: const ['dr_01'],
            explicitSessionEnd: false,
          ),
        ],
      ),
      RecordingFile(
        deviceName: 'LIVE_DROP_02.WAV',
        session: 'SES_BLE_DROP_B',
        seq: 1,
        startAtMs: p2Start,
        apmPath: '',
        createdAtMs: p2Start,
        durationMs: 60000,
        stage: RecordingStage.ready,
        explicitSessionEnd: true,
        slices: const [
          AudioSlice(id: 'dr_02', index: 0, startMs: 0, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'dr_u1',
            sliceId: 'dr_02',
            startMs: 2000,
            endMs: 50000,
            text: '售后方面先给首轮十家潜在客户准备标准退换与固件升级说明。',
            speakerLabel: '说话人 1',
            spkConfidence: 0.91,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-drop-2',
            sessionId: 'SES_BLE_DROP_B',
            index: 0,
            startAtMs: p2Start,
            endAtMs: p2Start + 60000,
            title: '首轮客户售后与升级说明',
            brief: '为首轮十家潜在客户准备标准退换与升级说明。',
            status: SegmentStatus.closed,
            sliceIds: const ['dr_02'],
            explicitSessionEnd: true,
          ),
        ],
      ),
    ];
  }
}
