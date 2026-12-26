import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/core/theme/tokens.dart';
import 'package:recording_card/data/seed.dart';
import 'package:recording_card/pages/app_shell.dart';
import 'package:recording_card/pages/summary_result_page.dart';
import 'package:recording_card/pages/timeline_page.dart';
import 'package:recording_card/services/audio/recording_status.dart';

import 'support/fake_gateway.dart';
import 'support/harness.dart';
import 'support/test_transitions.dart';

void main() {
  testWidgets(
    '1. 点按「版本」7 次开启开发者模式后，「开发者设置」立即出现在底部版本下方且可直接点击',
    (tester) async {
      final agentConfig = AgentConfigStore(store: InMemoryStore());
      await agentConfig.load();
      final appStore = AppStore(events: seedEvents, loadPersistedState: false);
      final device = DeviceStore(gateway: FakeCardGateway());
      final settings = SettingsStore(store: InMemoryStore());
      final recordingStatus = RecordingStatusController();
      addTearDown(agentConfig.dispose);
      addTearDown(appStore.dispose);
      addTearDown(device.dispose);
      addTearDown(settings.dispose);
      addTearDown(recordingStatus.dispose);

      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: testTheme(),
          scrollBehavior: const RCScrollBehavior(),
          home: AppShell(
            store: appStore,
            device: device,
            agentConfig: agentConfig,
            settings: settings,
            recordingStatus: recordingStatus,
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('nav-setting')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('set-advanced')));
      await tester.tap(find.byKey(const Key('set-advanced')));
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.byKey(const Key('setting-version')),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      for (var i = 0; i < 7; i++) {
        await tester.tap(find.byKey(const Key('setting-version')));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();

      expect(agentConfig.developerMode, isTrue);
      final devFinder = find.byKey(const Key('set-developer'));
      final versionFinder = find.byKey(const Key('setting-version'));
      expect(devFinder, findsOneWidget);
      expect(
        tester.getTopLeft(devFinder).dy,
        greaterThan(tester.getTopLeft(versionFinder).dy),
      );
      expect(tester.getBottomLeft(devFinder).dy, lessThanOrEqualTo(844));

      await tester.tap(devFinder);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('setsub-scroll-dev')), findsOneWidget);
    },
  );

  testWidgets(
    '2. Setting 进入二级页并滚动后返回，保持 Setting 原滚动位置且仍支持点击顶栏回顶',
    (tester) async {
      await pumpShell(tester, size: const Size(390, 844));
      await tester.tap(find.byKey(const Key('nav-setting')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('set-advanced')));
      await tester.tap(find.byKey(const Key('set-advanced')));
      await tester.pumpAndSettle();

      final scrollableFinder = find
          .descendant(
            of: find.byKey(const Key('advanced-settings')),
            matching: find.byType(Scrollable),
          )
          .first;
      final settingScroll = tester.state<ScrollableState>(scrollableFinder);
      await tester.scrollUntilVisible(
        find.byKey(const Key('set-apple-watch')),
        140,
        scrollable: scrollableFinder,
      );
      await tester.pump();
      final offsetBeforeEnter = settingScroll.position.pixels;
      expect(offsetBeforeEnter, greaterThan(300));
      expect(
        offsetBeforeEnter,
        lessThan(settingScroll.position.maxScrollExtent - 80),
      );

      await tester.tap(find.byKey(const Key('set-apple-watch')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('setsub-scroll-watch')), findsOneWidget);

      await tester.tap(find.byKey(const Key('crumb-back')));
      await tester.pumpAndSettle();

      final restoredScroll = tester.state<ScrollableState>(scrollableFinder);
      expect(restoredScroll.position.pixels, closeTo(offsetBeforeEnter, 1.0));

      await tester.tap(find.byKey(const Key('header-tap-top')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(restoredScroll.position.pixels, 0.0);
    },
  );

  testWidgets(
    '3. Timeline 进入详情页后返回，保持 Timeline 原滚动位置',
    (tester) async {
      await pumpShell(tester, size: const Size(390, 520));
      final tlScroll = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(TimelinePage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(tlScroll.position.maxScrollExtent, greaterThan(200));
      final tlScrollableFinder = find
          .descendant(
            of: find.byType(TimelinePage),
            matching: find.byType(Scrollable),
          )
          .first;
      await tester.scrollUntilVisible(
        find.byKey(const Key('card-e3')),
        80,
        scrollable: tlScrollableFinder,
      );
      await Scrollable.ensureVisible(
        tester.element(find.byKey(const Key('card-e3'))),
        alignment: 0.45,
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('card-e3')));
      await tester.pump();
      await Scrollable.ensureVisible(
        tester.element(find.byKey(const Key('detail-e3'))),
        alignment: 0.5,
      );
      await tester.pump();
      final offsetBeforeEnter = tlScroll.position.pixels;
      expect(offsetBeforeEnter, greaterThan(60));
      expect(
        offsetBeforeEnter,
        lessThan(tlScroll.position.maxScrollExtent - 56),
      );

      await tester.tap(find.byKey(const Key('detail-e3')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('crumb-back')), findsOneWidget);

      await tester.tap(find.byKey(const Key('crumb-back')));
      await tester.pumpAndSettle();

      final restoredScroll = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byType(TimelinePage),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(restoredScroll.position.pixels, closeTo(offsetBeforeEnter, 1.0));
    },
  );

  testWidgets(
    '4. 嵌套二级页：SummaryResultPage 滚动到底部打开来源 DetailPage 后返回，保持总结页滚动位置',
    (tester) async {
      final h = await pumpShell(tester, size: const Size(390, 520));
      await generateWeekSummary(tester, h.model);

      expect(find.byType(SummaryResultPage), findsOneWidget);
      final sumScrollable = find
          .descendant(
            of: find.byKey(const Key('sum-scroll')),
            matching: find.byType(Scrollable),
          )
          .first;
      final sumScroll = tester.state<ScrollableState>(sumScrollable);
      expect(sumScroll.position.maxScrollExtent, greaterThan(120));
      await tester.scrollUntilVisible(
        find.byKey(const Key('src-e1')),
        220,
        scrollable: sumScrollable,
      );
      await tester.pump();
      final beforeOffset = sumScroll.position.pixels;
      expect(beforeOffset, greaterThan(80));

      await tester.tap(find.byKey(const Key('src-e1')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('crumb-back')));
      await tester.pumpAndSettle();

      final restoredSumScroll = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const Key('sum-scroll')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(restoredSumScroll.position.pixels, closeTo(beforeOffset, 1.0));
    },
  );

  testWidgets(
    '5. 宽屏双栏：左栏 SettingPage 滚动后打开右栏二级页，左栏保持滚动位置不回顶',
    (tester) async {
      await pumpShell(tester, size: const Size(1024, 768));
      await tester.tap(find.byKey(const Key('nav-setting')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const Key('set-advanced')));
      await tester.tap(find.byKey(const Key('set-advanced')));
      await tester.pumpAndSettle();

      final settingScroll = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const Key('advanced-settings')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      final targetOffset = settingScroll.position.maxScrollExtent
          .clamp(0.0, 420.0)
          .toDouble();
      expect(targetOffset, greaterThan(200));
      settingScroll.position.jumpTo(targetOffset);
      await tester.pump();

      await tester.scrollUntilVisible(
        find.byKey(const Key('set-data-management')),
        200,
        scrollable: find.descendant(
          of: find.byKey(const Key('advanced-settings')),
          matching: find.byType(Scrollable),
        ),
      );
      final beforeOffset = settingScroll.position.pixels;
      expect(beforeOffset, greaterThan(200));

      await tester.tap(find.byKey(const Key('set-data-management')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('setsub-scroll-data')), findsOneWidget);

      await tester.tap(find.byKey(const Key('pb-setsub')));
      await tester.pumpAndSettle();
      final leftAfterOpen = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const Key('advanced-settings')),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      expect(leftAfterOpen.position.pixels, closeTo(beforeOffset, 1.0));
    },
  );
}
