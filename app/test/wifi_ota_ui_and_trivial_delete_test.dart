/// Wi-Fi 扫描降级容错、无红色告警的温和提示 UI、OTA 升级链路修复，以及「无意义碎碎念」删除测试。
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/theme/tokens.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_gateway.dart';
import 'support/harness.dart';

const _card = CardDevice(id: 'dev-wifi-ui', name: 'DYJV2_TEST', rssi: -45);

CardSnapshot _cardSnap({
  String fwVersion = '0.3.20',
  int fwVersionCode = 320,
  String wifiVersion = '0.1.5',
  int wifiVersionCode = 105,
  bool wifiOpen = false,
}) => CardSnapshot(
  batteryLevel: 85,
  isCharging: false,
  wifiOpen: wifiOpen,
  recording: false,
  fwVersion: fwVersion,
  fwVersionCode: fwVersionCode,
  wifiVersion: wifiVersion,
  wifiVersionCode: wifiVersionCode,
  deviceName: _card.name,
  deviceId: _card.id,
);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('1) Wi-Fi 扫描遇设备错误码 1 时不显示红色报错或卡死菊花，仅温和提示仅支持 2.4GHz', (
    tester,
  ) async {
    final gw = FakeCardGateway(
      initialSnapshot: _cardSnap(),
      devices: const [_card],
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
    )..failWifiScan = const CardException(
      CardErrorKind.device,
      'Unknown command（设备错误码 1）',
    );
    final store = DeviceStore(gateway: gw);
    await pumpShell(tester, device: store);
    await store.connectTo(_card);
    await store.checkFirmware();
    await tester.pump();

    await tester.tap(find.byKey(const Key('hw-capsule')));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('fw-update')));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('upg-wifi-row')));
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const Key('dev-wifi')), findsOneWidget);
    expect(find.byKey(const Key('wifi-error')), findsNothing);
    expect(
      find.descendant(
        of: find.byKey(const Key('dev-wifi')),
        matching: find.byType(CircularProgressIndicator),
      ),
      findsNothing,
    );
    final wstate = tester.widget<Text>(find.byKey(const Key('wstate'))).data!;
    expect(wstate, contains('2.4GHz'));
    expect(wstate, isNot(contains('Unknown command')));
    expect(wstate, isNot(contains('扫描失败')));

    // 验证 Wi-Fi 页内无任何文本使用刺眼红色 c.danger
    const dangerColor = RCColors.danger;
    final wifiTexts = tester.widgetList<Text>(
      find.descendant(
        of: find.byKey(const Key('dev-wifi')),
        matching: find.byType(Text),
      ),
    );
    for (final t in wifiTexts) {
      expect(t.style?.color, isNot(dangerColor));
    }

    store.closeSheet();
    await tester.pump();
  });

  test('2) 读取已保存凭据失败（Unknown command code 1）时仍继续扫描并列出 2.4GHz 网络', () async {
    final gw = FakeCardGateway(
      initialSnapshot: _cardSnap(),
      devices: const [_card],
      wifiNetworks: const [
        CardWifiNetwork(ssid: 'Studio-2.4G', rssi: -52, secured: true),
        CardWifiNetwork(ssid: 'Office-2.4G', rssi: -63, secured: true),
      ],
    )..failWifiCredentials = const CardException(
      CardErrorKind.device,
      'Unknown command（设备错误码 1）',
    );
    final store = DeviceStore(gateway: gw);
    addTearDown(store.dispose);
    await store.connectTo(_card);

    await store.wifiScan();
    expect(store.wifiScanDone, isTrue);
    expect(store.wifiError, isNull);
    expect(store.wifiScanRes.map((e) => e.name), [
      'Studio-2.4G',
      'Office-2.4G',
    ]);
    expect(store.wifiStateText, '扫描完成 · 附近可见 2 个 2.4GHz 网络');
  });

  testWidgets('3) 配网连接后不重复触发扫描、立即可见已保存并透传 Keychain 凭据给 Wi-Fi 升级', (
    tester,
  ) async {
    final credStore = InMemorySecureStore();
    final gw = FakeCardGateway(
      initialSnapshot: _cardSnap(),
      devices: const [_card],
      wifiNetworks: const [
        CardWifiNetwork(ssid: 'Studio-2.4G', rssi: -45, secured: true),
      ],
      postWifiOtaSnapshot: _cardSnap(wifiVersion: '0.1.6', wifiVersionCode: 106),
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
      wifiProgress: const [
        CardProgress(stage: 'wifi', percent: 100, text: 'Wi-Fi 升级完成'),
      ],
      progressDelay: Duration.zero,
    );
    final store = DeviceStore(gateway: gw, wifiCredentialStore: credStore);
    await pumpShell(tester, device: store);
    await store.connectTo(_card);
    await store.checkFirmware();
    await tester.pump();

    await tester.tap(find.byKey(const Key('hw-capsule')));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('fw-update')));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('upg-wifi-row')));
    await tester.pump();
    await tester.pump();

    expect(gw.wifiScanCalls, 1);

    await tester.tap(find.byKey(const Key('witem-Studio-2.4G')));
    await tester.pump();
    await tester.enterText(find.byKey(const Key('wifi-pwd')), 'secret-24g');
    await tester.tap(find.byKey(const Key('wifi-connect')));
    await tester.pump();
    await tester.pump();

    // 不应再次调用 scanWifi，且立即写入已保存并保留连接成功状态
    expect(gw.wifiScanCalls, 1);
    expect(store.wifiLast, 'Studio-2.4G');
    expect(store.wifiStateText, 'Studio-2.4G 连接成功');
    expect(store.wifiSaved.any((w) => w.name == 'Studio-2.4G'), isTrue);

    await tester.tap(find.byKey(const Key('wifi-back')));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('dev-upg')), findsOneWidget);

    await tester.tap(find.byKey(const Key('upg-btn')));
    await tester.pump();
    await tester.pump();

    expect(gw.lastOtaFallbackWifiSsid, 'Studio-2.4G');
    expect(gw.lastOtaFallbackWifiPassword, 'secret-24g');
    expect(store.fwStage, FwStage.done);

    store.closeSheet();
    await tester.pump();
  });

  testWidgets('4) 升级暂未完成或检查失败时不用红色 UI，且明确提示设备没有故障可正常使用', (
    tester,
  ) async {
    final gw = FakeCardGateway(
      initialSnapshot: _cardSnap(),
      devices: const [_card],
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
    );
    final store = DeviceStore(gateway: gw);
    await pumpShell(tester, device: store);
    await store.connectTo(_card);
    await store.checkFirmware();
    await tester.pump();

    await tester.tap(find.byKey(const Key('hw-capsule')));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('fw-update')));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byKey(const Key('upg-btn')));
    await tester.pump();
    await tester.pump();

    final fwErrText = tester.widget<Text>(find.byKey(const Key('fw-error')));
    expect(fwErrText.data, contains('没有故障'));
    expect(fwErrText.data, contains('正常使用'));
    expect(fwErrText.style?.color, isNot(RCColors.danger));

    // 主界面固件检查失败提示也不用红色
    gw.failMainOtaInfo = CardException.timeout();
    final checkFuture = store.checkFirmware();
    await tester.pump(const Duration(milliseconds: 300));
    await checkFuture;
    await tester.pump();
    expect(store.fwStage, FwStage.failed);
    expect(store.fwError, contains('没有故障'));
    await tester.tap(find.byKey(const Key('upg-back')));
    await tester.pump();
    await tester.pump();
    final fwValWidget = tester.widget<Text>(find.byKey(const Key('fw-val')));
    expect(fwValWidget.style?.color, isNot(RCColors.danger));

    store.closeSheet();
    await tester.pump();
  });

  testWidgets('5) 无意义碎碎念支持单条删除与全部删除，同步清理独立录音并持久化已删记录', (
    tester,
  ) async {
    final tmpDir = await tester.runAsync(
      () => Directory.systemTemp.createTemp('rc_triv_del_'),
    );
    expect(tmpDir, isNotNull);
    final dir = tmpDir!;
    addTearDown(() async {
      await tester.runAsync(() async {
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      });
    });
    final recStore = RecordingStore(root: dir);

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final sharedFile = RecordingFile(
      deviceName: 'shared_rec.apm',
      session: 'AABB0001',
      seq: 1,
      startAtMs: nowMs - 3600 * 1000,
      apmPath: '${dir.path}/shared_rec.apm',
      createdAtMs: nowMs - 3600 * 1000,
      durationMs: 210000,
      stage: RecordingStage.ready,
      utterances: [
        RawUtterance(
          id: 'u-work',
          sliceId: 's-work',
          startMs: 0,
          endMs: 30000,
          text: '我们讨论了季度计划和排期，下周一正式启动项目交付。',
          speakerCluster: 0,
        ),
        RawUtterance(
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
          sessionId: 'shared_rec.apm',
          index: 0,
          startAtMs: nowMs - 3600 * 1000,
          endAtMs: nowMs - 3570 * 1000,
          title: '季度项目排期讨论',
          brief: '确认下周一正式启动项目交付并对齐了节点。',
          longText: '我们讨论了季度计划和排期，下周一正式启动项目交付。',
          status: SegmentStatus.closed,
          sliceIds: const ['s-work'],
        ),
        SegmentRecord(
          id: 'seg-triv1',
          sessionId: 'shared_rec.apm',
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
    );
    final soloTrivFile = RecordingFile(
      deviceName: 'solo_triv.apm',
      session: 'AABB0002',
      seq: 1,
      startAtMs: nowMs - 3300 * 1000,
      apmPath: '${dir.path}/solo_triv.apm',
      createdAtMs: nowMs - 3300 * 1000,
      durationMs: 2000,
      stage: RecordingStage.ready,
      utterances: [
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
          sessionId: 'solo_triv.apm',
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
    );

    final store = AppStore(loadPersistedState: false);
    store.bindRecordingStoreForTest(recStore);
    await tester.runAsync(() async {
      await recStore.save(sharedFile);
      await recStore.save(soloTrivFile);
      await store.refreshFromStore();
    });
    await pumpShell(tester, store: store);

    // 默认隐藏无意义碎碎念胶囊，只展示正常录音
    expect(store.showTrivialClusters, isFalse);
    expect(store.hiddenTrivialCount, 2);
    expect(
      store.feedGroups.first.items.whereType<TrivialClusterCard>(),
      isEmpty,
    );
    expect(find.byKey(const Key('card-seg-work')), findsOneWidget);

    // 打开显示开关后才展示胶囊，并支持单条/全部删除
    store.setShowTrivialClusters(true);
    await tester.pumpAndSettle();

    final feed = store.feedGroups.first.items;
    final cluster = feed.whereType<TrivialClusterCard>().single;
    expect(cluster.count, 2);

    // 打开无意义碎碎念弹窗
    await tester.tap(find.byKey(Key('trivial-cluster-${cluster.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('trivial-sheet')), findsOneWidget);
    expect(find.byKey(const Key('trivial-delete-seg-triv2')), findsOneWidget);
    expect(find.byKey(const Key('trivial-delete-all')), findsOneWidget);

    // 单条删除独立文件 seg-triv2
    await tester.tap(find.byKey(const Key('trivial-delete-seg-triv2')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('trivial-delete-confirm')));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      if (store.eventByIdOrNull('seg-triv2') == null) break;
    }
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('trivial-sheet')), findsOneWidget);
    expect(find.byKey(const Key('trivial-item-seg-triv2')), findsNothing);
    expect(find.byKey(const Key('trivial-item-seg-triv1')), findsOneWidget);
    expect(await tester.runAsync(() => recStore.load('solo_triv.apm')), isNull);
    expect(
      await tester.runAsync(() => recStore.load('shared_rec.apm')),
      isNotNull,
    );

    // 删除最后一条（共享文件中的 seg-triv1）：弹层自动关闭，胶囊消失，共享文件仍保留
    await tester.tap(find.byKey(const Key('trivial-delete-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('trivial-delete-confirm')));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
      if (store.eventByIdOrNull('seg-triv1') == null) break;
    }
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('trivial-sheet')), findsNothing);
    expect(
      store.feedGroups.first.items.whereType<TrivialClusterCard>(),
      isEmpty,
    );
    expect(store.eventByIdOrNull('seg-work'), isNotNull);
    expect(
      await tester.runAsync(() => recStore.load('shared_rec.apm')),
      isNotNull,
    );

    // 导出并恢复状态 + 再次 refreshFromStore，确认已删碎碎念不会复活
    final exported = store.exportState();
    final restored = AppStore(loadPersistedState: false);
    addTearDown(restored.dispose);
    restored.bindRecordingStoreForTest(recStore);
    restored.restoreState(exported);
    await tester.runAsync(() => restored.refreshFromStore());
    expect(restored.eventByIdOrNull('seg-triv1'), isNull);
    expect(restored.eventByIdOrNull('seg-triv2'), isNull);
    expect(restored.eventByIdOrNull('seg-work'), isNotNull);
  });
}
