import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/core/theme/tokens.dart';
import 'package:recording_card/pages/app_shell.dart';
import 'package:recording_card/widgets/timeline_lesson.dart';

import 'support/day_fixtures.dart';
import 'support/fake_gateway.dart';
import 'support/harness.dart';
import 'support/legacy_timeline.dart';
import 'support/model_stub.dart';

Finder _key(String id) => find.byKey(Key(id));

Future<void> _tap(WidgetTester t, String id) async {
  final item = _key(id);
  expect(item, findsOneWidget, reason: id);
  await t.ensureVisible(item);
  await t.pump();
  await t.tap(item);
  await t.pump();
  await t.pump(const Duration(milliseconds: 500));
  await t.pump();
}

Future<SettingsStore> _boot(KeyValueStore prefs, {bool learned = false}) async {
  final settings = SettingsStore(store: prefs);
  addTearDown(settings.dispose);
  await settings.load();
  if (learned) {
    await settings.changeRecordingMode(demand: false, lessonCompleted: true);
  }
  return settings;
}

class _FaultyPrefs extends InMemoryStore {
  bool failing = false;
  Completer<void>? write;

  @override
  Future<void> setString(String key, String value) async {
    if (failing) throw StateError('不可用');
    if (write != null) await write!.future;
    await super.setString(key, value);
  }
}

