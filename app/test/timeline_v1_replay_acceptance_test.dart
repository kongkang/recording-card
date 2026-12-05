import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/pages/detail_page.dart';
import 'package:recording_card/pages/timeline_page.dart';
import 'package:recording_card/services/analysis/chat_completion.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:recording_card/services/recordings/segment_projection.dart';
import 'package:recording_card/services/segment/fast_topic_segment_agent.dart';
import 'package:recording_card/services/segment/rolling_clean_segment_service.dart';
import 'package:recording_card/services/transcribe/utterance_builder.dart';
import 'package:recording_card/widgets/store_scope.dart';

import 'fixtures/timeline_v1_replay_corpus.dart';
import 'support/test_transitions.dart';

class _ReplayScriptedChat implements ChatCompletion {
  _ReplayScriptedChat(this.handler);

  final String Function(
    int callIndex,
    Map<String, dynamic> userJson,
    String systemPrompt,
  )
  handler;

  final List<Map<String, dynamic>> payloads = [];
  final List<String> systemPrompts = [];

  @override
  Future<String> complete(
    List<ChatMessage> messages, {
    required String model,
    double temperature = 0.1,
    int maxTokens = 2048,
  }) async {
    final idx = payloads.length;
    final sys = messages.first.content;
    final usr = jsonDecode(messages.last.content) as Map<String, dynamic>;
    systemPrompts.add(sys);
    payloads.add(usr);
    return handler(idx, usr, sys);
  }
}

