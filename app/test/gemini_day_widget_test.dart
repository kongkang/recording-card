import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/models/summary.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/core/theme/tokens.dart';
import 'package:recording_card/pages/app_shell.dart';

import 'support/day_fixtures.dart';
import 'support/fake_gateway.dart';
import 'support/harness.dart';
import 'support/model_stub.dart';

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester tester, String id) async {
  final target = _key(id);
  expect(target, findsOneWidget, reason: id);
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump();
}

Future<AppStore> _mount(
  WidgetTester tester,
  SummaryModel model, {
  Size size = const Size(390, 844),
}) async {
  final store = AppStore(
    events: dayEvents(),
    generator: await model.generator(),
    loadPersistedState: false,
  );
  await pumpShell(tester, store: store, model: model, size: size);
  return store;
}

void main() {
  testWidgets('day-entry · 只在选择页显示，改为手选保留勾选，凑齐相同数量也不扩大范围', (tester) async {
    final m = SummaryModel();
    final s = await _mount(tester, m);
    expect(_key('day-entry'), findsNothing);
    await _tap(tester, 'summary-start');
    expect(_key('day-entry'), findsOneWidget);
    await _tap(tester, 'chip-today');
    expect(s.daySelected, true);
    expect(s.selIds, containsAll(['secret-device-01', 'evening']));
    expect(s.selIds, isNot(contains('fold')));
    expect(find.text('还会查看 2 段折叠短句'), findsOneWidget);
    await _tap(tester, 'generate-summary');
    expect(_key('day-review'), findsOneWidget);
    expect(find.text('今天 · 4 段转写'), findsOneWidget);
    expect(find.textContaining('外脑积分'), findsOneWidget);
    await _tap(tester, 'day-scope');
    expect(find.text('折叠短句'), findsNWidgets(2));
    final picked = Set<String>.of(s.selIds);
    await _tap(tester, 'day-manual');
    expect(s.selIds, picked);
    expect(s.daySelected, false);
    expect(_key('day-entry'), findsNothing);
    expect(find.text('生成总结'), findsOneWidget);
    await _tap(tester, 'chip-today');
    s.toggleSel('evening');
    s.toggleSel('evening');
    await tester.pump();
    expect(s.selIds, picked);
    expect(s.daySelected, false);
    for (final key in ['week', 'month']) {
      await _tap(tester, 'chip-$key');
      expect(_key('day-entry'), findsNothing);
      expect(find.text('生成总结'), findsOneWidget);
    }
    await _tap(tester, 'chip-none');
    expect(disabledOf(tester, const Key('generate-summary')), true);
    await _tap(tester, 'day-entry');
    await _tap(tester, 'day-close');
    expect(s.daySelected, true);
    expect(m.requests, isEmpty);
    await _tap(tester, 'generate-summary');
    await _tap(tester, 'day-manual');
    await _tap(tester, 'generate-summary');
    expect(m.requests, isNotEmpty);
    expect(m.requests.first.body, isNot(contains('等运维通知')));
    expect(m.requests.first.body, isNot(contains('gemini-3-8-flash')));
  });

  for (final size in [
    const Size(320, 710),
    const Size(390, 844),
    const Size(900, 1100),
  ]) {
    testWidgets(
      'day-confirm / day-later / day-waiting / rawline · ${size.width} 核对、离开、返回、勾选、定位原话和复用',
      (tester) async {
        final m = SummaryModel(content: dayJson(), autoReply: false);
        final s = await _mount(tester, m, size: size);
        await _tap(tester, 'summary-start');
        await _tap(tester, 'day-entry');
        expect(_key('day-review'), findsOneWidget);
        expect(
          tester.getRect(_key('day-confirm')).right,
          lessThanOrEqualTo(size.width),
        );
        expect(m.requests, isEmpty);
        s.events = dayEvents(correction: '取消明早的检查，改等运维通知。');
        await _tap(tester, 'day-confirm');
        expect(_key('day-notice'), findsOneWidget);
        expect(find.text('整理范围已变化'), findsOneWidget);
        expect(m.requests, isEmpty);
        await _tap(tester, 'day-confirm');
        expect(_key('day-processing'), findsOneWidget);
        expect(_key('day-overview'), findsNothing);
        expect(_key('export-btn'), findsNothing);
        await _tap(tester, 'day-later');
        await _tap(tester, 'summary-start');
        await _tap(tester, 'day-entry');
        expect(find.text('查看进度'), findsOneWidget);
        await _tap(tester, 'day-confirm');
        expect(m.requests, hasLength(1));
        await finishGeneration(tester, m);
        await tester.pumpAndSettle();
        expect(s.summaries.single.state, SummaryState.done);
        expect(_key('day-overview'), findsOneWidget);
        expect(_key('day-topics'), findsOneWidget);
        expect(_key('day-changes'), findsOneWidget);
        expect(_key('day-todos'), findsOneWidget);
        expect(_key('day-waiting'), findsOneWidget);
        expect(
          find.descendant(
            of: _key('day-waiting'),
            matching: find.byType(Checkbox),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: _key('day-todos'),
            matching: find.textContaining('明早'),
          ),
          findsNothing,
        );
        expect(_key('export-btn'), findsOneWidget);
        await _tap(tester, 'export-btn');
        expect(find.text('包含全天整理和本次对应的转写，不含图片。'), findsOneWidget);
        expect(_key('export-mode-ai'), findsNothing);
        expect(_key('export-mode-raw'), findsNothing);
        expect(_key('export-item-PDF'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        await _tap(tester, 'day-count-todos');
        expect(_key('day-overview'), findsNothing);
        await _tap(tester, 'day-todo-0');
        expect(s.summaries.single.checkedTodos, {0});
        expect(find.text('已完成 1 / 1'), findsOneWidget);
        await _tap(tester, 'day-source-wait-0-1');
        expect(s.stackTop, const RouteEntry('detail', 'fold'));
        expect(_key('rawline-fold-0'), findsOneWidget);
        expect(_key('day-evidence-focus'), findsOneWidget);
        expect(find.textContaining('改等运维通知'), findsWidgets);
        await _tap(tester, size.width >= 720 ? 'pb-detail' : 'crumb-back');
        expect(_key('day-todos'), findsOneWidget);
        expect(_key('day-overview'), findsNothing);
        expect(s.summaries.single.checkedTodos, {0});
        await _tap(tester, 'day-source-todo-0-3');
        expect(_key('rawline-evening-0'), findsOneWidget);
        await _tap(tester, size.width >= 720 ? 'pb-detail' : 'crumb-back');
        for (final tab in ['ft', 'src']) {
          await tapTab(tester, Key('stab-$tab'));
          expect(_key('sec-$tab'), findsOneWidget);
        }
        expect(_key('src-fold'), findsOneWidget);
        expect(_key('src-old'), findsNothing);
        expect(_key('src-live'), findsNothing);
        s.goBack();
        await tester.pumpAndSettle();
        await _tap(tester, 'summary-start');
        await _tap(tester, 'day-entry');
        expect(find.text('查看已有整理'), findsOneWidget);
        await _tap(tester, 'day-confirm');
        expect(_key('day-overview'), findsOneWidget);
        expect(m.requests, hasLength(1));
        expect(s.summaries, hasLength(1));
        s.events = dayEvents(correction: '这一句已经被改过了。');
        await tester.pump();
        await _tap(tester, 'day-count-waiting');
        await _tap(tester, 'day-source-wait-0-1');
        expect(_key('day-source-warning'), findsOneWidget);
        await tester.pump(const Duration(seconds: 8));
        expect(_key('day-source-warning'), findsOneWidget);
        expect(s.stackTop?.type, 'sum');
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('day-retry · 失败原因持续显示，重试需确认，成功前保留上次结果', (tester) async {
    final m = SummaryModel(content: dayJson());
    final s = await _mount(tester, m);
    await _tap(tester, 'summary-start');
    await _tap(tester, 'day-entry');
    await _tap(tester, 'day-confirm');
    final old = s.todayOrganization!;
    s.goBack();
    s.events = [
      ...dayEvents(),
      dayEvent('new', '20:15', ['需要补充的会议内容']),
    ];
    await tester.pumpAndSettle();
    m.content = '{}';
    await _tap(tester, 'summary-start');
    await _tap(tester, 'day-entry');
    expect(find.text('更新整理'), findsOneWidget);
    await _tap(tester, 'day-confirm');
    await tester.pump(const Duration(seconds: 20));
    expect(_key('day-failed'), findsOneWidget);
    expect(s.todayOrganization, same(old));
    await _tap(tester, 'day-retry');
    expect(find.text('重新整理'), findsOneWidget);
    expect(_key('day-previous'), findsOneWidget);
    expect(m.requests, hasLength(2));
    await _tap(tester, 'day-previous');
    expect(s.stackTop?.id, old.id);
    expect(m.requests, hasLength(2));
  });

  testWidgets('day-notice · 没有有效转写时仍可以关闭或手选，绝不发送', (tester) async {
    final m = SummaryModel();
    final s = await _mount(tester, m);
    s.events = [dayEvent('no', '10:00', [])];
    await tester.pump();
    await _tap(tester, 'summary-start');
    await _tap(tester, 'day-entry');
    expect(find.text('暂无可整理的转写'), findsOneWidget);
    expect(_key('day-scope'), findsNothing);
    await _tap(tester, 'day-confirm');
    expect(m.requests, isEmpty);
  });

  testWidgets('rawline · 两个分片同编号、同内容仍定位到第二片的准确时间', (tester) async {
    final projected = dayProjection(repeated: true);
    final store = AppStore(events: projected.events, loadPersistedState: false)
      ..segmentViews = projected.views;
    await pumpShell(tester, store: store);
    final line = store.collectDay().lines.last.source;
    expect(line.index, 1);
    expect(line.utteranceId, 'u0');
    store.openDetail(line.eventId, evidence: line);
    await tester.pumpAndSettle();
    final focused = _key('rawline-${line.eventId}-1');
    expect(
      find.descendant(of: focused, matching: find.textContaining('11:59:04')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('rawline · 长转写直接定位第 81 句，可回看前文', (tester) async {
    final store = AppStore(
      events: [
        dayEvent('long', '15:00', [
          for (var i = 1; i <= 120; i++) '第 $i 句原话，约定在下午两点见面。',
        ]),
      ],
      loadPersistedState: false,
    );
    await pumpShell(tester, store: store);
    final line = store.collectDay().lines[80].source;
    store.openDetail(line.eventId, evidence: line);
    await tester.pumpAndSettle();
    final focus = _key('rawline-long-80');
    expect(focus, findsOneWidget);
    expect(tester.getRect(focus).top, inInclusiveRange(0, 844));
    expect(
      find.descendant(of: focus, matching: find.textContaining('第 81 句')),
      findsOneWidget,
    );
    expect(_key('raw-utt-0'), findsNothing);
    await tester.drag(focus, const Offset(0, 260));
    await tester.pumpAndSettle();
    expect(_key('raw-utt-79'), findsOneWidget);
    expect(tester.getRect(_key('raw-utt-79')).bottom, lessThan(844));
    expect(tester.takeException(), isNull);
  });

  for (final style in RCUIStyleId.values) {
    testWidgets('day-entry · ${style.name} 选择今日、核对和返回均不调用模型', (tester) async {
      final m = SummaryModel();
      final s = AppStore(
        events: dayEvents(),
        generator: await m.generator(),
        loadPersistedState: false,
      );
      final device = DeviceStore(gateway: FakeCardGateway());
      addTearDown(device.dispose);
      addTearDown(s.dispose);
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildRCThemeForStyle(style, brightness: Brightness.dark),
          scrollBehavior: const RCScrollBehavior(),
          home: AppShell(store: s, device: device),
        ),
      );
      await tester.pumpAndSettle();
      await _tap(tester, 'summary-start');
      expect(_key('day-entry'), findsOneWidget);
      await _tap(tester, 'chip-today');
      await _tap(tester, 'generate-summary');
      expect(_key('day-review'), findsOneWidget);
      await _tap(tester, 'day-close');
      expect(_key('day-review'), findsNothing);
      expect(s.daySelected, isTrue);
      expect(m.requests, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('demand-home · 按需录音不展示全天入口，也不自动执行云端整理', (tester) async {
    final settings = SettingsStore(store: InMemoryStore());
    addTearDown(settings.dispose);
    await settings.setValue(SettingsStore.demandKey, true);
    final m = SummaryModel();
    await pumpShell(tester, settings: settings, model: m);
    expect(_key('demand-home'), findsOneWidget);
    expect(_key('take-toggle'), findsOneWidget);
    expect(_key('day-entry'), findsNothing);
    expect(_key('summary-start'), findsNothing);
    expect(m.requests, isEmpty);
  });
}
