// 点一机 V1 蓝牙接听电话额外测试功能回归测试：
// 1. AgentConfigStore.dyjHfpCallTestEnabled 默认关闭且支持持久化读写；
// 2. SettingSubPage(subId: 'dev') 在 developerMode=false 时不暴露测试开关；
// 3. 在开发者设置中默认折叠面板且零 BLE 指令下发；
// 4. 开启开关并连接点一机 V1 后，五个 HFP 测试按钮正确透传 dyj.hfp.* 指令并回显识别/应答文本；
// 5. 关闭开关自动触发 dyj.hfp.disable 恢复默认蓝牙；未连接/非点一机 V1 时按钮禁用并给出提示。
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/pages/settings/setting_sub_page.dart';

import 'support/fake_gateway.dart';
import 'support/test_transitions.dart';

void main() {
  const dyjDevice = CardDevice(
    id: 'dyj-v1-test',
    name: 'DYJ_Q2M34R',
    rssi: -48,
    kind: DeviceKind.dyjV1,
    displayModel: '点一机 V1',
    capabilities: HardwareCapabilities.dyjV1,
  );

  const dyjSnapshot = CardSnapshot(
    batteryLevel: 88,
    isCharging: false,
    wifiOpen: true,
    recording: false,
    fwVersion: '0.8.16',
    fwVersionCode: 816,
    wifiVersion: '',
    wifiVersionCode: 0,
    deviceName: 'DYJ_Q2M34R',
    deviceId: 'dyj-v1-test',
    deviceKind: DeviceKind.dyjV1,
    capabilities: HardwareCapabilities.dyjV1,
  );

  test('AgentConfigStore.dyjHfpCallTestEnabled 默认关闭并可持久化', () async {
    final backing = InMemoryStore();
    final cfg1 = AgentConfigStore(store: backing);
    await cfg1.load();
    expect(cfg1.dyjHfpCallTestEnabled, isFalse);

    await cfg1.setDyjHfpCallTestEnabled(true);
    expect(cfg1.dyjHfpCallTestEnabled, isTrue);

    final cfg2 = AgentConfigStore(store: backing);
    await cfg2.load();
    expect(cfg2.dyjHfpCallTestEnabled, isTrue);

    await cfg2.setDyjHfpCallTestEnabled(false);
    final cfg3 = AgentConfigStore(store: backing);
    await cfg3.load();
    expect(cfg3.dyjHfpCallTestEnabled, isFalse);
  });

  testWidgets('未开启 developerMode 时不渲染点一机 HFP 测试开关', (tester) async {
    final cfg = AgentConfigStore(store: InMemoryStore())..developerMode = false;
    final gw = FakeCardGateway();
    final device = DeviceStore(gateway: gw, autoStart: false);
    addTearDown(device.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: SettingSubPage(subId: 'dev', agentConfig: cfg, device: device),
      ),
    );
    await tester.pump();

    expect(find.byKey(const Key('dev-dyj-hfp-test-switch')), findsNothing);
    expect(find.byKey(const Key('dev-dyj-hfp-test-panel')), findsNothing);
    expect(gw.callLog.where((c) => c.startsWith('dyj.hfp.')), isEmpty);
  });

  testWidgets('开启 developerMode 与测试开关后可执行全套 dyj.hfp.* 指令并在关闭时还原', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final cfg = AgentConfigStore(store: InMemoryStore())..developerMode = true;
    final dispatched = <String, Map<String, dynamic>?>{};
    var hfpEnabled = false;
    final gw = FakeCardGateway(
      initialSnapshot: dyjSnapshot,
      devices: const [dyjDevice],
    );
    gw.onBridgeCommand = (kind, payload) async {
      dispatched[kind] = payload;
      switch (kind) {
        case 'dyj.hfp.enable':
          hfpEnabled = true;
          return {
            'data': {
              'enabled': true,
              'scoActive': false,
              'asrModelReady': true,
              'ttsModelReady': true,
              'btName': 'DYJ_Q2M34R',
              'btAddress': '40:45:DA:79:17:5F',
              'connectedDevices': const <String>[],
            },
          };
        case 'dyj.hfp.status':
          return {
            'data': {
              'enabled': hfpEnabled,
              'scoActive': true,
              'asrModelReady': true,
              'ttsModelReady': true,
              'btName': 'DYJ_Q2M34R',
              'btAddress': '40:45:DA:79:17:5F',
              'connectedDevices': const ['iPhone(AA:BB:CC:DD:EE:FF)'],
              'lastHeard': '今天天气不错',
              'lastReply': '我听到了今天天气不错内容',
            },
          };
        case 'dyj.hfp.discoverable':
          return {
            'data': {
              'discoverableSec': payload?['durationSec'] ?? 300,
              'btName': 'DYJ_Q2M34R',
            },
          };
        case 'dyj.hfp.speak':
          return {
            'data': {'queued': true},
          };
        case 'dyj.hfp.disable':
          hfpEnabled = false;
          return {
            'data': {
              'enabled': false,
              'scoActive': false,
              'asrModelReady': true,
              'ttsModelReady': true,
              'btName': 'DYJ_Q2M34R',
              'btAddress': '40:45:DA:79:17:5F',
              'connectedDevices': const <String>[],
            },
          };
        default:
          return const {'data': <String, dynamic>{}};
      }
    };

    final device = DeviceStore(gateway: gw, autoStart: false);
    addTearDown(device.dispose);
    await device.connectTo(dyjDevice);

    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: SettingSubPage(subId: 'dev', agentConfig: cfg, device: device),
      ),
    );
    await tester.pump();

    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-test-switch')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('dev-dyj-hfp-test-switch')), findsOneWidget);
    expect(find.byKey(const Key('dev-dyj-hfp-test-panel')), findsNothing);
    expect(dispatched, isEmpty);

    // 1. 打开额外测试开关
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-test-switch')));
    await tester.pumpAndSettle();
    expect(cfg.dyjHfpCallTestEnabled, isTrue);
    expect(find.byKey(const Key('dev-dyj-hfp-test-panel')), findsOneWidget);
    expect(find.textContaining('已连接点一机 V1'), findsOneWidget);

    // 2. 开启设备 HFP 接听模式
    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-enable-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-enable-btn')));
    await tester.pumpAndSettle();
    expect(dispatched['dyj.hfp.enable'], {'autoAnswer': true, 'discoverableSec': 300});
    expect(find.byKey(const Key('dev-dyj-hfp-status-box')), findsOneWidget);

    // 3. 刷新状态，展示已连接手机与最近识别/应答文本
    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-refresh-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-refresh-btn')));
    await tester.pumpAndSettle();
    expect(dispatched.containsKey('dyj.hfp.status'), isTrue);
    expect(find.textContaining('iPhone(AA:BB:CC:DD:EE:FF)'), findsOneWidget);
    expect(find.textContaining('最近识别：今天天气不错'), findsOneWidget);
    expect(find.textContaining('最近应答：我听到了今天天气不错内容'), findsOneWidget);

    // 4. 延长配对可发现 & 播报测试语音
    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-discoverable-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-discoverable-btn')));
    await tester.pumpAndSettle();
    expect(dispatched['dyj.hfp.discoverable'], {'durationSec': 300});

    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-speak-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-speak-btn')));
    await tester.pumpAndSettle();
    expect(dispatched['dyj.hfp.speak'], {'text': '你好，点一机蓝牙通话通道正常'});

    // 5. 关闭设备端测试模式按钮
    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-disable-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-disable-btn')));
    await tester.pumpAndSettle();
    expect(dispatched.containsKey('dyj.hfp.disable'), isTrue);

    // 6. 关掉开关，自动恢复设备默认蓝牙并收起面板
    dispatched.remove('dyj.hfp.disable');
    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-test-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('dev-dyj-hfp-test-switch')));
    await tester.pumpAndSettle();
    expect(cfg.dyjHfpCallTestEnabled, isFalse);
    expect(find.byKey(const Key('dev-dyj-hfp-test-panel')), findsNothing);
    expect(dispatched.containsKey('dyj.hfp.disable'), isTrue);
  });

  testWidgets('未连接点一机 V1 时按钮禁用并展示提示', (tester) async {
    final cfg = AgentConfigStore(store: InMemoryStore())
      ..developerMode = true
      ..dyjHfpCallTestEnabled = true;
    final gw = FakeCardGateway();
    final device = DeviceStore(gateway: gw, autoStart: false);
    addTearDown(device.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: SettingSubPage(subId: 'dev', agentConfig: cfg, device: device),
      ),
    );
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('dev-dyj-hfp-test-panel')));
    await tester.pumpAndSettle();

    expect(find.text('未连接硬件'), findsOneWidget);
    final btn = tester.widget<FilledButton>(
      find.byKey(const Key('dev-dyj-hfp-enable-btn')),
    );
    expect(btn.onPressed, isNull);
  });
}
