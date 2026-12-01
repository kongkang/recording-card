import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/pages/status_sheet.dart';
import 'package:recording_card/services/agent/agent_chat_controller.dart';
import 'package:recording_card/services/agent/agent_harness_worker.dart';
import 'package:recording_card/services/agent/agent_speech_service.dart';
import 'package:recording_card/services/agent/hardware_agent_task_coordinator.dart';
import 'package:recording_card/services/analysis/chat_completion.dart';
import 'package:recording_card/services/audio/live_audio_recorder.dart';
import 'package:recording_card/services/audio/phone_mic_service.dart';

import 'support/fake_gateway.dart';
import 'support/test_transitions.dart';

class _FakeSpeechBackend implements AgentSpeechBackend {
  final StreamController<AgentSpeechEvent> _ctrl =
      StreamController<AgentSpeechEvent>.broadcast();

  bool speaking = false;

  @override
  Stream<AgentSpeechEvent> get events => _ctrl.stream;

  @override
  Future<bool> startListening({String locale = 'zh-CN'}) async => true;

  @override
  Future<void> stopListening() async {}

  @override
  Future<void> speak(String text, {String locale = 'zh-CN'}) async {
    speaking = true;
    _ctrl.add(const AgentSpeechEvent(kind: 'speaking', active: true));
  }

  @override
  Future<void> stopSpeaking() async {
    if (speaking) {
      speaking = false;
      _ctrl.add(const AgentSpeechEvent(kind: 'speaking', active: false));
    }
  }

  @override
  void dispose() {
    unawaited(_ctrl.close());
  }
}

class _FakeCompletion implements ChatCompletion {
  @override
  Future<String> complete(
    List<ChatMessage> messages, {
    required String model,
    double temperature = 0.1,
    int maxTokens = 2048,
  }) async => '{"react":"","reply":"收到"}';
}

class _FakePhoneMicBackend implements PhoneMicBackend {
  @override
  Future<PhoneMicPermission> checkPermission() async =>
      PhoneMicPermission.granted;

  @override
  Future<PhoneMicPermission> requestPermission() async =>
      PhoneMicPermission.granted;

  @override
  Future<void> startCapture(
    void Function(Uint8List pcm16Mono16k) onPcm, {
    void Function(String error)? onError,
  }) async {}

  @override
  Future<void> stopCapture() async {}
}

const _dyjDevice = CardDevice(
  id: 'dyj-v1-binding-1',
  name: 'DYJ_RA6BO5',
  rssi: -55,
  kind: DeviceKind.dyjV1,
  capabilities: HardwareCapabilities.dyjV1,
);

