import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/voiceprint_library_store.dart';
import 'package:recording_card/pages/detail_page.dart';
import 'package:recording_card/pages/timeline_page.dart';
import 'package:recording_card/services/analysis/chat_completion.dart';
import 'package:recording_card/services/analysis/staged_summary.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:recording_card/services/recordings/segment_projection.dart';
import 'package:recording_card/services/recordings/speaker_profile_store.dart';
import 'package:recording_card/services/schedule/organize_pass_service.dart';
import 'package:recording_card/services/segment/audio_source_classifier.dart';
import 'package:recording_card/services/segment/fast_topic_segment_agent.dart';
import 'package:recording_card/services/segment/record_value_classifier.dart';
import 'package:recording_card/services/segment/rolling_clean_segment_service.dart';
import 'package:recording_card/services/segment/section_copy.dart';
import 'package:recording_card/services/transcribe/utterance_builder.dart';
import 'package:recording_card/widgets/store_scope.dart';

import 'support/test_transitions.dart';

class _CapturingChat implements ChatCompletion {
  _CapturingChat(this.responder);

  final String Function(
    int callIndex,
    Map<String, dynamic> userJson,
    String systemPrompt,
  )
  responder;

  final List<({String model, Map<String, dynamic> userJson, String system})>
  calls = [];

  @override
  Future<String> complete(
    List<ChatMessage> messages, {
    required String model,
    double temperature = 0.1,
    int maxTokens = 2048,
  }) async {
    final idx = calls.length;
    final system = messages.first.content;
    final decoded = jsonDecode(messages.last.content) as Map<String, dynamic>;
    calls.add((model: model, userJson: decoded, system: system));
    return responder(idx, decoded, system);
  }
}

