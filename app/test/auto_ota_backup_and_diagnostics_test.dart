// 自动化固件修复提醒、升级前只读备份、充电自动升级（最低电量保护）、脱敏自动诊断测试。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/core/theme/tokens.dart';
import 'package:recording_card/pages/setting_page.dart';
import 'package:recording_card/services/feedback/app_diagnostics_log.dart';
import 'package:recording_card/services/feedback/auto_diagnostics_reporter.dart';
import 'package:recording_card/services/feedback/feedback_api_client.dart';
import 'package:recording_card/services/recordings/pre_ota_backup_service.dart';

import 'support/fake_gateway.dart';
import 'support/harness.dart';

const _card = CardDevice(id: 'dev-auto', name: 'DYJV2_AUTO_TEST', rssi: -48);

CardSnapshot _snap({
  int battery = 80,
  bool charging = false,
  String fwVersion = '0.3.20',
  int fwVersionCode = 320,
  String wifiVersion = '0.1.5',
  int wifiVersionCode = 105,
  bool recording = false,
  bool hasBattery = true,
  String name = 'DYJV2_AUTO_TEST',
  bool hasOnboardStorage = true,
}) => CardSnapshot(
  batteryLevel: battery,
  isCharging: charging,
  wifiOpen: false,
  recording: recording,
  fwVersion: fwVersion,
  fwVersionCode: fwVersionCode,
  wifiVersion: wifiVersion,
  wifiVersionCode: wifiVersionCode,
  deviceName: name,
  deviceId: name,
  hasBattery: hasBattery,
  deviceKind: DeviceKind.cardV2,
  capabilities: hasOnboardStorage
      ? HardwareCapabilities.cardV2
      : const HardwareCapabilities(
          realtimeAudio: false,
          hasOnboardStorage: false,
          hasFileSync: false,
          hasWifiConfig: false,
          hasCameraMedia: false,
          hasPhysicalRecordToggle: false,
          hasRemoteRecordControl: false,
          hasMarkButton: false,
          otaMode: 'dual_chip',
        ),
);

