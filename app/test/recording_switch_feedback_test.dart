library;

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/services/audio/phone_mic_service.dart';
import 'package:recording_card/widgets/rc_switch.dart';

import 'support/fake_gateway.dart';
import 'support/harness.dart';

class _DelayedRecordGateway extends FakeCardGateway {
  _DelayedRecordGateway({super.initialSnapshot});

  Completer<void>? startGate;
  Completer<void>? stopGate;

  @override
  Future<void> startRecording({int? durationSecs}) async {
    startGate = Completer<void>();
    await startGate!.future;
    current = defaultSnapshot;
  }

  @override
  Future<void> stopRecording() async {
    stopGate = Completer<void>();
    await stopGate!.future;
    current = const CardSnapshot(
      batteryLevel: 85,
      isCharging: false,
      wifiOpen: false,
      recording: false,
      fwVersion: '1.0.2',
      fwVersionCode: 102,
      wifiVersion: '1.0.0',
      wifiVersionCode: 100,
      deviceName: 'DYJV2_DELAYED',
      deviceId: 'delayed-device',
    );
  }
}

class _DelayedPhoneMicBackend implements PhoneMicBackend {
  Completer<void>? startGate;
  Completer<void>? stopGate;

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
  }) async {
    startGate = Completer<void>();
    await startGate!.future;
  }

  @override
  Future<void> stopCapture() async {
    stopGate = Completer<void>();
    await stopGate!.future;
  }
}

void main() {
  testWidgets('硬件录音开关点击后立刻切位并展示「正在开启中… / 正在停止中…」', (tester) async {
    final gateway = _DelayedRecordGateway(
      initialSnapshot: const CardSnapshot(
        batteryLevel: 85,
        isCharging: false,
        wifiOpen: false,
        recording: false,
        fwVersion: '1.0.2',
        fwVersionCode: 102,
        wifiVersion: '1.0.0',
        wifiVersionCode: 100,
        deviceName: 'DYJV2_DELAYED',
        deviceId: 'delayed-device',
      ),
    );
    final device = DeviceStore(gateway: gateway);
    await pumpShell(tester, device: device);

    await tester.tap(find.byKey(const Key('hw-capsule')));
    await tester.pump();
    await tester.pump();

    expect(find.text('未录音'), findsOneWidget);

    await tester.tap(find.byKey(const Key('rec-toggle')));
    await tester.pump();

    expect(find.byKey(const ValueKey('rec-busy')), findsOneWidget);
    expect(find.text('正在开启中…'), findsOneWidget);
    final recSwitchStarting = tester.widget<RCSwitch>(
      find.descendant(
        of: find.byKey(const Key('rec-toggle')),
        matching: find.byType(RCSwitch),
      ),
    );
    expect(recSwitchStarting.on, isTrue);
    expect(recSwitchStarting.busy, isTrue);

    gateway.startGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('录音中'), findsOneWidget);

    await tester.tap(find.byKey(const Key('rec-toggle')));
    await tester.pump();

    expect(find.byKey(const ValueKey('rec-busy')), findsOneWidget);
    expect(find.text('正在停止中…'), findsOneWidget);
    final recSwitchStopping = tester.widget<RCSwitch>(
      find.descendant(
        of: find.byKey(const Key('rec-toggle')),
        matching: find.byType(RCSwitch),
      ),
    );
    expect(recSwitchStopping.on, isFalse);
    expect(recSwitchStopping.busy, isTrue);

    gateway.stopGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('未录音'), findsOneWidget);
  });

  testWidgets('本机录音开关点击后立刻展示「正在开启中… / 正在停止中…」', (tester) async {
    final gateway = FakeCardGateway(available: false);
    final micBackend = _DelayedPhoneMicBackend();
    final device = DeviceStore(gateway: gateway, phoneMicBackend: micBackend);
    await pumpShell(tester, device: device);

    await tester.tap(find.byKey(const Key('hw-capsule')));
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byKey(const Key('phone-rec-toggle')));
    await tester.pump();

    expect(find.text('正在开启中…'), findsOneWidget);
    final phoneStarting = tester.widget<RCSwitch>(
      find.descendant(
        of: find.byKey(const Key('phone-rec-toggle')),
        matching: find.byType(RCSwitch),
      ),
    );
    expect(phoneStarting.on, isTrue);

    micBackend.startGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('本机录音中'), findsOneWidget);

    await tester.tap(find.byKey(const Key('phone-rec-toggle')));
    await tester.pump();
    expect(find.text('正在停止中…'), findsOneWidget);

    micBackend.stopGate!.complete();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('使用手机麦克风'), findsOneWidget);
  });
}