void main() {
  group('无意义标题拦截与 Title ↔ Description 一致性', () {
    test('句首口水「嗯，好的」不得成为标题，需跳过口水提取实质主题', () {
      expect(isMeaninglessTitle('嗯，好的'), isTrue);
      expect(isMeaninglessTitle('Yeah. Okay.'), isTrue);
      expect(isMeaninglessTitle('그.'), isTrue);
      expect(isMeaninglessTitle('好的，可以'), isTrue);
      expect(isMeaninglessTitle('项目排期确认'), isFalse);

      expect(buildReadableFallbackTitle('嗯，好的'), '简短语音');
      expect(buildReadableFallbackTitle('Yeah. Okay. I. 그.'), '简短语音');
      expect(
        buildReadableFallbackTitle('嗯，好的。我们下午三点开会确认发版排期。'),
        '我们下午三点开会确认发版排期',
      );
    });

    test('SectionCopy.resolveConsistent：模型返回「嗯，好的」标题时用摘要修复，保证标题与描述一致', () {
      final fixed = SectionCopy.resolveConsistent(
        title: '嗯，好的',
        brief: '确认周三前完成接口联调与压测环境搭建。',
        overview: '',
        summary: '',
        bodySeedText: '嗯，好的，周三前把联调环境搭好。',
      );
      expect(fixed.title, isNot('嗯，好的'));
      expect(fixed.title, contains('确认周三前完成接口联调'));
      expect(fixed.brief, '确认周三前完成接口联调与压测环境搭建。');
      expect(fixed.summary, fixed.brief);
    });

    test('StagedSummaryCoordinator：拦截「嗯，好的」标题并使用实质内容对齐', () async {
      final coordinator = StagedSummaryCoordinator(
        summarizer: CloudEventSummarizer(
          chat: _CapturingChat(
            (_, _, _) => jsonEncode({
              'title': '嗯，好的',
              'overview': '讨论今天下午三点对齐客户发版排期并确认验收清单。',
            }),
          ),
          model: 'qwen-plus',
        ),
      );
      await coordinator.add(
        const SummarySegmentInput(
          id: 's1',
          startMs: 0,
          endMs: 10000,
          cleanText: '嗯，好的，今天下午三点对齐客户发版排期。',
          speaker: '说话人 1',
        ),
      );
      final res = await coordinator.flush();
      expect(res.finalized, isNotNull);
      expect(res.finalized!.title, isNot('嗯，好的'));
      expect(res.finalized!.title, contains('讨论今天下午三点对齐客户发版'));
    });

    test('OrganizePassService：多段合并缺省 title 时不复用首段标题，按合并摘要统一重算', () async {
      final service = OrganizePassService(
        chat: _CapturingChat(
          (_, _, _) => jsonEncode({
            'sections': [
              {
                'title': '',
                'brief': '完成网站版权备案收尾并讨论 RPA 与 Computer Use 降本方案。',
                'overview': '先确认网站备案注销进度，随后深入讨论用大模型结合 RPA 降低运行成本四分之三。',
                'sourceIndexes': [0, 1],
                'paragraphs': [
                  {'speaker': '说话人 1', 'text': '网站版权修改和备案注销进度今天确认好。'},
                  {'speaker': '说话人 1', 'text': '核心方案是 Computer Use 当老师输出 RPA 规则。'},
                ],
              },
            ],
          }),
        ),
        modelResolver: () => 'qwen-plus',
        ready: () => true,
      );

      final out = await service.merge(
        prompt: '',
        sections: const [
          OrganizedSection(
            anchorId: 'a1',
            title: '网站版权修改',
            brief: '确认网站版权与备案进度。',
            overview: '确认网站版权与备案进度。',
            startAtMs: 1000,
            endAtMs: 20000,
            paragraphs: [
              OrganizedParagraph(
                speaker: '说话人 1',
                text: '网站版权修改和备案注销进度今天确认好。',
                startAtMs: 1000,
                endAtMs: 20000,
              ),
            ],
          ),
          OrganizedSection(
            anchorId: 'a1',
            title: 'RPA 方案架构',
            brief: '讨论 RPA 与沙箱降本。',
            overview: '讨论 RPA 与沙箱降本。',
            startAtMs: 25000,
            endAtMs: 60000,
            paragraphs: [
              OrganizedParagraph(
                speaker: '说话人 1',
                text: '核心方案是 Computer Use 当老师输出 RPA 规则。',
                startAtMs: 25000,
                endAtMs: 60000,
              ),
            ],
          ),
        ],
      );
      expect(out.ok, isTrue);
      expect(out.sections, hasLength(1));
      expect(out.sections.single.title, isNot('网站版权修改'));
      expect(out.sections.single.title, contains('完成网站版权备案收尾'));
    });

    test('SegmentProjection：多片声学合并时跳过「嗯，好的」脏标题并对齐正文摘要', () {
      final now = DateTime.now()
          .subtract(const Duration(hours: 1))
          .millisecondsSinceEpoch;
      final f1 = RecordingFile(
        deviceName: 'S1.WAV',
        session: 'SES_M',
        seq: 1,
        startAtMs: now,
        apmPath: '/tmp/s1.wav',
        createdAtMs: now,
        durationMs: 10000,
        stage: RecordingStage.ready,
        utterances: const [
          RawUtterance(
            id: 'u1',
            sliceId: '01',
            startMs: 0,
            endMs: 4000,
            text: '嗯，好的。',
            speakerLabel: '说话人 1',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-m1',
            sessionId: 'SES_M',
            index: 0,
            startAtMs: now,
            endAtMs: now + 10000,
            title: '嗯，好的',
            brief: '嗯，好的',
            longText: '嗯，好的',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );
      final f2 = RecordingFile(
        deviceName: 'S2.WAV',
        session: 'SES_M',
        seq: 2,
        startAtMs: now + 15000,
        apmPath: '/tmp/s2.wav',
        createdAtMs: now + 15000,
        durationMs: 30000,
        stage: RecordingStage.ready,
        utterances: const [
          RawUtterance(
            id: 'u2',
            sliceId: '02',
            startMs: 0,
            endMs: 20000,
            text: '我们需要把微信版权和 ICP 注销进度今天发给法务。',
            speakerLabel: '说话人 1',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-m2',
            sessionId: 'SES_M',
            index: 1,
            startAtMs: now + 15000,
            endAtMs: now + 45000,
            title: '',
            brief: '同步微信版权和 ICP 注销进度并发送给法务。',
            longText: '确认今天将微信版权与 ICP 注销进度同步法务。',
            status: SegmentStatus.closed,
            sliceIds: const ['02'],
          ),
        ],
      );

      final proj = SegmentProjection.build([f1, f2]);
      expect(proj.events, hasLength(1));
      final ev = proj.events.single;
      expect(ev.title, isNot('嗯，好的'));
      expect(ev.title, contains('同步微信版权'));
      expect(ev.brief, '同步微信版权和 ICP 注销进度并发送给法务。');
    });

    test('RollingCleanSegmentService：漏覆盖实质句独立成卡不污染既有卡片，续批「嗯，好的」标题自动重对齐', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-uncov-align-');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: store.root);
      final cfg = AgentConfigStore(store: InMemoryStore());
      await cfg.load();
      await cfg.setCleanCycleMinutes(1);

      final start = DateTime.now()
          .subtract(const Duration(minutes: 25))
          .millisecondsSinceEpoch;
      final file = RecordingFile(
        deviceName: 'UNCOV.APM',
        session: 'SES_U',
        seq: 1,
        startAtMs: start,
        apmPath: '${tmp.path}/u.apm',
        createdAtMs: start,
        durationMs: 120000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 120000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'u0',
            sliceId: '01',
            startMs: 1000,
            endMs: 25000,
            text: '今天先把服务器部署脚本和 Nginx 证书配置梳理清楚。',
            speakerLabel: '说话人 1',
          ),
          RawUtterance(
            id: 'u1',
            sliceId: '01',
            startMs: 35000,
            endMs: 55000,
            text: '顺便把 TestFlight 内测分组权限也核对一下，发给设计师。',
            speakerLabel: '说话人 1',
          ),
          RawUtterance(
            id: 'u2',
            sliceId: '01',
            startMs: 70000,
            endMs: 95000,
            text: '刚才补充的证书告警规则已经验证通过了。',
            speakerLabel: '说话人 1',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-u-0',
            sessionId: 'SES_U',
            index: 0,
            startAtMs: start,
            endAtMs: start + 120000,
            title: '实时切片 #1',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      final chat = _CapturingChat((idx, _, _) {
        if (idx == 0) {
          // 刻意只覆盖 u0，漏掉实质句 u1
          return jsonEncode({
            'sections': [
              {
                'continuesPrevious': false,
                'title': '服务器部署脚本与证书配置',
                'brief': '梳理服务器部署脚本与 Nginx 证书配置。',
                'paragraphs': [
                  {
                    'uStart': 0,
                    'uEnd': 0,
                    'speaker': '说话人 1',
                    'text': '今天先把服务器部署脚本和 Nginx 证书配置梳理清楚。',
                  },
                ],
              },
            ],
          });
        }
        // 第二批 continuesPrevious=true 但模型返回无意义标题「嗯，好的」
        return jsonEncode({
          'sections': [
            {
              'continuesPrevious': true,
              'title': '嗯，好的',
              'brief': '补充验证证书告警规则并确认通知设计师核对 TestFlight 分组。',
              'paragraphs': [
                {
                  'uStart': 0,
                  'uEnd': 0,
                  'speaker': '说话人 1',
                  'text': '刚才补充的证书告警规则已经验证通过了。',
                },
              ],
            },
          ],
        });
      });

      final cleaner = RollingCleanSegmentService(
        chat: chat,
        modelResolver: () => 'qwen-plus',
        ready: () => true,
        resolveRoot: store.root,
        agentConfig: cfg,
      );
      final res = await cleaner.run([file], topicStore: topicStore);
      final sections = res.state.rollingByAnchor.values.single.sections;

      // 第一批漏掉的 u1 形成独立自洽卡片（不污染首卡标题），第二批合并也不允许出现「嗯，好的」标题
      expect(sections, hasLength(2));
      expect(sections[0].title, '服务器部署脚本与证书配置');
      expect(sections[0].paragraphs.any((p) => p.text.contains('TestFlight')), isFalse);
      expect(sections[1].title, isNot('嗯，好的'));
      expect(sections[1].title, contains('补充验证证书告警规则'));
      expect(sections[1].paragraphs.any((p) => p.text.contains('TestFlight')), isTrue);
      expect(sections[1].paragraphs.any((p) => p.text.contains('证书告警规则')), isTrue);
    });
  });

  group('真实办公室语料回放：相邻话题拆分 + 标量声纹特征 + 噪音隔离', () {
    test(
      '回放 2026-12-03 与 2026-11-21 真实片段：提示词拆题/禁用合并短视频/上行标量声纹统计',
      () async {
        final tmp = await Directory.systemTemp.createTemp('rc-real-replay-');
        addTearDown(() => tmp.delete(recursive: true));
        final store = RecordingStore(
          root: tmp,
          jsonStore: JsonStore(store: InMemoryStore()),
        );
        final topicStore = TopicSegmentationStore(resolveRoot: store.root);
        final rootDir = await store.root();
        await SpeakerProfileStore(root: rootDir).save(
          const SpeakerProfileSet(
            session: 'SES_REAL',
            profiles: [
              SpeakerProfile(index: 0, centroid: [1.0, 0.0], speechMs: 30000),
              SpeakerProfile(index: 1, centroid: [0.3, 0.95], speechMs: 25000),
            ],
          ),
        );
        final vp = VoiceprintLibraryStore();
        vp.recordSelfSample(embedding: const [1.0, 0.0]);

        final baseStart = DateTime.now()
            .subtract(const Duration(minutes: 45))
            .millisecondsSinceEpoch;
        // 取自 ~/Downloads/办公室录音文件/2026-12-03.md 与 2026-11-21.md 的脱敏真实结构
        final recFile = RecordingFile(
          deviceName: 'REAL_OFFICE.APM',
          session: 'SES_REAL',
          seq: 1,
          startAtMs: baseStart,
          apmPath: '${tmp.path}/real.apm',
          createdAtMs: baseStart,
          durationMs: 12 * 60 * 1000,
          stage: RecordingStage.ready,
          slices: const [
            AudioSlice(
              id: '0001',
              index: 0,
              startMs: 0,
              endMs: 720000,
              wavPath: '',
            ),
          ],
          utterances: const [
            RawUtterance(
              id: 'u0',
              sliceId: '0001',
              startMs: 1000,
              endMs: 4000,
              text: '그.',
              speakerLabel: '未区分',
              spkConfidence: 0.15,
            ),
            RawUtterance(
              id: 'u1',
              sliceId: '0001',
              startMs: 5000,
              endMs: 25000,
              text: '帮我确认一下昨天寄出的注销备案材料，另外网站和微信下面的版权信息今天要改成咱们公司的。',
              speakerLabel: '说话人 1',
              spkConfidence: 0.91,
            ),
            RawUtterance(
              id: 'u2',
              sliceId: '0001',
              startMs: 26000,
              endMs: 32000,
              text: '嗯，好的。',
              speakerLabel: '说话人 1',
              spkConfidence: 0.80,
            ),
            RawUtterance(
              id: 'u3',
              sliceId: '0001',
              startMs: 50000,
              endMs: 95000,
              text: '我们的核心原理是用 Computer Use 当老师跑通流程再输出成 RPA 规则，加上沙箱做并行，成本能下探到原来的四分之一。',
              speakerLabel: '说话人 1',
              spkConfidence: 0.89,
            ),
            RawUtterance(
              id: 'u4',
              sliceId: '0001',
              startMs: 110000,
              endMs: 145000,
              text: '这里是DI硬件情报局，关注我，给你分享更多前沿科技。',
              speakerLabel: '说话人 2',
              spkConfidence: 0.82,
            ),
            RawUtterance(
              id: 'u5',
              sliceId: '0001',
              startMs: 500000,
              endMs: 503000,
              text: 'Yeah.',
              speakerLabel: '未区分',
              spkConfidence: 0.1,
            ),
          ],
          segments: [
            SegmentRecord(
              id: 'seg-real-0',
              sessionId: 'SES_REAL',
              index: 0,
              startAtMs: baseStart,
              endAtMs: baseStart + 12 * 60 * 1000,
              title: '实时切片 #1',
              brief: '',
              status: SegmentStatus.closed,
              sliceIds: const ['0001'],
            ),
          ],
        );

        final chat = _CapturingChat((_, _, _) {
          // 刻意漏掉首句 `그.` 和尾句 `Yeah.`，验证噪音不塞回有效卡
          return jsonEncode({
            'sections': [
              {
                'continuesPrevious': false,
                'audioSource': 'conversation',
                'title': '站点备案注销与版权修改',
                'brief': '安排跟进昨天寄出的注销备案材料，并同步修改网站与微信底部版权信息。',
                'paragraphs': [
                  {
                    'uStart': 1,
                    'uEnd': 2,
                    'speaker': '说话人 1',
                    'text': '确认昨天寄出的注销备案材料进度，今天把网站和微信下面的版权改成咱们公司的。',
                  },
                ],
              },
              {
                'continuesPrevious': false,
                'audioSource': 'conversation',
                'title': 'Computer Use 与 RPA 并行降本架构',
                'brief': '明确以 Computer Use 输出 RPA 规则并配合沙箱并行，将运行成本压至四分之一。',
                'paragraphs': [
                  {
                    'uStart': 3,
                    'uEnd': 3,
                    'speaker': '说话人 1',
                    'text': '核心原理是用 Computer Use 当老师跑通流程再输出成 RPA 规则，加上沙箱做并行，成本能下探到四分之一。',
                  },
                ],
              },
              {
                'continuesPrevious': false,
                'audioSource': 'media',
                'audioSourceReason': '频道自报与关注引导词',
                'title': '短视频：DI硬件情报局前沿分享',
                'brief': '外放科技短视频频道收尾及关注引导。',
                'paragraphs': [
                  {
                    'uStart': 4,
                    'uEnd': 4,
                    'speaker': '说话人 2',
                    'text': '这里是DI硬件情报局，关注我，给你分享更多前沿科技。',
                  },
                ],
              },
            ],
          });
        });

        final cleaner = RollingCleanSegmentService(
          chat: chat,
          modelResolver: () => 'qwen-plus',
          ready: () => true,
          resolveRoot: store.root,
          voiceprintStore: vp,
        );

        final res = await cleaner.run([recFile], topicStore: topicStore);
        expect(res.evaluatedRuns, 1);

        // 1) 验证新 Prompt 已移除旧的「把刷短视频并入工作卡」指令，并包含拆题/音源/防口水约束
        final sys = chat.calls.single.system;
        expect(sys.contains('刷个短视频、随口自言自语），只要前后仍处同一活动/工作主线，必须合并'), isFalse);
        expect(sys, contains('audioSource'));
        expect(sys, contains('情绪仅供理解'));
        expect(sys, contains('沉浸式大时段活动归拢'));
        expect(sys, contains('lowValue'));

        // 2) 验证 voiceprint context 上行了标量 speaker_stats 且绝无原始 centroid
        final payloadJson = jsonEncode(chat.calls.single.userJson);
        expect(payloadJson.contains('0.95'), isFalse);
        final vpCtx =
            chat.calls.single.userJson['speaker_voiceprint_context']
                as Map<String, dynamic>;
        final stats = vpCtx['speaker_stats'] as List;
        expect(stats, isNotEmpty);
        final selfStat = stats.cast<Map<String, dynamic>>().firstWhere(
          (m) => m['speaker'] == '说话人 1',
        );
        expect(selfStat['isUserSelf'], isTrue);
        expect(selfStat['charsPerSec'], isA<num>());

        // 3) 投影检查：拆成 3 张卡（时间轴倒序排列：最新在前），第 1 张带 media 标记，噪音句 `그.` / `Yeah.` 不污染有效段落
        final proj = SegmentProjection.build([recFile], topicState: res.state);
        expect(proj.events, hasLength(3));
        expect(proj.events[0].title, '短视频：DI硬件情报局前沿分享');
        expect(proj.events[0].isSuspectedMedia, isTrue);
        expect(proj.events[0].audioSourceReason, '频道自报与关注引导词');
        expect(proj.events[0].dialog.any((d) => d.text.contains('Yeah')), isFalse);
        expect(proj.events[1].title, 'Computer Use 与 RPA 并行降本架构');
        expect(proj.events[1].isSuspectedMedia, isFalse);
        expect(proj.events[2].title, '站点备案注销与版权修改');
        expect(proj.events[2].isSuspectedMedia, isFalse);
        expect(proj.events[2].dialog.any((d) => d.text.contains('그')), isFalse);

        // 4) 媒体卡在时间轴价值分类中不被吞进「无意义碎碎念」
        expect(
          RecordValueClassifier.isLowValueForTimeline(
            proj.events[0],
            hasActivePhotos: false,
          ),
          isFalse,
        );
      },
    );
  });

  group('声纹 + 上下文识别短视频/媒体 vs 真实对话', () {
    test('正例（真实办公室短视频/视频号/抖音转写）识别为 media，反例（口述聊视频需求）保持 conversation', () {
      // 真实正例来自 2026-11-21 / 2026-11-20 / 2026-12-04 / 2026-11-22
      final pos1 = AudioSourceClassifier.classify(
        text: '终端今天就聊到这里，这里是DI硬件情报局，关注我，给你分享更多前沿科技。',
      );
      expect(pos1.audioSource, AudioSourceKind.media);

      final pos2 = AudioSourceClassifier.classify(
        text: '澳大利亚把装酱油的小鱼做了个改造，用甘蔗渣做成。据视频介绍，自2020年以来，这个AI博主用手机把网页变成广告墙。',
      );
      expect(pos2.audioSource, AudioSourceKind.media);

      final pos3 = AudioSourceClassifier.classify(
        text: '没想到有人直接把Blender的桌布给掀了，体积压缩至1.1兆，整整小了800倍，速度快77倍，专为Agent打造。',
      );
      expect(pos3.audioSource, AudioSourceKind.media);

      final pos4 = AudioSourceClassifier.classify(
        text: '给大家介绍这款实力办公硬件AI录音卡，可实现实时语音转写并自动输出纪要。',
      );
      expect(pos4.audioSource, AudioSourceKind.media);

      // 真实反例：现场讨论“做视频/视频生成/发语音”
      final neg1 = AudioSourceClassifier.classify(
        text: '我现在想做一个视频演示，希望你能帮我按照刚才的文件来出一个。',
      );
      expect(neg1.audioSource, AudioSourceKind.conversation);

      final neg2 = AudioSourceClassifier.classify(
        text: '明白了，老师，我再有一个问题，我想问一下开放订阅里边还有视频生成和音频生成配置。',
      );
      expect(neg2.audioSource, AudioSourceKind.conversation);

      final neg3 = AudioSourceClassifier.classify(
        text: '我说明白了吗？我可以，我用语音转文本给你发吧。',
      );
      expect(neg3.audioSource, AudioSourceKind.conversation);
    });

    test('跨批与中长轮隔离保护：即使模型误设 continuesPrevious=true 也不把 media 与 conversation 合并', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-media-iso-');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: store.root);
      final cfg = AgentConfigStore(store: InMemoryStore());
      await cfg.load();
      await cfg.setCleanCycleMinutes(1);

      final start = DateTime.now()
          .subtract(const Duration(minutes: 30))
          .millisecondsSinceEpoch;
      final file = RecordingFile(
        deviceName: 'ISO.APM',
        session: 'SES_ISO',
        seq: 1,
        startAtMs: start,
        apmPath: '${tmp.path}/iso.apm',
        createdAtMs: start,
        durationMs: 120 * 1000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 120000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'u0',
            sliceId: '01',
            startMs: 1000,
            endMs: 25000,
            text: '先把客户端登录报错的日志抓出来排查一下。',
            speakerLabel: '说话人 1',
          ),
          RawUtterance(
            id: 'u1',
            sliceId: '01',
            startMs: 40000,
            endMs: 60000,
            text: '看看错误码和超时配置是不是不一致。',
            speakerLabel: '说话人 1',
          ),
          RawUtterance(
            id: 'u2',
            sliceId: '01',
            startMs: 75000,
            endMs: 105000,
            text: '这里是DI硬件情报局，关注我，给你分享更多前沿科技。',
            speakerLabel: '说话人 2',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-iso-0',
            sessionId: 'SES_ISO',
            index: 0,
            startAtMs: start,
            endAtMs: start + 120000,
            title: '实时切片 #1',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      final chat = _CapturingChat((idx, _, _) {
        if (idx == 0) {
          return jsonEncode({
            'sections': [
              {
                'continuesPrevious': false,
                'audioSource': 'conversation',
                'title': '排查客户端登录报错',
                'brief': '抓取客户端登录报错日志并进行排查。',
                'paragraphs': [
                  {
                    'uStart': 0,
                    'uEnd': 1,
                    'speaker': '说话人 1',
                    'text': '先把客户端登录报错的日志抓出来排查一下，看看错误码和超时配置是不是不一致。',
                  },
                ],
              },
            ],
          });
        }
        return jsonEncode({
          'sections': [
            {
              'continuesPrevious': true,
              'audioSource': 'media',
              'audioSourceReason': '短视频频道收尾引导',
              'title': '短视频：DI硬件情报局',
              'brief': '科技短视频频道关注引导片段。',
              'paragraphs': [
                {
                  'uStart': 0,
                  'uEnd': 0,
                  'speaker': '说话人 2',
                  'text': '这里是DI硬件情报局，关注我，给你分享更多前沿科技。',
                },
              ],
            },
          ],
        });
      });

      final cleaner = RollingCleanSegmentService(
        chat: chat,
        modelResolver: () => 'qwen-plus',
        ready: () => true,
        resolveRoot: store.root,
        agentConfig: cfg,
      );
      final res = await cleaner.run([file], topicStore: topicStore);
      final sections = res.state.rollingByAnchor.values.single.sections;
      expect(sections, hasLength(2));
      expect(sections[0].audioSource, AudioSourceKind.conversation);
      expect(sections[1].audioSource, AudioSourceKind.media);

      // OrganizePassService 中同样不可把 media 与 conversation 源段合并成一张卡
      final organizer = OrganizePassService(
        chat: _CapturingChat(
          (_, _, _) => jsonEncode({
            'sections': [
              {
                'title': '错误合并的工作与短视频',
                'brief': '被模型误合并的段。',
                'sourceIndexes': [0, 1],
              },
            ],
          }),
        ),
        modelResolver: () => 'qwen-plus',
        ready: () => true,
      );
      final org = await organizer.merge(
        prompt: '',
        sections: [
          for (final s in sections)
            OrganizedSection(
              anchorId: 'a',
              title: s.title,
              brief: s.brief,
              overview: s.overview,
              startAtMs: s.startAtMs,
              endAtMs: s.endAtMs,
              audioSource: s.audioSource,
              audioSourceReason: s.audioSourceReason,
              paragraphs: [
                for (final p in s.paragraphs)
                  OrganizedParagraph(
                    speaker: p.speaker,
                    text: p.text,
                    startAtMs: p.startAtMs,
                    endAtMs: p.endAtMs,
                  ),
              ],
            ),
        ],
      );
      expect(org.ok, isTrue);
      expect(org.sections, hasLength(2));
      expect(org.sections[0].title, '排查客户端登录报错');
      expect(org.sections[1].audioSource, AudioSourceKind.media);
    });

    testWidgets('Timeline 与 Detail 页正确展示「疑似视频/媒体」轻量化徽标（对话不展示）', (tester) async {
      final mediaEv = RecordEvent(
        id: 'ev-media-ui',
        dayOffset: 0,
        title: '短视频：Rust 重写轻量 3D 建模',
        brief: '开发者用 Rust 重写轻量 3D 建模并压缩体积至 1.1M。',
        longText: '开发者用 Rust 重写轻量 3D 建模并压缩体积至 1.1M。',
        time: '10:31',
        dur: '42秒',
        speakers: '说话人 2（推测）',
        mark: '',
        srcMap: '来源 10:31—10:32',
        dialog: const [
          TurnLine('说话人 2', '没想到有人直接把桌布给掀了，用 Rust 重写压缩至 1.1 兆。', '10:31—10:32'),
        ],
        raw: const [
          TurnLine('说话人 2', '没想到有人直接把桌布给掀了，用 Rust 重写压缩至 1.1 兆。', '10:31 · 原始转写'),
        ],
        audioSource: AudioSourceKind.media,
        audioSourceReason: '科技短视频解说句式',
      );
      final convEv = RecordEvent(
        id: 'ev-conv-ui',
        dayOffset: 0,
        title: '越南项目网络方案沟通',
        brief: '确认越南部署方案与权限隔离细节。',
        longText: '确认越南部署方案与权限隔离细节。',
        time: '10:28',
        dur: '2分10秒',
        speakers: '说话人 1（推测）',
        mark: '',
        srcMap: '来源 10:28—10:30',
        dialog: const [
          TurnLine('说话人 1', '你帮我看一下越南那边那套网络 schemes。', '10:28—10:30'),
        ],
        raw: const [
          TurnLine('说话人 1', '你帮我看一下越南那边那套网络 schemes。', '10:28 · 原始转写'),
        ],
        audioSource: AudioSourceKind.conversation,
      );

      final store = AppStore(events: [mediaEv, convEv]);
      addTearDown(store.dispose);

      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            theme: testTheme(),
            home: Scaffold(body: TimelinePage()),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('ev-source-badge-ev-media-ui')), findsOneWidget);
      expect(find.byKey(const Key('ev-source-badge-ev-conv-ui')), findsNothing);
      expect(find.text('疑似视频/媒体'), findsOneWidget);

      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            theme: testTheme(),
            home: const Scaffold(body: DetailPage(eventId: 'ev-media-ui')),
          ),
        ),
      );
      await tester.pump();

      expect(
        find.byKey(const Key('detail-source-badge-ev-media-ui')),
        findsOneWidget,
      );
      expect(find.textContaining('疑似视频/媒体外放 · 科技短视频解说句式'), findsOneWidget);
    });
  });

  group('空 sections 碎片屏蔽与按日期单独重洗', () {
    test('模型返回 {"sections": []} 跳过纯碎片批时，不造假「录音整理」普通卡片且锁定已覆盖防死循环', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-empty-sec-');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: store.root);
      final start = DateTime(2026, 12, 2, 15, 25).millisecondsSinceEpoch;
      final file = RecordingFile(
        deviceName: 'FRAG.WAV',
        session: 'SES_FRAG',
        seq: 1,
        startAtMs: start,
        apmPath: '${tmp.path}/frag.apm',
        createdAtMs: start,
        durationMs: 60000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(id: 'u0', sliceId: '01', startMs: 1000, endMs: 2500, text: '就', speakerLabel: '说话人 1'),
          RawUtterance(id: 'u1', sliceId: '01', startMs: 5000, endMs: 7000, text: '开你', speakerLabel: '说话人 1'),
          RawUtterance(id: 'u2', sliceId: '01', startMs: 9000, endMs: 12000, text: '嗯 是 五', speakerLabel: '说话人 1'),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-frag-0',
            sessionId: 'SES_FRAG',
            index: 0,
            startAtMs: start,
            endAtMs: start + 60000,
            title: '实时切片 #1',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      final chat = _CapturingChat((_, _, _) => jsonEncode({'sections': []}));
      final cleaner = RollingCleanSegmentService(
        chat: chat,
        modelResolver: () => 'qwen-plus',
        ready: () => true,
        resolveRoot: store.root,
      );

      final res1 = await cleaner.run([file], topicStore: topicStore);
      expect(chat.calls, hasLength(1));
      final run = res1.state.rollingByAnchor['seg-frag-0'];
      expect(run, isNotNull);
      expect(run!.coveredUtteranceIds, hasLength(3));
      expect(run.sections.single.lowValue, isTrue);
      expect(run.sections.single.title, isNot('录音整理'));

      // 投影后应被判定为低价值碎碎念，绝不以普通「录音整理」卡现身
      final proj = SegmentProjection.build([file], topicState: res1.state);
      expect(
        RecordValueClassifier.isLowValueForTimeline(
          proj.events.single,
          hasActivePhotos: false,
        ),
        isTrue,
      );

      // 再次触发不应重复调用模型（已幂等锁定）
      await cleaner.run([file], topicStore: topicStore);
      expect(chat.calls, hasLength(1));
    });

    test('JSON 解析失败回退 _localFallbackSection 时，<=6 字碎片自动标为 lowValue=true', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-bad-json-');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: store.root);
      final start = DateTime(2026, 12, 2, 16, 15).millisecondsSinceEpoch;
      final file = RecordingFile(
        deviceName: 'BADJSON.WAV',
        session: 'SES_BJ',
        seq: 1,
        startAtMs: start,
        apmPath: '${tmp.path}/bj.apm',
        createdAtMs: start,
        durationMs: 30000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 30000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(id: 'u0', sliceId: '01', startMs: 1000, endMs: 3000, text: '以吗可', speakerLabel: '说话人 1'),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-bj-0',
            sessionId: 'SES_BJ',
            index: 0,
            startAtMs: start,
            endAtMs: start + 30000,
            title: '实时切片 #1',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      final cleaner = RollingCleanSegmentService(
        chat: _CapturingChat((_, _, _) => 'NOT_JSON'),
        modelResolver: () => 'qwen-plus',
        ready: () => true,
        resolveRoot: store.root,
      );
      final res = await cleaner.run([file], topicStore: topicStore);
      final sec = res.state.rollingByAnchor['seg-bj-0']!.sections.single;
      expect(sec.lowValue, isTrue);
    });

    test('targetDay 仅清理并重跑指定日期（2026-12-02），其余日期既有清洗结果完整保留不动', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-day-reclean-');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: store.root);

      final dec1Start = DateTime(2026, 12, 1, 10, 0).millisecondsSinceEpoch;
      final dec2Start = DateTime(2026, 12, 2, 14, 0).millisecondsSinceEpoch;

      final dec1File = RecordingFile(
        deviceName: 'DEC1.WAV',
        session: 'SES_D1',
        seq: 1,
        startAtMs: dec1Start,
        apmPath: '${tmp.path}/d1.apm',
        createdAtMs: dec1Start,
        durationMs: 60000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(id: 'u1', sliceId: '01', startMs: 1000, endMs: 20000, text: '12月1日的原始讨论保留。', speakerLabel: '说话人 1'),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-dec1',
            sessionId: 'SES_D1',
            index: 0,
            startAtMs: dec1Start,
            endAtMs: dec1Start + 60000,
            title: '12月1日旧标题',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      final dec2File = RecordingFile(
        deviceName: 'DEC2.WAV',
        session: 'SES_D2',
        seq: 1,
        startAtMs: dec2Start,
        apmPath: '${tmp.path}/d2.apm',
        createdAtMs: dec2Start,
        durationMs: 60000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(id: 'u2', sliceId: '01', startMs: 1000, endMs: 25000, text: '12月2日需要按新规则重新拆分的业务会议内容。', speakerLabel: '说话人 1'),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-dec2',
            sessionId: 'SES_D2',
            index: 0,
            startAtMs: dec2Start,
            endAtMs: dec2Start + 60000,
            title: '录音整理',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      // 预置两天已有的清洗状态
      await topicStore.save(
        TopicSegmentationState(
          watermarkEndAtMs: dec2Start + 60000,
          lockedRunKeys: const {'seg-dec1', 'seg-dec2'},
          rollingByAnchor: {
            'seg-dec1': TopicRunSegmentation(
              runKey: 'seg-dec1',
              startAtMs: dec1Start,
              endAtMs: dec1Start + 60000,
              evaluatedAtMs: dec1Start + 70000,
              coveredUtteranceEndMs: dec1Start + 20000,
              coveredUtteranceIds: {'${dec1File.id}::u1'},
              sections: const [
                TopicSectionOverride(
                  title: '12月1日已定稿标题',
                  brief: '12月1日摘要必须原样保留。',
                  startTurnIndex: 0,
                  endTurnIndex: 0,
                ),
              ],
            ),
            'seg-dec2': TopicRunSegmentation(
              runKey: 'seg-dec2',
              startAtMs: dec2Start,
              endAtMs: dec2Start + 60000,
              evaluatedAtMs: dec2Start + 70000,
              coveredUtteranceEndMs: dec2Start + 25000,
              coveredUtteranceIds: {'${dec2File.id}::u2'},
              sections: const [
                TopicSectionOverride(
                  title: '录音整理',
                  brief: '旧碎片',
                  startTurnIndex: 0,
                  endTurnIndex: 0,
                ),
              ],
            ),
          },
        ),
      );

      final chat = _CapturingChat(
        (_, _, _) => jsonEncode({
          'sections': [
            {
              'continuesPrevious': false,
              'audioSource': 'conversation',
              'title': '12月2日新逻辑拆分会议',
              'brief': '按新提示词与防口水规则重新整理 12月2日业务会议内容。',
              'paragraphs': [
                {
                  'uStart': 0,
                  'uEnd': 0,
                  'speaker': '说话人 1',
                  'text': '12月2日需要按新规则重新拆分的业务会议内容。',
                },
              ],
            },
          ],
        }),
      );
      final cleaner = RollingCleanSegmentService(
        chat: chat,
        modelResolver: () => 'qwen-plus',
        ready: () => true,
        resolveRoot: store.root,
      );

      final res = await cleaner.run(
        [dec1File, dec2File],
        topicStore: topicStore,
        targetDay: DateTime(2026, 12, 2),
      );

      expect(res.evaluatedRuns, 1);
      expect(chat.calls, hasLength(1));
      // 验证只重洗了 12-02，12-01 原封不动
      expect(
        res.state.rollingByAnchor['seg-dec1']?.sections.single.title,
        '12月1日已定稿标题',
      );
      expect(
        res.state.rollingByAnchor['seg-dec2']?.sections.single.title,
        '12月2日新逻辑拆分会议',
      );
      expect(res.state.lockedRunKeys.contains('seg-dec2'), isFalse);
      expect(res.state.lockedRunKeys.contains('seg-dec1'), isTrue);
    });

    test('RollingCleanSegmentService：内部跳过4句吸收不拆嵌套5秒卡、<=8字漏句不强造卡、跨section不串并', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-nested-gap-');
      addTearDown(() => tmp.delete(recursive: true));
      final store = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: store.root);
      final cfg = AgentConfigStore(store: InMemoryStore());
      await cfg.load();
      await cfg.setCleanCycleMinutes(1);

      final start = DateTime.now()
          .subtract(const Duration(minutes: 30))
          .millisecondsSinceEpoch;
      final file = RecordingFile(
        deviceName: 'NESTED.APM',
        session: 'SES_NESTED',
        seq: 1,
        startAtMs: start,
        apmPath: '${tmp.path}/n.apm',
        createdAtMs: start,
        durationMs: 120000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '01', index: 0, startMs: 0, endMs: 120000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: 'u0',
            sliceId: '01',
            startMs: 1000,
            endMs: 10000,
            text: '首先我们先确定客户交付标准和业务单元测算方式。',
            speakerLabel: '说话人 1',
          ),
          // 模拟模型跳过的中间 4 句（总长 ~5.5 秒），其实就在同说话人大卡中
          RawUtterance(
            id: 'u1',
            sliceId: '01',
            startMs: 10500,
            endMs: 11200,
            text: '咱',
            speakerLabel: '未区分',
          ),
          RawUtterance(
            id: 'u2',
            sliceId: '01',
            startMs: 11500,
            endMs: 14000,
            text: '俩就不可能开始有交易你也不',
            speakerLabel: '说话人 1',
          ),
          RawUtterance(
            id: 'u3',
            sliceId: '01',
            startMs: 14200,
            endMs: 15000,
            text: '会感觉到就',
            speakerLabel: '说话人 1',
          ),
          RawUtterance(
            id: 'u4',
            sliceId: '01',
            startMs: 15200,
            endMs: 16000,
            text: '是你',
            speakerLabel: '未区分',
          ),
          RawUtterance(
            id: 'u5',
            sliceId: '01',
            startMs: 16500,
            endMs: 28000,
            text: '没有试过更好用的工具，就觉得现在的还行。',
            speakerLabel: '说话人 1',
          ),
          // 另一独立 section（在两个同类说话人段落之间若不保护可能会被错误检查）
          RawUtterance(
            id: 'u6',
            sliceId: '01',
            startMs: 29000,
            endMs: 42000,
            text: '顺便切到海外 TikTok 电商选品合作这一块继续评估。',
            speakerLabel: '说话人 2',
          ),
          // u7 为同说话人紧接着在 30s 内，但中间隔了 u6 (section 1)，绝不可跨 section 合并
          RawUtterance(
            id: 'u7',
            sliceId: '01',
            startMs: 43000,
            endMs: 52000,
            text: '另外刚才补充的技术细节还要继续落实。',
            speakerLabel: '说话人 1',
          ),
          // <= 8 字的尾部碎语（即使未覆盖也不应独立成孤立卡）
          RawUtterance(
            id: 'u8',
            sliceId: '01',
            startMs: 53000,
            endMs: 53800,
            text: '以吗可',
            speakerLabel: '未区分',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-nest-0',
            sessionId: 'SES_NESTED',
            index: 0,
            startAtMs: start,
            endAtMs: start + 120000,
            title: '实时切片 #1',
            brief: '',
            status: SegmentStatus.closed,
            sliceIds: const ['01'],
          ),
        ],
      );

      final chat = _CapturingChat(
        (_, _, _) => jsonEncode({
          'sections': [
            {
              'continuesPrevious': false,
              'audioSource': 'conversation',
              'title': '业务单元测算与客户交付目标',
              'brief': '讨论先试用建立信任再展开客户交付与商业合作。',
              'paragraphs': [
                {
                  'uStart': 0,
                  'uEnd': 0,
                  'speaker': '说话人 1',
                  'text': '首先我们先确定客户交付标准和业务单元测算方式。',
                },
                {
                  'uStart': 5,
                  'uEnd': 5,
                  'speaker': '说话人 1',
                  'text': '咱俩就不可能开始有交易，你也不会感觉到是你没有试过更好用的工具。',
                },
                {
                  'uStart': 7,
                  'uEnd': 7,
                  'speaker': '说话人 1',
                  'text': '另外刚才补充的技术细节还要继续落实。',
                },
              ],
            },
            {
              'continuesPrevious': false,
              'audioSource': 'conversation',
              'title': '海外TikTok电商选品合作讨论',
              'brief': '评估海外 TikTok 电商选品与团队合作方向。',
              'paragraphs': [
                {
                  'uStart': 6,
                  'uEnd': 6,
                  'speaker': '说话人 2',
                  'text': '顺便切到海外 TikTok 电商选品合作这一块继续评估。',
                },
              ],
            },
          ],
        }),
      );
      final cleaner = RollingCleanSegmentService(
        chat: chat,
        modelResolver: () => 'qwen-plus',
        ready: () => true,
        resolveRoot: store.root,
        agentConfig: cfg,
      );
      final res = await cleaner.run([file], topicStore: topicStore);
      final sections = res.state.rollingByAnchor.values.single.sections;

      // 只有 2 张业务卡：没有 u1..u4 嵌套 5 秒卡，也没有 u8「以吗可」孤立碎片卡
      expect(sections, hasLength(2));
      expect(sections[0].title, '业务单元测算与客户交付目标');
      expect(sections[1].title, '海外TikTok电商选品合作讨论');
      // 跨 section 的 p(u5) 与 p(u7) 不得跨过 u6 错误合为一段
      expect(sections[0].paragraphs, hasLength(2));
      // u1..u4 的复合 ID 已被主卡第一段吸纳归属
      expect(
        sections[0].paragraphs.first.srcUtteranceIds,
        containsAll(['${file.id}::u1', '${file.id}::u4']),
      );
    });

    test('SegmentProjection：多小时活动组落入非首片单文件时绑定真实分片与相对坐标', () {
      final anchorStart = DateTime(2026, 12, 2, 13, 33, 20).millisecondsSinceEpoch;
      // 偏移 135 分钟后的第 24 片
      final f24Start = anchorStart + 135 * 60 * 1000;

      final f0 = RecordingFile(
        deviceName: 'watch_watch-20261202132419_0010',
        session: 'watch-20261202132419',
        seq: 10,
        startAtMs: anchorStart,
        apmPath: '/tmp/watch_0010.wav',
        wavPath: '/tmp/LIVE_WATCH_0010.WAV',
        createdAtMs: anchorStart,
        durationMs: 60000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '0000', index: 0, startMs: 0, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: '0000u0',
            sliceId: '0000',
            startMs: 2000,
            endMs: 12000,
            text: '下午一点多开始的第一段设备讨论。',
            speakerLabel: '说话人 1',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-watch-0010',
            sessionId: 'watch-20261202132419',
            index: 0,
            startAtMs: anchorStart,
            endAtMs: anchorStart + 60000,
            title: '设备初始化讨论',
            brief: '初始化',
            status: SegmentStatus.closed,
            sliceIds: const ['0000'],
          ),
        ],
      );

      final f24 = RecordingFile(
        deviceName: 'watch_watch-20261202152508_0024',
        session: 'watch-20261202152508',
        seq: 24,
        startAtMs: f24Start,
        apmPath: '/tmp/watch_0024.wav',
        wavPath: '/tmp/LIVE_WATCH_0024.WAV',
        createdAtMs: f24Start,
        durationMs: 60000,
        stage: RecordingStage.ready,
        slices: const [
          AudioSlice(id: '0000', index: 0, startMs: 0, endMs: 35000, wavPath: ''),
          AudioSlice(id: '0001', index: 1, startMs: 35000, endMs: 60000, wavPath: ''),
        ],
        utterances: const [
          RawUtterance(
            id: '0001u0',
            sliceId: '0001',
            startMs: 36000,
            endMs: 46000,
            text: '第十五点四十八分的局部核心讨论内容。',
            speakerLabel: '说话人 2',
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-watch-0024',
            sessionId: 'watch-20261202152508',
            index: 0,
            startAtMs: f24Start,
            endAtMs: f24Start + 60000,
            title: '午后核心议题',
            brief: '午后议题',
            status: SegmentStatus.closed,
            sliceIds: const ['0001'],
          ),
        ],
      );

      final topicState = TopicSegmentationState(
        rollingByAnchor: {
          'seg-watch-0010': TopicRunSegmentation(
            runKey: 'seg-watch-0010',
            startAtMs: anchorStart,
            endAtMs: f24Start + 60000,
            evaluatedAtMs: f24Start + 70000,
            coveredUtteranceEndMs: f24Start + 46000,
            coveredUtteranceIds: {'${f0.id}::0000u0', '${f24.id}::0001u0'},
            sections: [
              TopicSectionOverride(
                title: '下午一点多设备初始化讨论',
                brief: '讨论设备初始化过程与基本流程确认。',
                startTurnIndex: 0,
                endTurnIndex: 0,
                startAtMs: anchorStart + 2000,
                endAtMs: anchorStart + 12000,
                cleanedByCloud: true,
                paragraphs: [
                  TopicParagraph(
                    speaker: '说话人 1',
                    text: '下午一点多开始的第一段设备讨论。',
                    startAtMs: anchorStart + 2000,
                    endAtMs: anchorStart + 12000,
                    srcUtteranceIds: ['${f0.id}::0000u0'],
                  ),
                ],
              ),
              TopicSectionOverride(
                title: '15点48分局部核心讨论',
                brief: '聚焦 15:48 局部核心讨论要点并形成结论。',
                startTurnIndex: 0,
                endTurnIndex: 0,
                startAtMs: f24Start + 36000,
                endAtMs: f24Start + 46000,
                cleanedByCloud: true,
                paragraphs: [
                  TopicParagraph(
                    speaker: '说话人 2',
                    text: '第十五点四十八分的局部核心讨论内容。',
                    startAtMs: f24Start + 36000,
                    endAtMs: f24Start + 46000,
                    srcUtteranceIds: ['${f24.id}::0001u0'],
                  ),
                ],
              ),
            ],
          ),
        },
      );

      final proj = SegmentProjection.build([f0, f24], topicState: topicState);
      final lateEvent = proj.events.firstWhere(
        (ev) => ev.title == '15点48分局部核心讨论',
      );
      final lateView = proj.views[lateEvent.id]!;

      expect(lateView.isMerged, isFalse);
      expect(lateView.file.wavPath, '/tmp/LIVE_WATCH_0024.WAV');
      expect(lateView.utterances, hasLength(1));
      expect(lateView.utterances.single.startMs, 36000);
      expect(lateView.utterances.single.endMs, 46000);
      expect(lateView.turns.single.startMs, 36000);
      expect(lateView.slices, hasLength(1));
      expect(lateView.slices.single.id, '0001');
    });
  });
}
