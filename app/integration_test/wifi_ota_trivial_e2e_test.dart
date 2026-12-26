/// 端到端集成测试（macOS / Android 模拟器 / 真机）：
/// 1. 时间轴默认隐藏「无意义碎碎念」；
/// 2. 进入设置页打开「显示『无意义碎碎念』」开关，返回时间轴看到折叠胶囊，点击后单条删除并全部删除，磁盘同步清理且共享文件保留；
/// 3. 打开硬件状态弹层 -> 固件更新 -> 未配网提示不含红色且明确说明设备没有故障 -> 跳至 Wi-Fi 设置 -> 遇 Unknown command 不标红不转圈仅提示仅支持 2.4GHz -> 清除报错重扫连接 2.4GHz 网络 -> 返回升级页透传 Keychain 凭据完成升级。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/core/theme/tokens.dart';
import 'package:recording_card/pages/app_shell.dart';
import 'package:recording_card/services/recordings/recording_store.dart';

import '../test/support/fake_gateway.dart';

const _card = CardDevice(id: 'e2e-card-v2', name: 'DYJV2_E2E', rssi: -45);

CardSnapshot _snap({
  String fwVersion = '0.3.20',
  int fwVersionCode = 320,
  String wifiVersion = '0.1.5',
  int wifiVersionCode = 105,
}) => CardSnapshot(
  batteryLevel: 85,
  isCharging: false,
  wifiOpen: false,
  recording: false,
  fwVersion: fwVersion,
  fwVersionCode: fwVersionCode,
  wifiVersion: wifiVersion,
  wifiVersionCode: wifiVersionCode,
  deviceName: _card.name,
  deviceId: _card.id,
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('E2E：碎碎念默认隐藏+开关+删除 & Wi-Fi/OTA 无红温和提示与升级闭环', (tester) async {
    final tmpDir = await Directory.systemTemp.createTemp('rc_e2e_');
    addTearDown(() async {
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });
    final recStore = RecordingStore(root: tmpDir);
    final nowMs = DateTime.now().millisecondsSinceEpoch;

    await recStore.save(
      RecordingFile(
        deviceName: 'shared_e2e.apm',
        session: 'E2E00001',
        seq: 1,
        startAtMs: nowMs - 3600 * 1000,
        apmPath: '${tmpDir.path}/shared_e2e.apm',
        createdAtMs: nowMs - 3600 * 1000,
        durationMs: 210000,
        stage: RecordingStage.ready,
        utterances: [
          const RawUtterance(
            id: 'u-work',
            sliceId: 's-work',
            startMs: 0,
            endMs: 30000,
            text: '今天对齐了产品发布时间表与客户验收方案。',
            speakerCluster: 0,
          ),
          const RawUtterance(
            id: 'u-triv1',
            sliceId: 's-triv1',
            startMs: 200000,
            endMs: 202000,
            text: '嗯',
            speakerCluster: 0,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-work',
            sessionId: 'shared_e2e.apm',
            index: 0,
            startAtMs: nowMs - 3600 * 1000,
            endAtMs: nowMs - 3570 * 1000,
            title: '产品发布计划对齐',
            brief: '确认发布时间表和验收方案。',
            longText: '今天对齐了产品发布时间表与客户验收方案。',
            status: SegmentStatus.closed,
            sliceIds: const ['s-work'],
          ),
          SegmentRecord(
            id: 'seg-triv1',
            sessionId: 'shared_e2e.apm',
            index: 1,
            startAtMs: nowMs - 3400 * 1000,
            endAtMs: nowMs - 3398 * 1000,
            title: '试麦',
            brief: '嗯',
            longText: '嗯',
            status: SegmentStatus.closed,
            lowValue: true,
            sliceIds: const ['s-triv1'],
          ),
        ],
      ),
    );
    await recStore.save(
      RecordingFile(
        deviceName: 'solo_e2e.apm',
        session: 'E2E00002',
        seq: 1,
        startAtMs: nowMs - 3300 * 1000,
        apmPath: '${tmpDir.path}/solo_e2e.apm',
        createdAtMs: nowMs - 3300 * 1000,
        durationMs: 2000,
        stage: RecordingStage.ready,
        utterances: const [
          RawUtterance(
            id: 'u-triv2',
            sliceId: 's-triv2',
            startMs: 0,
            endMs: 2000,
            text: '喂喂',
            speakerCluster: 0,
          ),
        ],
        segments: [
          SegmentRecord(
            id: 'seg-triv2',
            sessionId: 'solo_e2e.apm',
            index: 0,
            startAtMs: nowMs - 3300 * 1000,
            endAtMs: nowMs - 3298 * 1000,
            title: '试麦',
            brief: '喂喂',
            longText: '喂喂',
            status: SegmentStatus.closed,
            lowValue: true,
            sliceIds: const ['s-triv2'],
          ),
        ],
      ),
    );

    final settings = SettingsStore(store: InMemoryStore());
    final agentConfig = AgentConfigStore(store: InMemoryStore());
    await settings.load();
    await agentConfig.load();

    final store = AppStore(loadPersistedState: false);
    store.bindRecordingStoreForTest(recStore);
    await store.refreshFromStore();

    final credStore = InMemorySecureStore();
    final gw = FakeCardGateway(
      initialSnapshot: _snap(),
      devices: const [_card],
      wifiNetworks: const [
        CardWifiNetwork(ssid: 'Studio-2.4G', rssi: -48, secured: true),
      ],
      postWifiOtaSnapshot: _snap(wifiVersion: '0.1.6', wifiVersionCode: 106),
      mainOta: const CardOtaInfo(
        version: '0.3.20',
        versionCode: 320,
        url: 'https://ota.invalid/main.zip',
      ),
      wifiOta: const CardOtaInfo(
        version: '0.1.6',
        versionCode: 106,
        url: 'https://ota.invalid/wifi.bin',
      ),
      failWifiOta: const CardException(
        CardErrorKind.device,
        '升级 Wi-Fi 芯片需要先连接 2.4GHz Wi-Fi（设备本身没有故障，暂不升级也可正常使用）。请点击「Wi-Fi 设置」连接后再试',
      ),
      wifiProgress: const [
        CardProgress(stage: 'wifi', percent: 100, text: 'Wi-Fi 升级完成'),
      ],
      progressDelay: Duration.zero,
    );
    final device = DeviceStore(
      gateway: gw,
      agentConfig: agentConfig,
      wifiCredentialStore: credStore,
    );
    addTearDown(device.dispose);
    addTearDown(store.dispose);
    addTearDown(settings.dispose);
    addTearDown(agentConfig.dispose);
    await device.connectTo(_card);
    await device.checkFirmware();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildRCTheme(),
        home: AppShell(
          store: store,
          device: device,
          settings: settings,
          agentConfig: agentConfig,
          supportsDynamicIslandOverride: false,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1) 默认隐藏无意义碎碎念
    expect(store.showTrivialClusters, isFalse);
    expect(store.hiddenTrivialCount, 2);
    expect(find.byKey(const Key('card-seg-work')), findsOneWidget);
    expect(
      store.feedGroups.first.items.whereType<TrivialClusterCard>(),
      isEmpty,
    );

    // 2) 去设置页开启「显示无意义碎碎念」开关
    await tester.tap(find.byKey(const Key('nav-setting')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('set-advanced')));
    await tester.tap(find.byKey(const Key('set-advanced')));
    await tester.pumpAndSettle();
    final swFinder = find.byKey(const Key('sw-show-trivial'));
    await tester.scrollUntilVisible(
      swFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(swFinder);
    await tester.pumpAndSettle();
    expect(agentConfig.showTrivialClusters, isTrue);
    expect(store.showTrivialClusters, isTrue);

    await tester.tap(find.byKey(const Key('crumb-back')));
    await tester.pumpAndSettle();
    // 回到时间轴，看到「无意义碎碎念 · 2 段」并完成单条删除 + 全部删除
    await tester.tap(find.byKey(const Key('nav-timeline')));
    await tester.pumpAndSettle();
    final cluster = store.feedGroups.first.items
        .whereType<TrivialClusterCard>()
        .single;
    expect(cluster.count, 2);

    await tester.tap(find.byKey(Key('trivial-cluster-${cluster.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('trivial-delete-seg-triv2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('trivial-delete-confirm')));
    await tester.pumpAndSettle();
    expect(await recStore.load('solo_e2e.apm'), isNull);
    expect(await recStore.load('shared_e2e.apm'), isNotNull);

    await tester.tap(find.byKey(const Key('trivial-delete-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('trivial-delete-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('trivial-sheet')), findsNothing);
    expect(store.eventByIdOrNull('seg-work'), isNotNull);
    expect(await recStore.load('shared_e2e.apm'), isNotNull);

    // 3) 固件更新未配网提示 -> 无红温和提示 -> Wi-Fi 扫描 code 1 降级提示 -> 重扫连接 -> 透传 Keychain 凭据完成升级
    await tester.tap(find.byKey(const Key('hw-capsule')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('fw-update')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('upg-btn')));
    await tester.pumpAndSettle();

    final fwErr = tester.widget<Text>(find.byKey(const Key('fw-error')));
    expect(fwErr.data, contains('没有故障'));
    expect(fwErr.style?.color, isNot(RCColors.danger));

    gw.failWifiScan = const CardException(
      CardErrorKind.device,
      'Unknown command（设备错误码 1）',
    );
    await tester.tap(find.byKey(const Key('upg-goto-wifi')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('wifi-error')), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const Key('dev-wifi')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsNothing,
    );
    final wstateText = tester.widget<Text>(find.byKey(const Key('wstate'))).data!;
    expect(wstateText, contains('2.4GHz'));
    expect(wstateText, isNot(contains('Unknown command')));

    // 恢复正常扫描并配网，回升级页完成升级
    gw.failWifiScan = null;
    gw.failWifiOta = null;
    await tester.tap(find.text('重新扫描'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('witem-Studio-2.4G')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('wifi-pwd')), 'e2e-pass-24g');
    await tester.tap(find.byKey(const Key('wifi-connect')));
    await tester.pumpAndSettle();
    expect(device.wifiLast, 'Studio-2.4G');
    expect(device.wifiStateText, 'Studio-2.4G 连接成功');

    await tester.tap(find.byKey(const Key('wifi-back')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('upg-btn')));
    await tester.pumpAndSettle();

    expect(gw.lastOtaFallbackWifiSsid, 'Studio-2.4G');
    expect(gw.lastOtaFallbackWifiPassword, 'e2e-pass-24g');
    expect(device.fwStage, FwStage.done);
    expect(device.wifiVersion, '0.1.6');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