void main() {
  for (final size in [
    const Size(320, 680),
    const Size(390, 844),
    const Size(900, 1100),
  ]) {
    testWidgets(
      'demand-home / learn-timeline / focus-home · ${size.width} 体验、核对、启用与切回',
      (t) async {
        final prefs = InMemoryStore();
        final settings = await _boot(prefs);
        await settings.setOriginalOnly(true);
        final model = SummaryModel();
        final s = AppStore(
          events: dayEvents(),
          generator: await model.generator(),
          loadPersistedState: false,
        );
        s.recordingFiles = dayProjection().views.values.first.mergedChildren
            .map((v) => v.file)
            .toList();
        final first = s.recordingTakes.first.id;
        final originalIds = s.events.map((e) => e.id).toList();
        await pumpShell(
          t,
          settings: settings,
          store: s,
          model: model,
          size: size,
        );
        expect(_key('demand-home'), findsOneWidget);
        expect(_key('take-toggle'), findsOneWidget);
        expect(_key('take-row-$first'), findsOneWidget);
        expect(_key('summary-start'), findsNothing);
        expect(_key('learn-timeline'), findsNothing);
        await _tap(t, 'demand-settings');
        expect(_key('try-focus'), findsNothing);
        await _tap(t, 'mode-timeline');
        expect(_key('learn-timeline'), findsOneWidget);
        expect(_key('learn-trace'), findsNothing);
        expect(disabledOf(t, const Key('learn-enable')), isTrue);
        await _tap(t, 'learn-stay');
        expect(settings.needsTimelineLesson, isTrue);
        await _tap(t, 'mode-timeline');
        await _tap(t, 'learn-source');
        expect(_key('learn-trace'), findsOneWidget);
        expect(find.text('“改到周五交，周三不用交了。”'), findsOneWidget);
        await _tap(t, 'learn-close');
        expect((await _boot(prefs)).needsTimelineLesson, isTrue);
        await _tap(t, 'mode-timeline');
        expect(disabledOf(t, const Key('learn-enable')), isTrue);
        await _tap(t, 'learn-source');
        expect(disabledOf(t, const Key('learn-enable')), isFalse);
        await _tap(t, 'learn-enable');
        expect(_key('focus-home'), findsOneWidget);
        expect(_key('summary-start'), findsNothing);
        expect(_key('day-review'), findsNothing);
        expect(s.focusDay.visibleIds.first, 'evening');
        expect(s.focusDay.visibleIds.last, 'secret-device-01');
        for (final id in ['live', 'old', 'fold', 'noise', 'silent']) {
          expect(s.focusDay.visibleIds, isNot(contains(id)));
        }
        await _tap(t, 'focus-row-0');
        expect(s.stackTop, const RouteEntry('detail', 'evening'));
        s.goBack();
        await t.pumpAndSettle();
        await _tap(t, 'focus-lead');
        expect(_key('day-review'), findsOneWidget);
        await _tap(t, 'day-close');
        expect(s.selMode, isFalse);
        await _tap(t, 'focus-expand');
        expect(_key('timeline-refresh'), findsOneWidget);
        expect(_key('summary-start'), findsOneWidget);
        await _tap(t, 'focus-return');
        expect(_key('focus-home'), findsOneWidget);
        await _tap(t, 'nav-setting');
        await _tap(t, 'mode-demand');
        await _tap(t, 'nav-timeline');
        expect(_key('take-row-$first'), findsOneWidget);
        await _tap(t, 'demand-settings');
        await _tap(t, 'mode-timeline');
        expect(_key('learn-timeline'), findsNothing);
        await _tap(t, 'nav-timeline');
        expect(_key('focus-home'), findsOneWidget);
        final cold = await _boot(prefs);
        expect(cold.focusedTimeline && cold.originalOnly, isTrue);
        expect(s.events.map((e) => e.id), originalIds);
        expect(s.summaries, isEmpty);
        expect(model.requests, isEmpty);
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets('learn-close · 保存途中弹层已退出，不会提交选择或误关下面的页面', (t) async {
    final prefs = _FaultyPrefs();
    final settings = await _boot(prefs);
    await pumpShell(t, settings: settings);
    await _tap(t, 'demand-settings');
    await _tap(t, 'mode-timeline');
    await _tap(t, 'learn-source');
    prefs.write = Completer<void>();
    await t.tap(_key('learn-enable'));
    await t.pump();
    expect(settings.changingMode, isTrue);
    Navigator.of(
      t.element(_key('learn-timeline')),
      rootNavigator: true,
    ).pop(false);
    prefs.write!.complete();
    await t.pumpAndSettle();
    expect(_key('learn-timeline'), findsNothing);
    expect(_key('mode-timeline'), findsOneWidget);
    expect(settings.needsTimelineLesson, isTrue);
    expect((await _boot(prefs)).needsTimelineLesson, isTrue);
  });

  testWidgets('try-focus · 老用户可继续使用完整时间线，主动体验再进入简洁版', (t) async {
    final settings = await legacyTimelineSettings();
    await pumpShell(t, settings: settings);
    expect(_key('summary-start'), findsOneWidget);
    expect(_key('focus-home'), findsNothing);
    await _tap(t, 'nav-setting');
    await _tap(t, 'try-focus');
    await _tap(t, 'learn-close');
    await _tap(t, 'mode-demand');
    await _tap(t, 'mode-timeline');
    expect(_key('learn-timeline'), findsNothing);
    expect(settings.classicTimeline, isTrue);
    await _tap(t, 'try-focus');
    await _tap(t, 'learn-source');
    await _tap(t, 'learn-enable');
    expect(_key('focus-home'), findsOneWidget);
  });

  testWidgets('learn-error / mode-locked · 写入失败留在原处，可重试；选中记录时禁止启用', (t) async {
    final prefs = _FaultyPrefs();
    final settings = await _boot(prefs);
    final h = await pumpShell(t, settings: settings);
    await _tap(t, 'demand-settings');
    await _tap(t, 'mode-timeline');
    await _tap(t, 'learn-source');
    h.store.startSummary();
    await t.pump();
    expect(disabledOf(t, const Key('learn-enable')), isTrue);
    expect(_key('learn-error'), findsOneWidget);
    h.store.cancelSummary();
    prefs.failing = true;
    await t.pump();
    await _tap(t, 'learn-enable');
    await t.pump(const Duration(seconds: 6));
    expect(find.text(modeSaveError), findsOneWidget);
    expect(settings.onDemand, isTrue);
    prefs.failing = false;
    await _tap(t, 'learn-enable');
    expect(settings.focusedTimeline, isTrue);
    await _tap(t, 'nav-setting');
    prefs.failing = true;
    await _tap(t, 'mode-demand');
    expect(_key('mode-locked'), findsOneWidget);
    expect(settings.focusedTimeline, isTrue);
    prefs.failing = false;
    await _tap(t, 'mode-demand');
    expect(settings.onDemand, isTrue);
    expect(_key('mode-locked'), findsNothing);
  });

  for (final size in [const Size(390, 844), const Size(900, 1100)]) {
    testWidgets('focus-lead · ${size.width} 确认前不发送，返回复用、待办计数、更新范围和手选', (
      t,
    ) async {
      final settings = await _boot(InMemoryStore(), learned: true);
      final model = SummaryModel(content: dayJson(), autoReply: false);
      final s = AppStore(
        events: dayEvents(),
        generator: await model.generator(),
        loadPersistedState: false,
      );
      await pumpShell(
        t,
        store: s,
        settings: settings,
        model: model,
        size: size,
      );
      await _tap(t, 'focus-lead');
      expect(find.text('今天 · 4 段转写'), findsOneWidget);
      expect(model.requests, isEmpty);
      await _tap(t, 'day-confirm');
      expect(_key('day-processing'), findsOneWidget);
      await _tap(t, 'day-later');
      expect(find.text('查看进度'), findsOneWidget);
      await _tap(t, 'focus-lead');
      expect(_key('day-processing'), findsOneWidget);
      expect(model.requests, hasLength(1));
      await finishGeneration(t, model);
      await t.pumpAndSettle();
      await _tap(t, 'day-count-todos');
      await _tap(t, 'day-todo-0');
      s.goBack();
      await t.pumpAndSettle();
      expect(find.text('2 个话题 · 0 项待办'), findsOneWidget);
      await _tap(t, 'focus-lead');
      expect(_key('day-overview'), findsOneWidget);
      expect(_key('day-review'), findsNothing);
      s.events = dayEvents(correction: '运维确认，明早改为线上检查。');
      s.goBack();
      await t.pumpAndSettle();
      expect(find.text('更新整理'), findsOneWidget);
      await _tap(t, 'focus-lead');
      await _tap(t, 'day-manual');
      expect(s.selMode, isTrue);
      expect(_key('timeline-refresh'), findsOneWidget);
      expect(_key('focus-return'), findsNothing);
      s.cancelSummary();
      await t.pumpAndSettle();
      expect(_key('focus-home'), findsOneWidget);
      expect(model.requests, hasLength(1));
    });
  }

  testWidgets('focus-home · 无录音时不显示教学数据，能展开完整时间线', (t) async {
    final settings = await _boot(InMemoryStore(), learned: true);
    final h = await pumpShell(
      t,
      store: AppStore(events: const [], loadPersistedState: false),
      settings: settings,
    );
    expect(find.text('今天还没有可查看的录音'), findsOneWidget);
    expect(_key('focus-row-0'), findsNothing);
    await _tap(t, 'focus-lead');
    expect(_key('day-review'), findsOneWidget);
    await _tap(t, 'day-close');
    await _tap(t, 'focus-expand');
    expect(_key('timeline-empty'), findsOneWidget);
    expect(h.model.requests, isEmpty);
  });
  testWidgets('learn-source · 小屏大字能读到原话并点击启用', (t) async {
    final settings = await _boot(InMemoryStore());
    final s = AppStore(events: dayEvents(), loadPersistedState: false);
    final device = DeviceStore(gateway: FakeCardGateway());
    addTearDown(device.dispose);
    addTearDown(s.dispose);
    t.view.physicalSize = const Size(320, 680);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(
      MaterialApp(
        theme: buildRCDarkTheme(),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(1.5)),
          child: child!,
        ),
        home: AppShell(store: s, device: device, settings: settings),
      ),
    );
    await t.pumpAndSettle();
    await _tap(t, 'demand-settings');
    await _tap(t, 'mode-timeline');
    await _tap(t, 'learn-source');
    await _tap(t, 'learn-enable');
    expect(_key('focus-home'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  for (final style in RCUIStyleId.values) {
    testWidgets('focus-home · ${style.name} 深色、录音、首次体验和底栏总结归档', (t) async {
      final settings = await _boot(InMemoryStore());
      final s = AppStore(events: dayEvents(), loadPersistedState: false);
      final device = DeviceStore(gateway: FakeCardGateway());
      addTearDown(device.dispose);
      addTearDown(s.dispose);
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          theme: buildRCThemeForStyle(style, brightness: Brightness.dark),
          scrollBehavior: const RCScrollBehavior(),
          home: AppShell(store: s, device: device, settings: settings),
        ),
      );
      await t.pumpAndSettle();
      expect(_key('take-toggle'), findsOneWidget);
      await _tap(t, 'demand-settings');
      await _tap(t, 'mode-timeline');
      await _tap(t, 'learn-source');
      await _tap(t, 'learn-enable');
      expect(_key('focus-home'), findsOneWidget);
      if (style != RCUIStyleId.warmPaper) {
        await _tap(t, 'nav-summary');
        expect(s.filter, FeedFilter.summary);
        expect(_key('focus-home'), findsNothing);
        await _tap(t, 'nav-timeline');
        expect(_key('focus-home'), findsOneWidget);
      }
      await _tap(t, 'focus-expand');
      s.setFilter(FeedFilter.summary);
      await t.pump();
      await _tap(t, 'focus-return');
      expect(s.filter, FeedFilter.all);
      expect(_key('focus-home'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}
