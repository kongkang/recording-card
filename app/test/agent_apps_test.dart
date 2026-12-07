import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/models/segment_view.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/pages/settings/setting_sub_page.dart';
import 'package:recording_card/pages/timeline_page.dart';
import 'package:recording_card/services/agent_apps/agent_app_bridge.dart';
import 'package:recording_card/services/agent_apps/agent_app_data_channel.dart';
import 'package:recording_card/services/agent_apps/agent_app_models.dart';
import 'package:recording_card/services/agent_apps/agent_app_store.dart';
import 'package:recording_card/widgets/agent_apps/agent_app_audio_sheet.dart';
import 'package:recording_card/widgets/agent_apps/agent_app_drawer_sheet.dart';
import 'package:recording_card/widgets/store_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('官方 Agent-App 安装包规范校验（解耦 + 沙箱 CSP）', () {
    test('从 AssetBundle 加载 catalog，包含销售助手与客户纪要，且严格离线 CSP', () async {
      final pkgStore = AgentAppStore.forTest();
      await pkgStore.ensureLoaded(bundle: rootBundle);

      expect(pkgStore.catalogPackages.length, greaterThanOrEqualTo(2));
      final sales = pkgStore.packageById('sales_assistant');
      expect(sales, isNotNull);
      expect(sales!.manifest.name, '销售助手');
      expect(sales.manifest.bridgePermissions, contains('rc:playAudio'));
      expect(sales.manifest.bridgePermissions, contains('rc:requestExtract'));
      expect(sales.manifest.bridgePermissions, contains('rc:openDrawer'));
      expect(sales.manifest.bridgePermissions, contains('rc:closeDrawer'));
      expect(sales.uiHtml, contains("sendToHost('rc:openDrawer'"));
      expect(sales.uiHtml, isNot(contains('sheet-mask')));
      expect(
        sales.manifest.userConfigSchema.map((f) => f.key),
        contains('todoPrompt'),
      );

      for (final pkg in pkgStore.catalogPackages) {
        expect(
          pkg.uiHtml,
          contains("default-src 'none'"),
          reason: '${pkg.id} 必须声明严格沙箱 CSP',
        );
        expect(
          pkg.uiHtml,
          contains("connect-src 'none'"),
          reason: '${pkg.id} 沙箱 H5 禁止直连任意外部网络',
        );
        expect(RegExp(r'<script[^>]+src=').hasMatch(pkg.uiHtml), isFalse);
        expect(RegExp(r'<link[^>]+href=').hasMatch(pkg.uiHtml), isFalse);
      }
    });
  });

  group('受控数据渠道 + 白名单 JS Bridge + 状态隔离', () {
    test('buildAuthorizedRecords 过滤直播/静音/媒体/低价值录音，透出精确秒级分段与已命名说话人', () async {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final validFile = RecordingFile(
        deviceName: 'DYJV2_TEST.APM',
        session: 's-pilot',
        seq: 1,
        startAtMs: nowMs,
        apmPath: '',
        createdAtMs: nowMs,
        durationMs: 1800000,
        wavPath: '/secret/host/path/pilot.wav',
      );
      final validSeg = SegmentRecord(
        id: 'e-pilot',
        sessionId: 's-pilot',
        index: 0,
        startAtMs: nowMs,
        endAtMs: nowMs + 1800000,
        title: '试点沟通',
        brief: '讨论产线试点报价与实施周期',
        speakerLabels: const ['SPEAKER_01'],
        turnIds: const ['t-1'],
      );
      const validTurn = PolishedTurn(
        id: 't-1',
        startMs: 760000,
        endMs: 790000,
        speakerLabel: 'SPEAKER_01',
        text: '先从一条产线试点，把报价发我一下。',
        srcUtteranceIds: ['u-1'],
      );
      final validEvent = RecordEvent(
        id: 'e-pilot',
        dayOffset: 0,
        title: '试点沟通',
        brief: '讨论产线试点报价与实施周期',
        longText: '讨论产线试点报价与实施周期',
        time: '09:00',
        dur: '30分0秒',
        speakers: '说话人 1（推测）',
        mark: '',
        srcMap: '来源 09:00—09:30',
        dialog: const [TurnLine('1', '先从一条产线试点，把报价发我一下。', '09:12')],
        raw: const [],
      );
      final mediaEvent = RecordEvent(
        id: 'e-media',
        dayOffset: 0,
        title: '短视频背景音',
        brief: '媒体播放',
        longText: '',
        time: '10:00',
        dur: '2分0秒',
        speakers: '1',
        mark: '',
        srcMap: '',
        dialog: const [],
        raw: const [],
        audioSource: 'media',
      );
      final liveEvent = RecordEvent(
        id: 'e-live',
        dayOffset: 0,
        title: '正在录音',
        brief: '',
        longText: '',
        time: '11:00',
        dur: '0分30秒',
        speakers: '无语音',
        mark: '',
        srcMap: '',
        dialog: const [],
        raw: const [],
        live: true,
      );
      final store = AppStore(
        events: [validEvent, mediaEvent, liveEvent],
        jsonStore: JsonStore(store: InMemoryStore()),
        loadPersistedState: false,
      );
      store.segmentViews = {
        'e-pilot': SegmentView(
          segment: validSeg,
          file: validFile,
          turns: const [validTurn],
          utterances: const [],
          slices: const [],
        ),
      };

      final pkgStore = AgentAppStore.forTest();
      await pkgStore.ensureLoaded(bundle: rootBundle);
      final salesPkg = pkgStore.packageById('sales_assistant')!;

      final recs = AgentAppDataChannel().buildAuthorizedRecords(
        store,
        salesPkg,
      );
      expect(recs.length, 1);
      expect(recs.single.id, 'e-pilot');
      expect(recs.single.segments.single.startSec, 760);
      expect(
        jsonEncode(recs.single.toJson()),
        isNot(contains('/secret/host/path')),
        reason: '绝不允许把本地音频文件路径暴露进包负载',
      );

      final uiPayload = AgentAppDataChannel().buildUiPayload(
        appStore: store,
        pkgStore: pkgStore,
        pkg: salesPkg,
        themeTokens: const {'bg': '#fafaf8', 'card': '#ffffff'},
      );
      expect((uiPayload['theme'] as Map)['bg'], '#fafaf8');
    });

    test('独立 HTTPS 云端接口提取与 host_gateway 未登录真实报错（不编造数据）', () async {
      final store = AppStore(
        events: const [
          RecordEvent(
            id: 'e-1',
            dayOffset: 0,
            title: '客户方案沟通',
            brief: '确认试点报价',
            longText: '确认试点报价',
            time: '14:00',
            dur: '10分0秒',
            speakers: '1 / 2',
            mark: '',
            srcMap: '',
            dialog: [TurnLine('2', '麻烦发我试点报价和实施周期', '14:02')],
            raw: [],
          ),
        ],
        jsonStore: JsonStore(store: InMemoryStore()),
        loadPersistedState: false,
      );

      final pkgStore = AgentAppStore.forTest();
      final endpointPkg = AgentAppPackage(
        manifest: AgentAppManifest(
          id: 'custom_sales',
          packageId: 'com.partner.sales',
          name: '第三方销售云端包',
          tabName: '销售包',
          version: '1.0.0',
          author: 'Partner',
          verified: true,
          tagline: '独立云端处理包',
          dataChannel: const AgentAppDataChannelConfig(),
          cloud: const AgentAppCloudConfig(
            mode: 'endpoint',
            ingestUrl: 'https://api.example.com/v1/sales/ingest',
          ),
          uiEntry: 'ui/index.html',
          uiBundle: 'ui/index.html',
          bridgePermissions: const ['rc:ready'],
        ),
        uiHtml: '<html></html>',
      );
      pkgStore.registerCustomPackage(endpointPkg);
      await pkgStore.authorizeAndInstall('custom_sales');

      final mockClient = MockClient((req) async {
        expect(req.url.toString(), 'https://api.example.com/v1/sales/ingest');
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        expect((body['records'] as List).length, 1);
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'tasks': [
                {
                  'id': 't-q1',
                  'title': '发送试点报价',
                  'recordingId': 'e-1',
                  'second': 120,
                  'excerpt': '麻烦发我试点报价和实施周期',
                  'clientName': '华东客户A',
                },
              ],
            }),
          ),
          200,
          headers: const {'content-type': 'application/json; charset=utf-8'},
        );
      });

      final channel = AgentAppDataChannel(httpClient: mockClient);
      await channel.processRecords(
        appStore: store,
        pkgStore: pkgStore,
        pkg: endpointPkg,
      );

      final st = pkgStore.stateFor('custom_sales');
      expect(st.lastError, isEmpty);
      expect(st.pushedCount, 1);
      expect((st.extractedData['tasks'] as List).single['title'], '发送试点报价');

      // 未传网关时的 host_gateway 包必须如实暴露错误、绝不编造任务
      await pkgStore.loadFromPackagesForTest([]);
      final gwPkgStore = AgentAppStore.forTest();
      await gwPkgStore.ensureLoaded(bundle: rootBundle);
      await gwPkgStore.authorizeAndInstall('sales_assistant');
      await channel.processRecords(
        appStore: store,
        pkgStore: gwPkgStore,
        pkg: gwPkgStore.packageById('sales_assistant')!,
        modelGateway: null,
      );
      final gwState = gwPkgStore.stateFor('sales_assistant');
      expect(gwState.lastError, contains('未初始化'));
      expect(gwState.extractedData, isEmpty);
    });

    test('Bridge 白名单严格拦截未授权指令，允许已声明动作', () async {
      final pkgStore = AgentAppStore.forTest();
      await pkgStore.ensureLoaded(bundle: rootBundle);
      final salesPkg = pkgStore.packageById('sales_assistant')!;

      String? playedId;
      int? playedSec;
      final handler = AgentAppBridgeHandler(
        pkg: salesPkg,
        onPlayAudio: (rid, sec, title) {
          playedId = rid;
          playedSec = sec;
        },
      );

      final ok = await handler.handleMessage(
        jsonEncode({
          'type': 'rc:playAudio',
          'recordingId': 'e-pilot',
          'startSec': 760,
        }),
      );
      expect(ok, isTrue);
      expect(playedId, 'e-pilot');
      expect(playedSec, 760);

      final blocked = await handler.handleMessage(
        jsonEncode({'type': 'rc:execShell', 'cmd': 'whoami'}),
      );
      expect(blocked, isFalse);

      // 已授权包可调用 rc:openDrawer；未声明 rc:openDrawer 的包会被白名单拦截
      Map<String, dynamic>? openedSpec;
      final drawerAllowedHandler = AgentAppBridgeHandler(
        pkg: salesPkg,
        onOpenDrawer: (spec) => openedSpec = spec,
      );
      final drawerOk = await drawerAllowedHandler.handleMessage(
        jsonEncode({
          'type': 'rc:openDrawer',
          'drawerId': 'sales_rules',
          'title': '待办提取规则',
        }),
      );
      expect(drawerOk, isTrue);
      expect(openedSpec?['drawerId'], 'sales_rules');

      final restrictedPkg = AgentAppPackage(
        manifest: AgentAppManifest(
          id: salesPkg.manifest.id,
          packageId: salesPkg.manifest.packageId,
          name: salesPkg.manifest.name,
          tabName: salesPkg.manifest.tabName,
          version: salesPkg.manifest.version,
          author: salesPkg.manifest.author,
          verified: salesPkg.manifest.verified,
          tagline: salesPkg.manifest.tagline,
          dataChannel: salesPkg.manifest.dataChannel,
          cloud: salesPkg.manifest.cloud,
          uiEntry: salesPkg.manifest.uiEntry,
          uiBundle: salesPkg.manifest.uiBundle,
          bridgePermissions: const ['rc:ready'],
        ),
        uiHtml: '<html></html>',
      );
      final drawerBlocked = await AgentAppBridgeHandler(
        pkg: restrictedPkg,
        onOpenDrawer: (_) {},
      ).handleMessage(
        jsonEncode({
          'type': 'rc:openDrawer',
          'drawerId': 'sales_rules',
          'title': '待办提取规则',
        }),
      );
      expect(drawerBlocked, isFalse);
    });
  });

  group('Timeline 官方安装流 & Setting 应用管理 Widget 测试', () {
    testWidgets('从 Timeline「+ 应用」安装销售助手、总结模式锁 Tab、Setting 设默认首页', (
      tester,
    ) async {
      final store = AppStore(
        jsonStore: JsonStore(store: InMemoryStore()),
        loadPersistedState: false,
      );
      final pkgStore = AgentAppStore.forTest();
      final cfg = AgentConfigStore(store: InMemoryStore());
      await tester.runAsync(() async {
        await pkgStore.ensureLoaded(bundle: rootBundle);
        await AgentAppStore.instance.ensureLoaded(bundle: rootBundle);
        await cfg.load();
      });

      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            home: Scaffold(
              body: TimelinePage(
                agentAppStore: pkgStore,
                agentAppWebViewBuilder:
                    (
                      context, {
                      required pkg,
                      required bridge,
                      required onBindPushPayload,
                      onBindPushDrawerResult,
                    }) {
                      onBindPushPayload((_) async {});
                      return Container(
                        key: Key('mock-sandbox-${pkg.id}'),
                        child: Text('沙箱运行中：${pkg.manifest.name}'),
                      );
                    },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('tab-all')), findsOneWidget);
      expect(find.byKey(const Key('tab-event')), findsOneWidget);
      expect(find.byKey(const Key('tab-summary')), findsOneWidget);
      expect(find.byKey(const Key('tl-app-add')), findsOneWidget);

      // 点「+ 应用」打开官方目录 -> 选「销售助手」查看包详情 -> 安装
      await tester.tap(find.byKey(const Key('tl-app-add')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('proapp-store-sheet')), findsOneWidget);
      expect(
        find.byKey(const Key('store-inspect-sales_assistant')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('store-inspect-sales_assistant')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('proapp-pkg-inspect')), findsOneWidget);

      await tester.tap(find.byKey(const Key('proapp-store-install-btn')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('tl-tab-app-sales_assistant')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('mock-sandbox-sales_assistant')),
        findsOneWidget,
      );
      expect(store.activeAgentAppId, 'sales_assistant');

      // 点「总结」进入勾选模式时，专业应用 Tab 与 + 按钮自动锁定禁用
      await tester.tap(find.byKey(const Key('summary-start')));
      await tester.pumpAndSettle();
      expect(store.activeAgentAppId, isNull);
      final addBtn = tester.widget<OutlinedButton>(
        find.byKey(const Key('tl-app-add')),
      );
      expect(addBtn.onPressed, isNull);
      store.cancelSummary();
      await tester.pumpAndSettle();

      // Setting → 专业应用管理展示已安装的销售助手，支持设为默认首页与卸载
      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            home: SettingSubPage(
              subId: 'proapps',
              agentConfig: cfg,
              standalone: true,
            ),
          ),
        ),
      );
      await tester.runAsync(() async {
        await AgentAppStore.instance.authorizeAndInstall('sales_assistant');
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(
        find.byKey(const Key('set-proapp-card-sales_assistant')),
        findsOneWidget,
      );
      await tester.tap(find.text('设为默认首页'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(AgentAppStore.instance.defaultTimelineAppId, 'sales_assistant');
    });

    testWidgets('AgentAppAudioSheet 渲染录音标题、匹配摘录与回听详情跳转', (tester) async {
      final store = AppStore(
        jsonStore: JsonStore(store: InMemoryStore()),
        loadPersistedState: false,
      );
      const e = RecordEvent(
        id: 'e-pilot',
        dayOffset: 0,
        title: '试点沟通',
        brief: '产线试点报价',
        longText: '产线试点报价',
        time: '09:00',
        dur: '30分0秒',
        speakers: '1 / 2',
        mark: '',
        srcMap: '',
        dialog: [TurnLine('2', '先把试点报价发我一下。', '09:12')],
        raw: [],
      );
      bool openedDetail = false;
      await tester.pumpWidget(
        StoreScope(
          store: store,
          child: MaterialApp(
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showAgentAppAudioSheet(
                      ctx,
                      appStore: store,
                      event: e,
                      startSec: 760,
                      onOpenDetail: () => openedDetail = true,
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byKey(const Key('agent-app-audio-sheet')), findsOneWidget);
      expect(find.text('试点沟通'), findsOneWidget);
      expect(find.text('09:00 · 30分0秒 · 从 12:40 回听'), findsOneWidget);
      await tester.tap(find.byKey(const Key('agent-app-audio-open-detail')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(openedDetail, isTrue);
    });

    testWidgets('showAgentAppDrawerSheet 渲染完整原生表单字段并回传提交与破坏性动作结果', (
      tester,
    ) async {
      AgentAppDrawerResult? capturedResult;
      final spec = AgentAppDrawerSpec.fromJson({
        'drawerId': 'sales_prompt_rules',
        'title': '待办提取规则',
        'subtitle': '配置云端模型提取偏好',
        'submitLabel': '保存规则',
        'destructiveAction': {'id': 'reset_default', 'label': '恢复默认规则'},
        'fields': [
          {'type': 'info', 'tone': 'quote', 'text': '示例原文摘录'},
          {
            'type': 'textarea',
            'name': 'prompt',
            'label': '提取提示词',
            'value': '初始提示词',
            'required': true,
            'rows': 3,
          },
          {
            'type': 'switch',
            'name': 'autoExtract',
            'label': '录音同步后自动提取',
            'value': true,
          },
          {
            'type': 'chips',
            'name': 'focusTags',
            'label': '重点抓取动作',
            'multiple': true,
            'value': ['报价'],
            'options': [
              {'value': '报价', 'label': '报价'},
              {'value': '回访', 'label': '回访'},
            ],
          },
          {
            'type': 'select',
            'name': 'cliId',
            'label': '选择客户',
            'value': 'c1',
            'options': [
              {'value': 'c1', 'label': '老陈团队'},
              {'value': 'c2', 'label': '远山制造'},
            ],
          },
          {
            'type': 'row',
            'children': [
              {
                'type': 'date',
                'name': 'date',
                'label': '日期',
                'value': '2026-12-08',
              },
              {
                'type': 'time',
                'name': 'time',
                'label': '时间',
                'value': '14:00',
              },
            ],
          },
        ],
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: ElevatedButton(
                  onPressed: () async {
                    capturedResult = await showAgentAppDrawerSheet(ctx, spec);
                  },
                  child: const Text('open-drawer'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open-drawer'));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('proapp-drawer-sheet')), findsOneWidget);
      expect(find.text('待办提取规则'), findsOneWidget);
      expect(find.byKey(const Key('proapp-drawer-field-prompt')), findsOneWidget);
      expect(find.byKey(const Key('proapp-drawer-field-autoExtract')), findsOneWidget);
      expect(find.byKey(const Key('proapp-drawer-field-focusTags')), findsOneWidget);

      await tester.enterText(
        find.byKey(const Key('proapp-drawer-field-prompt')),
        '新提示词：关注报价与回访日期',
      );
      await tester.tap(find.text('回访'));
      await tester.tap(find.byKey(const Key('proapp-drawer-field-autoExtract')));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.byKey(const Key('proapp-drawer-submit')));
      await tester.tap(find.byKey(const Key('proapp-drawer-submit')));
      await tester.pumpAndSettle();

      expect(capturedResult, isNotNull);
      expect(capturedResult!.action, 'submit');
      expect(capturedResult!.drawerId, 'sales_prompt_rules');
      expect(capturedResult!.values['prompt'], '新提示词：关注报价与回访日期');
      expect(capturedResult!.values['autoExtract'], isFalse);
      expect(capturedResult!.values['focusTags'], ['报价', '回访']);
      expect(capturedResult!.values['date'], '2026-12-08');
      expect(capturedResult!.values['time'], '14:00');

      // 再打开一次验证破坏性动作（恢复默认规则）
      await tester.tap(find.text('open-drawer'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('proapp-drawer-destructive')));
      await tester.tap(find.byKey(const Key('proapp-drawer-destructive')));
      await tester.pumpAndSettle();

      expect(capturedResult!.action, 'destructive');
      expect(capturedResult!.actionId, 'reset_default');
    });
  });
}