void main() {
  testWidgets('首页提醒条：旧版关键固件显示「一键修复」且不可忽略，常规更新可忽略，点按打开升级页', (
    tester,
  ) async {
    final gw = FakeCardGateway(
      initialSnapshot: _snap(
        fwVersion: '0.3.20',
        fwVersionCode: 320,
        wifiVersion: '0.1.5',
        wifiVersionCode: 105,
      ),
      devices: const [_card],
      mainOta: const CardOtaInfo(
        version: '0.3.20',
        versionCode: 320,
        url: 'https://ota.invalid/main_320.zip',
      ),
      wifiOta: const CardOtaInfo(
        version: '0.1.7',
        versionCode: 107,
        url: 'https://ota.invalid/wifi_107.bin',
      ),
      progressDelay: Duration.zero,
    );
    final dev = DeviceStore(gateway: gw);
    await pumpShell(tester, device: dev);
    await dev.connectTo(_card);
    await dev.checkFirmware();
    await tester.pump();

    expect(dev.fwNeedsCriticalRepair, isTrue);
    expect(find.byKey(const Key('fw-update-banner')), findsOneWidget);
    expect(find.text('一键修复'), findsOneWidget);
    expect(find.byKey(const Key('fw-banner-dismiss')), findsNothing);

    // 点按「一键修复」直达升级页
    await tester.tap(find.byKey(const Key('fw-banner-action')));
    await tester.pump();
    expect(find.byKey(const Key('dev-upg')), findsOneWidget);
    dev.closeSheet();
    await tester.pump();

    // 常规更新（已处于安全版本 >= 0.3.20 / >= 0.1.7）允许忽略
    gw.current = _snap(
      fwVersion: '0.3.20',
      fwVersionCode: 320,
      wifiVersion: '0.1.7',
      wifiVersionCode: 107,
    );
    gw.wifiOta = const CardOtaInfo(
      version: '0.1.8',
      versionCode: 108,
      url: 'https://ota.invalid/wifi_108.bin',
    );
    await dev.refreshFromDevice();
    await dev.checkFirmware();
    await tester.pump();

    expect(dev.fwNeedsCriticalRepair, isFalse);
    expect(find.text('立即更新'), findsOneWidget);
    expect(find.byKey(const Key('fw-banner-dismiss')), findsOneWidget);
    await tester.tap(find.byKey(const Key('fw-banner-dismiss')));
    await tester.pump();
    expect(find.byKey(const Key('fw-update-banner')), findsNothing);

    // 已是最新时隐藏
    gw.wifiOta = const CardOtaInfo(
      version: '0.1.7',
      versionCode: 107,
      url: 'https://ota.invalid/wifi_107.bin',
    );
    await dev.checkFirmware();
    await tester.pump();
    expect(find.byKey(const Key('fw-update-banner')), findsNothing);
  });

  test('升级前只读备份：>=320 使用 keep:true 并写 SHA-256 清单且二次跳过；<320 拒绝破坏性下载', () async {
    final tmp = await Directory.systemTemp.createTemp('rc_pre_ota_backup_');
    addTearDown(() => tmp.delete(recursive: true));

    final gw = FakeCardGateway(
      initialSnapshot: _snap(fwVersionCode: 320),
      devices: const [_card],
      deviceFiles: const [
        CardFile(name: 'REC0001.APM', size: 64),
        CardFile(name: 'REC0002.APM', size: 64),
      ],
    )..writeDownload = true;
    const service = PreOtaBackupService();

    // 首次备份
    final res1 = await service.backupCardBeforeOta(
      gateway: gw,
      deviceId: 'DYJV2/TEST',
      fwVersionCode: 320,
      baseDirOverride: tmp,
    );
    expect(res1.status, PreOtaBackupStatus.completed, reason: res1.error);
    expect(res1.backedUpFiles, 2);
    expect(res1.skippedFiles, 0);
    expect(gw.downloadKeepCalls.length, 2);
    expect(gw.downloadKeepCalls.every((c) => c.keep == true), isTrue);

    final manifestFile = File('${res1.backupDir}/backup_manifest.json');
    expect(await manifestFile.exists(), isTrue);
    final manifest =
        jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
    final expectedSha = sha256.convert(List<int>.filled(64, 0)).toString();
    expect(manifest['REC0001.APM']['sha256'], expectedSha);
    expect(manifest['REC0002.APM']['sha256'], expectedSha);

    // 二次备份：命中清单跳过
    final res2 = await service.backupCardBeforeOta(
      gateway: gw,
      deviceId: 'DYJV2/TEST',
      fwVersionCode: 320,
      baseDirOverride: tmp,
    );
    expect(res2.status, PreOtaBackupStatus.completed, reason: res2.error);
    expect(res2.backedUpFiles, 0);
    expect(res2.skippedFiles, 2);
    expect(gw.downloadKeepCalls.length, 2);

    // < 320 旧固件：绝不调用破坏性 download
    final gwOld = FakeCardGateway(
      initialSnapshot: _snap(fwVersion: '0.3.17', fwVersionCode: 317),
      devices: const [_card],
      deviceFiles: const [CardFile(name: 'OLD0001.APM', size: 64)],
    );
    final resOld = await service.backupCardBeforeOta(
      gateway: gwOld,
      deviceId: 'DYJV2_OLD',
      fwVersionCode: 317,
      baseDirOverride: tmp,
    );
    expect(resOld.status, PreOtaBackupStatus.unsupportedBleReadOnly);
    expect(gwOld.downloadKeepCalls, isEmpty);
  });

  testWidgets('备份失败会阻止自动升级；手动升级页展示「跳过备份直接更新」并可显式继续', (tester) async {
    final tmp = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('rc_pre_ota_fail_'),
    ))!;
    addTearDown(() => tmp.delete(recursive: true));

    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    final gw = FakeCardGateway(
      initialSnapshot: _snap(battery: 85, charging: true),
      devices: const [_card],
      deviceFiles: const [CardFile(name: 'FAIL001.APM', size: 64)],
      mainOta: const CardOtaInfo(
        version: '0.3.20',
        versionCode: 320,
        url: 'https://ota.invalid/main_320.zip',
      ),
      wifiOta: const CardOtaInfo(
        version: '0.1.7',
        versionCode: 107,
        url: 'https://ota.invalid/wifi_107.bin',
      ),
      wifiProgress: const [
        CardProgress(stage: 'wifi', percent: 100, text: '完成'),
      ],
      postWifiOtaSnapshot: _snap(
        battery: 85,
        charging: true,
        wifiVersion: '0.1.7',
        wifiVersionCode: 107,
      ),
      progressDelay: Duration.zero,
    )..failDownloadNames = {'FAIL001.APM'};
    final diags = <String>[];
    final dev = DeviceStore(
      gateway: gw,
      agentConfig: cfg,
      preOtaBackupBaseDir: tmp,
    )..onDiagnosticError = (cat, err, {elapsedMs}) async => diags.add(cat);

    await pumpShell(tester, device: dev, agentConfig: cfg);
    await dev.connectTo(_card);
    await dev.checkFirmware();
    await tester.runAsync(() => dev.startFwUpdate());
    await tester.pump();

    expect(dev.fwStage, FwStage.failed);
    expect(dev.fwBackupError, isNotNull);
    expect(gw.callLog, isNot(contains('ota.wifi')));
    // 仅上报一次 pre_ota_backup_failed，不重复上报 ota_failed
    expect(diags, ['pre_ota_backup_failed']);

    dev.openSheet();
    dev.showView(DeviceView.upg);
    await tester.pump();
    expect(find.byKey(const Key('upg-skip-backup-btn')), findsOneWidget);

    await tester.tap(find.byKey(const Key('upg-skip-backup-btn')));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(seconds: 1));
    }
    expect(gw.callLog, contains('ota.wifi'));
    expect(dev.fwStage, FwStage.done);
  });

  testWidgets('充电自动升级门控：默认关、KV 同步、49% 拦截提示、50% 触发并遵守 6h 冷却、录音中/无 Wi-Fi 跳过', (
    tester,
  ) async {
    var clockNow = DateTime(2026, 12, 20, 12, 0, 0);
    final cfgCalls = <Map<String, dynamic>>[];
    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    expect(cfg.autoOtaOnCharge, isFalse);

    final gw = FakeCardGateway(
      initialSnapshot: _snap(battery: 85, charging: true),
      devices: const [_card],
      wifiCredentials: const [CardWifiCredential(ssid: 'Home-2.4G')],
      mainOta: const CardOtaInfo(
        version: '0.3.20',
        versionCode: 320,
        url: 'https://ota.invalid/main_320.zip',
      ),
      wifiOta: const CardOtaInfo(
        version: '0.1.7',
        versionCode: 107,
        url: 'https://ota.invalid/wifi_107.bin',
      ),
      wifiProgress: const [
        CardProgress(stage: 'wifi', percent: 100, text: '完成'),
      ],
      postWifiOtaSnapshot: _snap(
        battery: 85,
        charging: true,
        wifiVersion: '0.1.7',
        wifiVersionCode: 107,
      ),
      progressDelay: Duration.zero,
    )..onBridgeCommand = (kind, payload) async {
        if (kind == 'device.config.set' && payload != null) {
          cfgCalls.add(Map<String, dynamic>.from(payload));
        }
        return {'supported': true, 'applied': true};
      };

    final diags = <String>[];
    final dev = DeviceStore(
      gateway: gw,
      agentConfig: cfg,
      now: () => clockNow,
    )..onDiagnosticError = (cat, err, {elapsedMs}) async => diags.add(cat);
    await pumpShell(tester, device: dev, agentConfig: cfg);
    await dev.connectTo(_card);
    await dev.checkFirmware();
    await tester.pump();

    // 默认关闭：即使 85% 充电也不自动升级
    expect(gw.callLog, isNot(contains('ota.wifi')));

    // 先测 49% 充电：开启后同步 charge_ota=1，但不触发并显示等待提示
    gw.current = _snap(battery: 49, charging: true);
    await dev.refreshFromDevice();
    await cfg.setAutoOtaOnCharge(true);
    await tester.pump();
    expect(cfgCalls.last['key'], 'charge_ota');
    expect(cfgCalls.last['value'], '1');
    expect(gw.callLog, isNot(contains('ota.wifi')));
    expect(dev.isWaitingBatteryForAutoOta, isTrue);

    dev.openSheet();
    dev.showView(DeviceView.upg);
    await tester.pump();
    expect(find.byKey(const Key('fw-auto-ota-waiting-batt')), findsOneWidget);

    // 录音中即使充到 80% 也不触发
    gw.current = _snap(battery: 80, charging: true, recording: true);
    await dev.refreshFromDevice();
    await tester.pump();
    expect(gw.callLog, isNot(contains('ota.wifi')));

    // 仅 Wi-Fi 更新且无已保存 Wi-Fi：不静默失败
    await cfg.setAutoOtaOnCharge(false);
    await tester.pump();
    expect(cfgCalls.last['deleteIfEmpty'], isTrue);
    expect(cfgCalls.last['value'], '');

    // 无保存网络时开启也不触发
    gw.savedCredentials.clear();
    dev.wifiSaved = const [];
    gw.current = _snap(battery: 80, charging: true, recording: false);
    await dev.refreshFromDevice();
    await cfg.setAutoOtaOnCharge(true);
    await tester.pump();
    expect(gw.callLog, isNot(contains('ota.wifi')));

    // 配上 Wi-Fi 后，通过 POWER charging 事件达到 50% 自动触发
    gw.savedCredentials.add(const CardWifiCredential(ssid: 'Home-2.4G'));
    dev.wifiSaved = const [SavedWifi('Home-2.4G')];
    gw.current = _snap(battery: 50, charging: true);
    gw.pushRawEvent({
      'kind': 'power',
      'power': {'type': 'charging', 'charging': true, 'level': 50},
    });
    await dev.pollEventsNow();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(gw.callLog, contains('ota.wifi'));
    expect(dev.fwStage, FwStage.done);

    // 同步失败事件通过 pollEventsNow() 触发 card_sync_error 诊断回调
    gw.pushRawEvent({
      'kind': 'sync',
      'sync': {'state': 'error', 'error': 'SD文件读取失败'},
    });
    await dev.pollEventsNow();
    expect(diags, contains('card_sync_error'));

    // 6 小时冷却内再次发现同一目标不重复触发
    final wifiCountBefore = gw.callLog.where((c) => c == 'ota.wifi').length;
    gw.current = _snap(
      battery: 80,
      charging: true,
      wifiVersion: '0.1.5',
      wifiVersionCode: 105,
    );
    await dev.refreshFromDevice();
    await dev.checkFirmware();
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(gw.callLog.where((c) => c == 'ota.wifi').length, wifiCountBefore);

    // 超过 6 小时后允许重试
    clockNow = clockNow.add(const Duration(hours: 6, minutes: 1));
    await dev.checkFirmware();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 200));
    }
    expect(gw.callLog.where((c) => c == 'ota.wifi').length, wifiCountBefore + 1);
    dev.closeSheet();
    await tester.pump();
  });

  testWidgets('手动升级低电量门控：15% 拦截、25% 允许、0%（DFU 恢复模式）放行', (tester) async {
    final gw = FakeCardGateway(
      initialSnapshot: _snap(battery: 15, charging: false),
      devices: const [_card],
      mainOta: const CardOtaInfo(
        version: '0.3.21',
        versionCode: 321,
        url: 'https://ota.invalid/main_321.zip',
      ),
      wifiOta: const CardOtaInfo(
        version: '0.1.5',
        versionCode: 105,
        url: 'https://ota.invalid/wifi_105.bin',
      ),
      postMainOtaSnapshot: _snap(
        battery: 25,
        fwVersion: '0.3.21',
        fwVersionCode: 321,
      ),
      mainProgress: const [CardProgress(stage: 'dfu', percent: 100, text: '完成')],
      progressDelay: Duration.zero,
    );
    final dev = DeviceStore(gateway: gw);
    await dev.connectTo(_card);
    await dev.checkFirmware();

    await dev.startFwUpdate();
    expect(dev.fwStage, FwStage.failed);
    expect(dev.fwError, contains('20%'));
    expect(gw.callLog, isNot(contains('ota.main')));

    // 25% 允许升级
    gw.current = _snap(battery: 25, charging: false);
    await dev.refreshFromDevice();
    unawaited(dev.startFwUpdate());
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(seconds: 2));
    }
    expect(gw.callLog, contains('ota.main'));

    // DFU 恢复模式（battery == 0）绝不拦截
    final gwDfu = FakeCardGateway(
      initialSnapshot: _snap(
        battery: 0,
        hasBattery: false,
        hasOnboardStorage: false,
        name: 'DFU_DYJ',
        fwVersion: '恢复模式',
        fwVersionCode: 1,
      ),
      devices: const [
        CardDevice(id: 'dev-dfu', name: 'DFU_DYJ', rssi: -45),
        _card,
      ],
      mainOta: const CardOtaInfo(
        version: '0.3.21',
        versionCode: 321,
        url: 'https://ota.invalid/main_321.zip',
      ),
      wifiOta: const CardOtaInfo(
        version: '0.1.7',
        versionCode: 107,
        url: 'https://ota.invalid/wifi_107.bin',
      ),
      postMainOtaSnapshot: _snap(
        battery: 80,
        fwVersion: '0.3.21',
        fwVersionCode: 321,
        wifiVersion: '0.1.7',
        wifiVersionCode: 107,
      ),
      mainProgress: const [CardProgress(stage: 'dfu', percent: 100, text: '完成')],
      progressDelay: Duration.zero,
    );
    final devDfu = DeviceStore(gateway: gwDfu);
    await devDfu.connectTo(
      const CardDevice(id: 'dev-dfu', name: 'DFU_DYJ', rssi: -45),
    );
    await devDfu.checkFirmware();
    unawaited(devDfu.startFwUpdate());
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(seconds: 2));
    }
    expect(gwDfu.callLog, contains('ota.main'));
  });

  test('自动脱敏诊断上报：脱敏、零原始附件、24h 去重、尊重开关与仅本机模式', () async {
    final submittedPayloads = <String>[];
    final submittedFiles = <String>[];
    final mockClient = MockClient((request) async {
      final text = utf8.decode(request.bodyBytes, allowMalformed: true);
      submittedPayloads.add(text);
      if (text.contains('filename="raw_')) {
        submittedFiles.add('raw');
      }
      final resp = jsonEncode({'ok': true, 'id': 'fb_test_1', 'message': 'ok'});
      return http.Response.bytes(
        utf8.encode(resp),
        201,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final diagLog = AppDiagnosticsLog();
    diagLog.logError('ota', 'Authorization: Bearer secret-tok-123 failed');
    final prefs = InMemoryStore();
    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    final reporter = AutoDiagnosticsReporter(
      apiClient: FeedbackApiClient(
        baseUrl: 'https://diag.invalid',
        httpClient: mockClient,
        timeout: const Duration(seconds: 5),
      ),
      diagnosticsLog: diagLog,
      prefs: prefs,
      clock: () => DateTime(2026, 12, 20, 12, 0, 0),
    );

    // 首次上报成功且脱敏、无原始附件
    final ok1 = await reporter.reportFailure(
      category: 'ota_failed',
      errorSummary: 'Bearer super_secret_token timeout 500',
      agentConfig: cfg,
      crashStore: prefs,
    );
    expect(ok1, isTrue);
    expect(submittedPayloads.length, 1);
    expect(submittedPayloads.first, contains('"triggerSource":"auto_diag"'));
    expect(submittedPayloads.first, isNot(contains('super_secret_token')));
    expect(submittedPayloads.first, isNot(contains('secret-tok-123')));
    expect(submittedFiles, isEmpty);

    // 24h 内同指纹去重
    final okDup = await reporter.reportFailure(
      category: 'ota_failed',
      errorSummary: 'Bearer super_secret_token timeout 502',
      agentConfig: cfg,
      crashStore: prefs,
    );
    expect(okDup, isFalse);
    expect(submittedPayloads.length, 1);

    // 关闭自动上报开关后阻断
    await cfg.setAutoUploadDiagnostics(false);
    final okOff = await reporter.reportFailure(
      category: 'sync_failed',
      errorSummary: 'network down',
      agentConfig: cfg,
      crashStore: prefs,
    );
    expect(okOff, isFalse);

    // 开启自动上报但打开仅本机模式后阻断
    await cfg.setAutoUploadDiagnostics(true);
    await cfg.setLocalOnlyMode(true);
    final okLocal = await reporter.reportFailure(
      category: 'sync_failed',
      errorSummary: 'network down',
      agentConfig: cfg,
      crashStore: prefs,
    );
    expect(okLocal, isFalse);
    expect(submittedPayloads.length, 1);
  });

  testWidgets('设置页：sw-4 仍不存在，sw-auto-diag 独立切换自动诊断上报开关', (tester) async {
    final agentCfg = AgentConfigStore(store: InMemoryStore());
    await agentCfg.load();
    final settings = SettingsStore(store: InMemoryStore());
    await settings.load();

    await tester.pumpWidget(
      MaterialApp(
        theme: buildRCTheme(),
        home: Scaffold(
          body: SettingPage(
            advanced: true,
            agentConfig: agentCfg,
            settings: settings,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sw-4')), findsNothing);
    expect(agentCfg.autoUploadDiagnostics, isTrue);

    await tester.scrollUntilVisible(
      find.byKey(const Key('sw-auto-diag')),
      200,
    );
    await tester.tap(find.byKey(const Key('sw-auto-diag')));
    await tester.pump();
    expect(agentCfg.autoUploadDiagnostics, isFalse);
  });
}