CardSnapshot _dyjSnapshot({bool recording = false}) => CardSnapshot(
  batteryLevel: 80,
  isCharging: false,
  wifiOpen: false,
  recording: recording,
  fwVersion: '0.8.15',
  fwVersionCode: 815,
  wifiVersion: '',
  wifiVersionCode: 0,
  deviceName: 'DYJ_RA6BO5',
  deviceId: 'dyj-v1-binding-1',
  deviceKind: DeviceKind.dyjV1,
  capabilities: HardwareCapabilities.dyjV1,
);

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) break;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test('首次连接点一机 V1 默认全部 event_only：读取设备绑定但不下发无意义写入', () async {
    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    final gw = FakeCardGateway(initialSnapshot: _dyjSnapshot());
    final device = DeviceStore(gateway: gw, agentConfig: cfg);
    addTearDown(() {
      device.dispose();
      cfg.dispose();
    });

    await device.connectTo(_dyjDevice);
    await _waitUntil(() => gw.dyjButtonBindGetCalls == 1);

    expect(gw.dyjButtonBindGetCalls, 1);
    expect(gw.dyjButtonBindSetCalls, isEmpty);
    expect(gw.dyjButtonBindings['click'], 'event_only');
    expect(cfg.dyjControlsUserConfigured, isFalse);
    expect(device.dyjFirmwareBoundActionForGesture('click'), isNull);
  });

  test('把单击设为「录音」立即写入设备端 record.toggle，并可用于断连本地自录', () async {
    final backing = InMemoryStore();
    final cfg = AgentConfigStore(store: backing);
    await cfg.load();
    final gw = FakeCardGateway(initialSnapshot: _dyjSnapshot());
    final device = DeviceStore(gateway: gw, agentConfig: cfg);
    addTearDown(() {
      device.dispose();
      cfg.dispose();
    });

    await device.connectTo(_dyjDevice);
    await _waitUntil(() => gw.dyjButtonBindGetCalls == 1);

    final err = await device.applyDyjButtonAction(
      cfg,
      'click',
      HardwareButtonAction.recordToggle,
    );

    expect(err, isNull);
    expect(gw.dyjButtonBindings['click'], 'record.toggle');
    expect(gw.dyjButtonBindSetCalls, hasLength(1));
    expect(gw.dyjButtonBindSetCalls.single, {
      'gesture': 'click',
      'action': 'record.toggle',
    });
    expect(cfg.dyjClickAction, HardwareButtonAction.recordToggle);
    expect(cfg.dyjControlsUserConfigured, isTrue);
    expect(
      device.dyjFirmwareBoundActionForGesture('click'),
      HardwareButtonAction.recordToggle,
    );
    expect(device.dyjFirmwareBoundActionForGesture('double_click'), isNull);

    final reloaded = AgentConfigStore(store: backing);
    await reloaded.load();
    expect(reloaded.dyjClickAction, HardwareButtonAction.recordToggle);
    expect(reloaded.dyjControlsUserConfigured, isTrue);
    reloaded.dispose();
  });

  test('App 未个性配置时连接后回读设备端 record.toggle 到本地，不覆盖设备', () async {
    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    final gw = FakeCardGateway(
      initialSnapshot: _dyjSnapshot(),
      initialDyjButtonBindings: const {'click': 'record.toggle'},
    );
    final device = DeviceStore(gateway: gw, agentConfig: cfg);
    addTearDown(() {
      device.dispose();
      cfg.dispose();
    });

    await device.connectTo(_dyjDevice);
    await _waitUntil(
      () => cfg.dyjClickAction == HardwareButtonAction.recordToggle,
    );

    expect(gw.dyjButtonBindSetCalls, isEmpty);
    expect(cfg.dyjClickAction, HardwareButtonAction.recordToggle);
    expect(cfg.dyjControlsUserConfigured, isTrue);
    expect(
      device.dyjFirmwareBoundActionForGesture('click'),
      HardwareButtonAction.recordToggle,
    );
  });

  test('离线期间改过设置：下次连接把差异写入设备端，保留其它手势', () async {
    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    await cfg.setDyjButtonAction(
      'double_click',
      HardwareButtonAction.recordToggle,
    );

    final gw = FakeCardGateway(initialSnapshot: _dyjSnapshot());
    final device = DeviceStore(gateway: gw, agentConfig: cfg);
    addTearDown(() {
      device.dispose();
      cfg.dispose();
    });

    await device.connectTo(_dyjDevice);
    await _waitUntil(() => gw.dyjButtonBindSetCalls.isNotEmpty);

    expect(gw.dyjButtonBindSetCalls, hasLength(1));
    expect(gw.dyjButtonBindSetCalls.single, {
      'gesture': 'double_click',
      'action': 'record.toggle',
    });
    expect(gw.dyjButtonBindings['click'], 'event_only');
    expect(gw.dyjButtonBindings['double_click'], 'record.toggle');
    expect(gw.dyjButtonBindings['long_press'], 'event_only');
  });

  testWidgets('按键行为设置页说明设备端持久化，选择「录音」即写入设备', (tester) async {
    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    final gw = FakeCardGateway(initialSnapshot: _dyjSnapshot());
    final device = DeviceStore(gateway: gw, agentConfig: cfg);
    addTearDown(() {
      device.dispose();
      cfg.dispose();
    });

    await device.connectTo(_dyjDevice);
    device.openSheet();

    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: Scaffold(
          body: Stack(
            children: [StatusSheetOverlay(store: device, agentConfig: cfg)],
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byKey(const Key('btn-config')));
    await tester.pump();

    expect(find.textContaining('蓝牙断开'), findsOneWidget);

    await tester.ensureVisible(
      find.byKey(const Key('btn-cfg-double_click-record_toggle')),
    );
    await tester.tap(
      find.byKey(const Key('btn-cfg-double_click-record_toggle')),
    );
    await tester.pump();
    await tester.pump();

    expect(cfg.dyjDoubleClickAction, HardwareButtonAction.recordToggle);
    expect(gw.dyjButtonBindings['double_click'], 'record.toggle');
    expect(gw.dyjButtonBindSetCalls.single, {
      'gesture': 'double_click',
      'action': 'record.toggle',
    });
  });

  test('设备端已绑定 record.toggle 时单击只回读状态，App 不再重复翻转录音', () async {
    final dir = await Directory.systemTemp.createTemp('rc_dyj_bind_');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    DateTime fakeClock() => DateTime.fromMillisecondsSinceEpoch(2_000);

    final cfg = AgentConfigStore(store: InMemoryStore());
    await cfg.load();
    final gw = FakeCardGateway(
      initialSnapshot: _dyjSnapshot(),
      initialDyjButtonBindings: const {'click': 'record.toggle'},
    );
    final appStore = AppStore(loadPersistedState: false);
    final device = DeviceStore(gateway: gw, agentConfig: cfg);
    await device.connectTo(_dyjDevice);
    await _waitUntil(() => gw.dyjButtonBindGetCalls == 1);

    final speech = _FakeSpeechBackend();
    final completion = _FakeCompletion();
    final worker = AgentHarnessWorker(
      complete: completion.complete,
      inProcess: true,
    );
    final chat = AgentChatController(
      appStore: appStore,
      agentConfig: cfg,
      speech: speech,
      completion: completion,
      worker: worker,
      agentDirResolver: () async => '',
      clock: fakeClock,
    );
    final liveAudio = LiveAudioRecorder(
      gateway: gw,
      baseDir: dir,
      clock: fakeClock,
    );
    final coord = HardwareAgentTaskCoordinator(
      device: device,
      agentConfig: cfg,
      agentChat: chat,
      liveAudio: liveAudio,
      phoneMicBackendFactory: _FakePhoneMicBackend.new,
      clock: fakeClock,
      postSettleDelay: Duration.zero,
      transientStatusDuration: Duration.zero,
      maxVoiceTaskDuration: Duration.zero,
      transcribeSamples: (samples, {sampleRate = 16000}) async => '',
    );
    addTearDown(() async {
      await liveAudio.stop();
      coord.dispose();
      chat.dispose();
      speech.dispose();
      appStore.dispose();
      device.dispose();
      cfg.dispose();
    });

    final snapshotsBefore = gw.snapshotCalls;
    gw.pushButtonEvent(gesture: 'click', receivedAtMs: 2100);
    await device.pollEventsNow();
    await _waitUntil(() => gw.snapshotCalls > snapshotsBefore);

    expect(gw.recordCalls, isEmpty);
    expect(gw.dyjButtonBindSetCalls, isEmpty);
  });
}