void main() {
  group('Issue #165「01｜时间轴」可重复真实样本回放验收', () {
    test('样本 A（Always On 全天）：去口水无「嗯，好的」标题、跨片同事件合并、短视频外放隔离、话题切换与原始证据留存', () async {
      final tmp = await Directory.systemTemp.createTemp('rc-replay-ao-');
      addTearDown(() => tmp.delete(recursive: true));
      final recStore = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: recStore.root);
      final cfg = AgentConfigStore(store: InMemoryStore());
      await cfg.load();
      await cfg.setCleanCycleMinutes(30);

      final dayBaseMs = DateTime.now()
          .subtract(const Duration(hours: 2))
          .millisecondsSinceEpoch;
      final files = TimelineV1ReplayCorpus.alwaysOnFullDaySample(
        dayBaseMs: dayBaseMs,
      );
      for (final f in files) {
        await recStore.save(f);
      }

      // 改动前基线断言：原始输入分段含「嗯，好的」和「实时切片」脏标题
      expect(
        files.any((f) => f.segments.any((s) => s.title.trim() == '嗯，好的')),
        isTrue,
      );
      expect(
        files.any((f) => f.segments.any((s) => s.title.contains('实时切片'))),
        isTrue,
      );

      final chat = _ReplayScriptedChat((callIndex, userJson, sysPrompt) {
        expect(sysPrompt, contains('conclusions'));
        // 整组在同一活动组内，模拟单批完整返回 3 张清晰语义卡：
        // 1) RPA + Computer Use 架构讨论（跨越 u=3..6，吸收 u=2 口水或跳过 u=0..1 幻觉）
        // 2) 短视频外放（u=7..8）
        // 3) 3D 公寓电梯优化（u=9..10）
        return jsonEncode({
          'sections': [
            {
              'continuesPrevious': false,
              'mergesPreviousParagraph': false,
              'lowValue': false,
              'audioSource': 'conversation',
              'title': 'RPA与Computer Use低成本方案',
              'summary': '确定先用 Computer Use 跑通流程再沉淀 RPA 执行，目标将成本压至四分之一。',
              'brief': '确定先用 Computer Use 跑通流程再沉淀 RPA 执行，目标将成本压至四分之一。',
              'overview': '双方讨论了纯 RPA 易受改版失效、纯 AI 成本过高的问题，确认采用老师-学生双模型加沙箱并发方案。',
              'conclusions': [
                '以 Computer Use 跑通并导出 RPA 规则日常执行',
                '周五前确认双模型与沙箱并发的成本边界',
              ],
              'tags': ['RPA', 'Computer Use'],
              'paragraphs': [
                {
                  'uStart': 3,
                  'uEnd': 5,
                  'speaker': '说话人 1',
                  'text': '纯 RPA 遇到按钮改版会失效，我们要用 Computer Use 做老师跑通并由 RPA 日常执行、沙箱做多进程隔离。',
                },
                {
                  'uStart': 6,
                  'uEnd': 6,
                  'speaker': '说话人 2',
                  'text': '那就先按双模型方案出技术验证原型，周五前确认成本边界。',
                },
              ],
            },
            {
              'continuesPrevious': false,
              'mergesPreviousParagraph': false,
              'lowValue': false,
              'audioSource': 'media',
              'audioSourceReason': '短视频解说与点赞小黄车引导',
              'title': '短视频：桌面工具速度对比',
              'summary': '外放短视频介绍桌面工具打包后提速 10 倍，含点赞小黄车引导。',
              'brief': '外放短视频介绍桌面工具打包后提速 10 倍，含点赞小黄车引导。',
              'overview': '疑似刷短视频外放内容，未与前后工作对话混并。',
              'conclusions': [],
              'tags': ['短视频'],
              'paragraphs': [
                {
                  'uStart': 7,
                  'uEnd': 8,
                  'speaker': '说话人 3',
                  'text': '没想到有人直接把整套桌面工具打包成单文件，速度整整快了 10 倍，点赞收藏下期见。',
                },
              ],
            },
            {
              'continuesPrevious': false,
              'mergesPreviousParagraph': false,
              'lowValue': false,
              'audioSource': 'conversation',
              'title': '3D公寓电梯与楼层预加载优化',
              'summary': '确认仅渲染非目标层楼板并在切换时预加载目标层，遮挡墙体做半透明。',
              'brief': '确认仅渲染非目标层楼板并在切换时预加载目标层，遮挡墙体做半透明。',
              'overview': '明确了 3D 公寓电梯性能优化方案，避免全量加载门模型造成卡顿。',
              'conclusions': [
                '非目标楼层只渲染楼板与天花板，取消全层电梯门加载',
                '切换楼层时预加载目标层并对遮挡墙体做半透明处理',
              ],
              'tags': ['3D公寓', '性能优化'],
              'paragraphs': [
                {
                  'uStart': 9,
                  'uEnd': 9,
                  'speaker': '说话人 1',
                  'text': '3D 公寓电梯升降过程中非目标楼层不用全加载门模型，只渲染楼板和天花板就行。',
                },
                {
                  'uStart': 10,
                  'uEnd': 10,
                  'speaker': '说话人 2',
                  'text': '好的，切换时提前预加载目标层，并把摄像头遮挡墙体做成半透明。',
                },
              ],
            },
          ],
        });
      });

      final svc = RollingCleanSegmentService(
        chat: chat,
        model: 'test-model',
        ready: () => true,
        resolveRoot: recStore.root,
        agentConfig: cfg,
      );

      final res = await svc.run(
        files,
        topicStore: topicStore,
        wallClockNowMs: dayBaseMs + 35 * 60 * 1000,
      );
      expect(res.error, isNull);
      expect(res.evaluatedRuns, 1);

      final afterProj = SegmentProjection.build(files, topicState: res.state);
      final visible = afterProj.events.where((e) => !e.lowValue).toList();
      expect(visible.length, 3);

      // 无任何「嗯，好的」/「实时切片」无意义标题，标题与 brief 一致
      for (final ev in visible) {
        expect(isMeaninglessTitle(ev.title), isFalse);
        expect(ev.title, isNot(contains('实时切片')));
        expect(ev.brief.trim(), isNotEmpty);
      }

      // 媒体卡独立隔离且带疑似媒体标识，工作卡不受污染
      final rpaCard = visible.firstWhere((e) => e.title.contains('RPA'));
      final mediaCard = visible.firstWhere((e) => e.isSuspectedMedia);
      final aptCard = visible.firstWhere((e) => e.title.contains('3D公寓'));
      expect(rpaCard.isSuspectedMedia, isFalse);
      expect(rpaCard.conclusions.length, 2);
      expect(mediaCard.title, contains('短视频'));
      expect(mediaCard.conclusions, isEmpty);
      expect(aptCard.isSuspectedMedia, isFalse);

      // 原始证据完整保留：原始 utterances 仍可从 SegmentView 回溯
      final rpaView = afterProj.views[rpaCard.id];
      expect(rpaView, isNotNull);
      expect(rpaView!.utterances.length, greaterThanOrEqualTo(4));
    });

    testWidgets('样本 B（随用随开会议）：保留显式起停边界、不误并后续会话，详情页首屏直接展示主题与结论并支持收起', (
      tester,
    ) async {
      final setup = await tester.runAsync(() async {
        final tmp = await Directory.systemTemp.createTemp('rc-replay-od-');
        final recStore = RecordingStore(
          root: tmp,
          jsonStore: JsonStore(store: InMemoryStore()),
        );
        final topicStore = TopicSegmentationStore(resolveRoot: recStore.root);
        final cfg = AgentConfigStore(store: InMemoryStore());
        await cfg.load();
        await cfg.setCleanCycleMinutes(15);

        final dayBaseMs = DateTime.now()
            .subtract(const Duration(minutes: 40))
            .millisecondsSinceEpoch;
        final files = TimelineV1ReplayCorpus.onDemandMeetingSample(
          dayBaseMs: dayBaseMs,
        );
        for (final f in files) {
          await recStore.save(f);
        }

        final chat = _ReplayScriptedChat((callIndex, userJson, _) {
          if (callIndex == 0) {
            final boundary =
                userJson['session_boundary_context'] as Map<String, dynamic>?;
            expect(boundary, isNotNull);
            expect(boundary!['isExplicitBoundedSession'], isTrue);
            return jsonEncode({
              'sections': [
                {
                  'continuesPrevious': false,
                  'mergesPreviousParagraph': false,
                  'lowValue': false,
                  'audioSource': 'conversation',
                  'title': '三代硬件客户试用与交付排期',
                  'summary': '确认周三定稿专业会议纪要输出格式，周四交付首批三位客户试用。',
                  'brief': '确认周三定稿专业会议纪要输出格式，周四交付首批三位客户试用。',
                  'overview': '围绕三代库存硬件配合随用随开会议场景的试用验收，对齐了输出格式与设备边界说明节奏。',
                  'conclusions': [
                    '周三前定稿专业会议纪要 App 输出格式',
                    '周四安排首批三位客户真机试用交付',
                    '同步向销售提供点一机 V1 与录音卡 V2 差异边界文档',
                  ],
                  'tags': ['客户试用', '交付排期'],
                  'paragraphs': [
                    {
                      'uStart': 0,
                      'uEnd': 0,
                      'speaker': '说话人 1',
                      'text': '客户下周试用三代硬件配合 Recording Card，重点看会后能否直接拿到重点结论和待办。',
                    },
                    {
                      'uStart': 1,
                      'uEnd': 1,
                      'speaker': '说话人 2',
                      'text': '周三前定稿专业会议纪要格式，周四交付第一批三位客户真机试用。',
                    },
                    {
                      'uStart': 2,
                      'uEnd': 2,
                      'speaker': '说话人 1',
                      'text': '同意，设备差异边界文档也同步更新给销售同学。',
                    },
                  ],
                },
              ],
            });
          }
          return jsonEncode({
            'sections': [
              {
                'continuesPrevious': false,
                'mergesPreviousParagraph': false,
                'lowValue': false,
                'audioSource': 'conversation',
                'title': '仓库库存包装盒核对提醒',
                'summary': '提醒明天上午核对仓库库存包装盒数量。',
                'brief': '提醒明天上午核对仓库库存包装盒数量。',
                'overview': '会后单独补充的仓库包装盒核对事项。',
                'conclusions': ['明天上午核对仓库库存包装盒数量'],
                'tags': ['库存'],
                'paragraphs': [
                  {
                    'uStart': 0,
                    'uEnd': 0,
                    'speaker': '说话人 1',
                    'text': '顺便提醒自己明天上午去核对仓库库存包装盒数量。',
                  },
                ],
              },
            ],
          });
        });

        final svc = RollingCleanSegmentService(
          chat: chat,
          model: 'test-model',
          ready: () => true,
          resolveRoot: recStore.root,
          agentConfig: cfg,
        );
        final res = await svc.run(
          files,
          topicStore: topicStore,
          sessionJustEnded: true,
          wallClockNowMs: dayBaseMs + 10 * 60 * 1000,
        );
        return (tmp: tmp, files: files, res: res);
      });
      final tmp = setup!.tmp;
      addTearDown(() {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
      });
      final res = setup.res;
      expect(res.error, isNull);
      // 显式停录边界将两段独立会话拆成 2 个独立运行组
      expect(res.evaluatedRuns, 2);

      final proj = SegmentProjection.build(setup.files, topicState: res.state);
      expect(proj.events.length, 2);

      final meetingEv = proj.events.firstWhere(
        (e) => e.title.contains('客户试用'),
      );
      expect(meetingEv.conclusions.length, 3);
      expect(meetingEv.brief, contains('周三定稿'));

      final store = AppStore(events: proj.events)..segmentViews = proj.views;
      addTearDown(store.dispose);

      // 验证时间轴卡片首屏即可看到主题与结论型 brief，无需手动生成总结
      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            theme: testTheme(),
            home: const Scaffold(body: TimelinePage()),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('三代硬件客户试用与交付排期'), findsOneWidget);
      expect(
        find.byKey(Key('card-summary-${meetingEv.id}')),
        findsOneWidget,
      );

      // 验证详情页首屏顶部「主题与结论」卡片默认展开展示全部要点并可收起
      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            theme: testTheme(),
            home: Scaffold(body: DetailPage(eventId: meetingEv.id)),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const Key('detail-takeaways-card')), findsOneWidget);
      expect(find.byKey(const Key('detail-overview-card')), findsOneWidget);
      expect(find.text('主题与结论'), findsOneWidget);
      expect(find.byKey(const Key('detail-conclusion-0')), findsOneWidget);
      expect(find.byKey(const Key('detail-conclusion-1')), findsOneWidget);
      expect(find.byKey(const Key('detail-conclusion-2')), findsOneWidget);
      expect(find.text('周三前定稿专业会议纪要 App 输出格式'), findsOneWidget);

      await tester.tap(find.byKey(const Key('detail-takeaways-toggle')));
      await tester.pump();
      expect(find.byKey(const Key('detail-conclusion-0')), findsNothing);
      expect(find.text('展开'), findsOneWidget);

      await tester.tap(find.byKey(const Key('detail-takeaways-toggle')));
      await tester.pump();
      expect(find.byKey(const Key('detail-conclusion-0')), findsOneWidget);
    });

    test('样本 C（断连重连连续性）与历史 JSON 向下兼容', () {
      final dayBaseMs = DateTime.now()
          .subtract(const Duration(minutes: 30))
          .millisecondsSinceEpoch;
      final files = TimelineV1ReplayCorpus.bleReconnectContinuousSample(
        dayBaseMs: dayBaseMs,
      );
      final proj = SegmentProjection.build(files);
      expect(proj.events.length, 1);
      expect(proj.events.single.mergedSliceCount, 2);

      // 历史 JSON 缺 'co' / 'ese' 字段平稳反序列化
      final legacyEvent = recordEventFromJson({
        'id': 'legacy-1',
        'off': 0,
        'title': '旧版本记录',
        'brief': '旧版本摘要',
        'long': '旧版本概述',
        'time': '10:00',
        'dur': '2分',
        'spk': '说话人 1（推测）',
        'mark': '',
        'map': '来源 10:00—10:02',
        'dlg': [
          ['说话人 1', '之前保存的数据没有 conclusions 字段。', '10:00—10:02'],
        ],
        'raw': [],
      });
      expect(legacyEvent.conclusions, isEmpty);

      final legacyFile = RecordingFile.fromJson({
        'name': 'OLD_01.APM',
        'ses': 'OLD_SES',
        'seq': 1,
        'at': dayBaseMs,
        'apm': '',
        'dur': 10000,
        'st': 'ready',
        'sl': [],
        'ut': [],
        'tu': [],
        'sg': [
          {
            'id': 'seg-old',
            'ses': 'OLD_SES',
            'i': 0,
            'st': dayBaseMs,
            'ti': '旧段',
            'br': '旧摘要',
            'lo': '旧概述',
            'spk': [],
            'spn': 0,
            'tg': [],
            'ss': 'closed',
            'sl': [],
            'tu': [],
          },
        ],
        'pt': -1,
        'cr': dayBaseMs,
      });
      expect(legacyFile.explicitSessionEnd, isFalse);
      expect(legacyFile.segments.single.conclusions, isEmpty);
      expect(legacyFile.segments.single.explicitSessionEnd, isFalse);
    });

    testWidgets('DetailPage 守卫：lowValue / live / 静音 / 空摘要记录不硬凑主题与结论卡', (
      tester,
    ) async {
      final lowValEv = const RecordEvent(
        id: 'lv-1',
        dayOffset: 0,
        title: '简短语音',
        brief: '尚无摘要',
        longText: '',
        time: '11:00',
        dur: '3秒',
        speakers: '说话人 1（推测）',
        mark: '',
        srcMap: '来源 11:00—11:00',
        dialog: [TurnLine('说话人 1', '嗯，好。', '11:00—11:00')],
        raw: [TurnLine('说话人 1', '嗯，好。', '11:00 · 原始转写')],
        lowValue: true,
      );
      final liveEv = const RecordEvent(
        id: 'live-1',
        dayOffset: 0,
        title: '正在整理',
        brief: '正在整理这段对话…',
        longText: '正在整理这段对话…',
        time: '11:05',
        dur: '1分',
        speakers: '未区分',
        mark: '',
        srcMap: '来源 11:05—11:06',
        dialog: [TurnLine('未区分', '还在持续录音中。', '11:05—11:06')],
        raw: [TurnLine('未区分', '还在持续录音中。', '11:05 · 原始转写')],
        live: true,
      );
      final silentEv = const RecordEvent(
        id: 'sil-1',
        dayOffset: 0,
        title: '未识别到语音',
        brief: '这段时间没有识别到人声，原始录音仍保留在本机。',
        longText: '这段时间没有识别到人声，原始录音仍保留在本机，可在详情「原始数据」回听。',
        time: '11:10',
        dur: '5分',
        speakers: '无语音',
        mark: '',
        srcMap: '来源 11:10—11:15',
        dialog: [],
        raw: [],
        lowValue: true,
      );

      final store = AppStore(events: [lowValEv, liveEv, silentEv]);
      addTearDown(store.dispose);

      for (final id in ['lv-1', 'live-1', 'sil-1']) {
        await tester.pumpWidget(
          StoreScope(
            store: store,
            child: MaterialApp(
              theme: testTheme(),
              home: Scaffold(body: DetailPage(eventId: id)),
            ),
          ),
        );
        await tester.pump();
        expect(find.byKey(const Key('detail-takeaways-card')), findsNothing);
      }
    });
  });
}
