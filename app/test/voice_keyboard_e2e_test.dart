import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/services/ai/local_llm_models.dart';
import 'package:recording_card/services/ai/local_llm_service.dart';
import 'package:recording_card/services/ai/local_model_memory_guard.dart';
import 'package:recording_card/services/audio/live_audio_recorder.dart';
import 'package:recording_card/services/audio/pcm_ring_buffer.dart';
import 'package:recording_card/services/audio/phone_mic_service.dart';
import 'package:recording_card/services/keyboard/voice_keyboard_ipc.dart';
import 'package:recording_card/services/keyboard/voice_keyboard_pipeline.dart';
import 'package:recording_card/services/watch/watch_hardware_service.dart';

import 'support/fake_gateway.dart';

class _StreamingVoiceGateway extends FakeCardGateway {
  final StreamController<RealtimeAudioEvent> audioController =
      StreamController<RealtimeAudioEvent>.broadcast();

  @override
  Stream<RealtimeAudioEvent> realtimeAudio() => audioController.stream;

  @override
  Future<void> dispose() async {
    await audioController.close();
    await super.dispose();
  }
}

class _StubKeyboardLlmBackend implements LocalLlmBackend {
  _StubKeyboardLlmBackend(this.caps);
  final DeviceLlmCapabilities caps;
  int loadCalls = 0;

  @override
  Future<DeviceLlmCapabilities> probeCapabilities() async => caps;

  @override
  Future<void> loadModel({
    required String engine,
    required String? modelPath,
    required int nCtx,
    required bool useMetal,
    required bool quantizeKvQ8,
  }) async {
    loadCalls++;
  }

  @override
  Future<void> unloadModel() async {}

  @override
  Future<void> pauseAndDrain() async {}

  @override
  Stream<String> generateStream({
    required String requestId,
    required String systemPrompt,
    required String userPrompt,
    required int maxTokens,
    required double temperature,
  }) async* {
    yield '明天上午十点把端侧模型测试方案发到群里。';
  }

  @override
  Future<void> cancelGeneration(String requestId) async {}
}

Uint8List _speechPcm({required int durationMs, int sampleRate = 16000}) {
  final samples = (durationMs * sampleRate) ~/ 1000;
  final out = Uint8List(samples * 2);
  final view = ByteData.sublistView(out);
  for (var i = 0; i < samples; i++) {
    final v = (math.sin(2 * math.pi * 380 * i / sampleRate) * 10000).round();
    view.setInt16(i * 2, v, Endian.little);
  }
  return out;
}

Uint8List _silencePcm({required int durationMs, int sampleRate = 16000}) {
  return Uint8List(((durationMs * sampleRate) ~/ 1000) * 2);
}

void main() {
  test('录音卡共享时间戳输入法全链路：推流实时波形 + 找气口切片 + ASR + 小模型润色回传键盘', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_e2e_');
    addTearDown(() => root.delete(recursive: true));

    // 安装占位 GGUF 小模型，验证 iPhone 13 mini (4GB) 走本地小模型润色路径
    final smallFile = File(
      '${root.path}/models/${qwen35SmallPolishSpec.id}/${qwen35SmallPolishSpec.fileName}',
    );
    await smallFile.create(recursive: true);
    await smallFile.writeAsBytes(const [1, 2, 3, 4]);

    var nowMs = 10000;
    final gateway = _StreamingVoiceGateway();
    final recorder = LiveAudioRecorder(
      gateway: gateway,
      baseDir: root,
      sliceDuration: const Duration(minutes: 1),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(() async {
      await recorder.stop();
      recorder.dispose();
      await gateway.dispose();
    });

    final guard = LocalModelMemoryGuard();
    final backend = _StubKeyboardLlmBackend(
      const DeviceLlmCapabilities(
        platform: 'ios',
        physicalMemoryBytes: 4 * 1024 * 1024 * 1024,
        availableMemoryBytes: 1500 * 1024 * 1024,
        osMajorVersion: 18,
        machineModel: 'iPhone14,4',
        llamaRuntimeLinked: true,
      ),
    );
    final localLlm = LocalLlmService(
      backend: backend,
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    var isRecordingActive = true;
    int? capturedSamplesLen;
    final kbdPipeline = VoiceKeyboardPipelineService(
      ringBuffer: recorder.ringBuffer,
      isRecordingActive: () => isRecordingActive,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async {
        capturedSamplesLen = samples.length;
        return '嗯那个明天上午十点把端侧模型测试方案发到群里';
      },
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => '云端兜底：$raw',
      cloudReady: () => true,
      enablePolish: true,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(kbdPipeline.dispose);

    recorder.onAudioSamples = kbdPipeline.ingestLivePcmFrame;
    await recorder.start();
    gateway.audioController.add(const RealtimeAudioEvent(kind: RealtimeAudioKind.open));
    await Future<void>.delayed(const Duration(milliseconds: 10));

    // 先有一段前置静音 [10000..11200]
    nowMs = 11200;
    gateway.audioController.add(
      RealtimeAudioEvent(kind: RealtimeAudioKind.audio, pcm: _silencePcm(durationMs: 1200)),
    );
    // 开始说话 [11200..11700]，但用户到 11700ms 才在键盘点击开始！
    nowMs = 11700;
    gateway.audioController.add(
      RealtimeAudioEvent(kind: RealtimeAudioKind.audio, pcm: _speechPcm(durationMs: 500)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));

    await kbdPipeline.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 11700,
        sessionToken: 'kbd-1',
      ),
    );
    expect(kbdPipeline.isDictating, isTrue);

    // 说话继续 [11700..13900]，输入法期间实时收到波形帧
    for (var step = 0; step < 4; step++) {
      nowMs += 550;
      gateway.audioController.add(
        RealtimeAudioEvent(kind: RealtimeAudioKind.audio, pcm: _speechPcm(durationMs: 550)),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ipc.waveforms.where((w) => w.active).length, greaterThanOrEqualTo(4));
    expect(ipc.waveforms.last.bars32.length, 32);

    // 用户提前于 13900ms 松开按钮，但后半句持续到 14400ms 后才进入静音气口 [14400..15400]
    nowMs = 14400;
    gateway.audioController.add(
      RealtimeAudioEvent(kind: RealtimeAudioKind.audio, pcm: _speechPcm(durationMs: 500)),
    );
    nowMs = 15400;
    gateway.audioController.add(
      RealtimeAudioEvent(kind: RealtimeAudioKind.audio, pcm: _silencePcm(durationMs: 1000)),
    );
    await Future<void>.delayed(const Duration(milliseconds: 15));

    await kbdPipeline.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 13900,
        sessionToken: 'kbd-1',
      ),
    );

    // 验证 ±2s 找气口确实把首尾半秒都补回来了（总时长 > 3.1s，即 > 49600 采样点）
    expect(capturedSamplesLen, isNotNull);
    expect(capturedSamplesLen!, greaterThan(49600));

    final doneResult = ipc.results.last;
    expect(doneResult.status, 'done');
    expect(doneResult.sessionToken, 'kbd-1');
    expect(doneResult.text, '明天上午十点把端侧模型测试方案发到群里。');
    expect(doneResult.routeLabel, LlmExecutionRoute.localSmall.label);
    expect(backend.loadCalls, 1);

    // 紧凑机型在输入法结束后自动清空槽位防杀后台
    expect(guard.activeSlot, LocalHeavyModelSlot.none);

    // 2) 未开启录音卡时触发输入法应明确报错，不静默卡死
    isRecordingActive = false;
    await kbdPipeline.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 16000,
        sessionToken: 'kbd-2',
      ),
    );
    expect(ipc.results.last.status, 'error');
    expect(ipc.results.last.error, contains('请先在录音卡中开启录音'));
  });

  test('本机录音态下实时 PCM 接入键盘波形，从 phoneRingBuffer 切片转写润色上屏', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_phone_');
    addTearDown(() => root.delete(recursive: true));

    var nowMs = 20000;
    final phoneRing = PcmRingBuffer();
    final guard = LocalModelMemoryGuard();
    final backend = _StubKeyboardLlmBackend(
      const DeviceLlmCapabilities(
        platform: 'ios',
        physicalMemoryBytes: 8 * 1024 * 1024 * 1024,
        availableMemoryBytes: 2400 * 1024 * 1024,
        osMajorVersion: 18,
        machineModel: 'iPhone17,1',
        llamaRuntimeLinked: true,
      ),
    );
    final localLlm = LocalLlmService(
      backend: backend,
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.phoneMicLive,
        sourceLabel: '手机实时麦（录音中）',
        canStartDirectly: true,
      ),
      resolveActiveRingBuffer: () => phoneRing,
      isInForeground: () => true,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async => '用手机麦直接说话测试',
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => '手机实时麦：$raw',
      cloudReady: () => true,
      enablePolish: true,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      heartbeatInterval: Duration.zero,
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(svc.dispose);

    phoneRing.append(_silencePcm(durationMs: 800), endTimestampMs: 20800);
    nowMs = 21000;
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 21000,
        sessionToken: 'phone-1',
      ),
    );
    expect(svc.isDictating, isTrue);

    for (var i = 0; i < 3; i++) {
      nowMs += 400;
      final pcm = _speechPcm(durationMs: 400);
      phoneRing.append(pcm, endTimestampMs: nowMs);
      svc.ingestLivePcmFrame(pcm);
    }
    expect(ipc.waveforms.where((w) => w.active).length, greaterThanOrEqualTo(3));

    nowMs = 22800;
    phoneRing.append(_silencePcm(durationMs: 600), endTimestampMs: 22800);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 22200,
        sessionToken: 'phone-1',
      ),
    );

    expect(ipc.results.last.status, 'done');
    expect(ipc.results.last.audioSource, 'phone_mic_live');
    expect(ipc.results.last.text, '手机实时麦：用手机麦直接说话测试');
  });

  test('待机蓝牙支持独立实时推流时点击立即开流，松开停止并释放临时流', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_ble_temp_');
    addTearDown(() => root.delete(recursive: true));

    var nowMs = 30000;
    var tempStarted = false;
    var tempStopped = false;
    final tempCtrl = StreamController<Uint8List>();
    addTearDown(() async {
      if (!tempCtrl.isClosed) await tempCtrl.close();
    });

    final guard = LocalModelMemoryGuard();
    final localLlm = LocalLlmService(
      backend: _StubKeyboardLlmBackend(
        const DeviceLlmCapabilities(
          platform: 'ios',
          physicalMemoryBytes: 4 * 1024 * 1024 * 1024,
          availableMemoryBytes: 1500 * 1024 * 1024,
          osMajorVersion: 18,
          machineModel: 'iPhone14,4',
          llamaRuntimeLinked: true,
        ),
      ),
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.bleOnDemand,
        sourceLabel: 'DYJ V1 · 实时推流就绪',
        supportsBleRealtime: true,
        canStartDirectly: true,
      ),
      startTempBleRealtimeStream: () async {
        tempStarted = true;
        return tempCtrl.stream;
      },
      stopTempBleRealtimeStream: () async {
        tempStopped = true;
      },
      isInForeground: () => false,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async => '蓝牙实时推流测试成功',
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => '云端后台润色：$raw',
      cloudReady: () => true,
      enablePolish: true,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      heartbeatInterval: Duration.zero,
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(svc.dispose);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 30000,
        sessionToken: 'ble-1',
      ),
    );
    expect(tempStarted, isTrue);
    expect(svc.isDictating, isTrue);

    nowMs = 30800;
    tempCtrl.add(_speechPcm(durationMs: 800));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(ipc.waveforms.where((w) => w.active).length, greaterThanOrEqualTo(1));

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 30800,
        sessionToken: 'ble-1',
      ),
    );
    expect(tempStopped, isTrue);
    expect(ipc.results.last.status, 'done');
    // 后台状态自动走云端而不碰 Metal
    expect(ipc.results.last.routeLabel, '云端极速润色');
    expect(ipc.results.last.text, '云端后台润色：蓝牙实时推流测试成功');
  });

  test('仅切片设备（Watch）系统限制后台开麦时返回 needs_arm，并支持 deep-link arm 唤醒', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_arm_');
    addTearDown(() => root.delete(recursive: true));

    var armedCalled = false;
    final guard = LocalModelMemoryGuard();
    final localLlm = LocalLlmService(
      backend: _StubKeyboardLlmBackend(
        const DeviceLlmCapabilities(
          platform: 'ios',
          physicalMemoryBytes: 4 * 1024 * 1024 * 1024,
          availableMemoryBytes: 1500 * 1024 * 1024,
          osMajorVersion: 18,
          machineModel: 'iPhone14,4',
          llamaRuntimeLinked: true,
        ),
      ),
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.sliceOnlyFallback,
        sourceLabel: 'Apple Watch 仅支持切片 · 用手机麦',
        supportsBleRealtime: false,
        canStartDirectly: armedCalled,
      ),
      startTempPhoneMicCapture: (_, {onError}) async {
        throw const PhoneMicStartException(
          kind: PhoneMicErrorKind.backgroundRestricted,
          userMessage: '系统限制后台直接启用手机麦克风，请切回应用自动开启本机录音',
          osStatus: 560557684,
        );
      },
      armFromDeepLink: () async {
        armedCalled = true;
        return true;
      },
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async => '',
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => raw,
      cloudReady: () => false,
      ipc: ipc,
      heartbeatInterval: Duration.zero,
    );
    addTearDown(svc.dispose);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 40000,
        sessionToken: 'watch-1',
      ),
    );
    expect(ipc.results.last.status, 'needs_arm');
    expect(ipc.results.last.needsForegroundArm, isTrue);
    expect(ipc.states.last.phase, 'needs_arm');
    expect(ipc.states.last.canStartDirectly, isFalse);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.arm,
        timestampMs: 41000,
        sessionToken: 'deeplink-1',
        action: 'arm',
      ),
    );
    expect(armedCalled, isTrue);
    expect(ipc.states.last.phase, 'idle');
    expect(ipc.states.last.canStartDirectly, isTrue);
  });

  test('默认跳过润色直接上屏识别内容（不调 LLM / 云端），识别超时自动收口报错', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_raw_');
    addTearDown(() => root.delete(recursive: true));

    var nowMs = 50000;
    final phoneRing = PcmRingBuffer();
    final guard = LocalModelMemoryGuard();
    final backend = _StubKeyboardLlmBackend(
      const DeviceLlmCapabilities(
        platform: 'ios',
        physicalMemoryBytes: 8 * 1024 * 1024 * 1024,
        availableMemoryBytes: 2400 * 1024 * 1024,
        osMajorVersion: 18,
        machineModel: 'iPhone17,1',
        llamaRuntimeLinked: true,
      ),
    );
    final localLlm = LocalLlmService(
      backend: backend,
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    var cloudCalled = false;
    var shouldHang = false;
    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.phoneMicLive,
        sourceLabel: '手机实时麦',
        canStartDirectly: true,
      ),
      resolveActiveRingBuffer: () => phoneRing,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async {
        if (shouldHang) {
          await Future<void>.delayed(const Duration(seconds: 1));
        }
        return '原始识别结果直接上屏';
      },
      localLlm: localLlm,
      cloudPolishFallback: (raw) async {
        cloudCalled = true;
        return '云端改写：$raw';
      },
      cloudReady: () => true,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      heartbeatInterval: Duration.zero,
      transcribeTimeout: const Duration(milliseconds: 50),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(svc.dispose);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 50000,
        sessionToken: 'raw-1',
      ),
    );
    nowMs = 50600;
    phoneRing.append(_speechPcm(durationMs: 600), endTimestampMs: 50600);
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 50600,
        sessionToken: 'raw-1',
      ),
    );

    expect(ipc.results.last.status, 'done');
    expect(ipc.results.last.text, '原始识别结果直接上屏');
    expect(ipc.results.last.routeLabel, '语音直出');
    expect(backend.loadCalls, 0);
    expect(cloudCalled, isFalse);

    // 模拟 ASR 卡死：应触发 transcribeTimeout 并清晰退出处理态
    shouldHang = true;
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 51000,
        sessionToken: 'raw-timeout',
      ),
    );
    nowMs = 51600;
    phoneRing.append(_speechPcm(durationMs: 600), endTimestampMs: 51600);
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 51600,
        sessionToken: 'raw-timeout',
      ),
    );
    expect(ipc.results.last.status, 'error');
    expect(ipc.results.last.error, contains('超时'));
  });

  test('Watch 切片录音与输入法手机热麦待命互不互斥，且心跳不关闭热麦', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final micBackend = _FakePhoneMicCaptureBackend();
    final gateway = FakeCardGateway(
      initialSnapshot: const CardSnapshot(
        batteryLevel: 90,
        isCharging: false,
        wifiOpen: false,
        recording: true,
        fwVersion: 'watchOS 11',
        fwVersionCode: 100,
        wifiVersion: '',
        wifiVersionCode: 0,
        deviceName: 'Apple Watch',
        deviceId: 'apple_watch_paired',
        deviceKind: DeviceKind.appleWatch,
        capabilities: HardwareCapabilities.appleWatch,
      ),
    );
    final device = DeviceStore(
      gateway: gateway,
      phoneMicBackend: micBackend,
      autoStart: false,
    );
    addTearDown(device.dispose);

    await device.restoreLink();
    expect(device.isConnected, isTrue);
    expect(device.isRecording, isTrue);

    final ok = await device.startKeyboardStandbyMic();
    expect(ok, isTrue);
    expect(device.isKeyboardStandbyMicActive, isTrue);
    expect(micBackend.captureStartedCount, 1);

    // 模拟 Watch 刷新心跳：即使硬件处于 recording，也不能把输入法热麦待命关掉
    await device.refreshFromDevice();
    expect(device.isKeyboardStandbyMicActive, isTrue);
    expect(micBackend.captureStoppedCount, 0);

    // 热麦收到 PCM 后写入 keyboardStandbyRingBuffer 而不污染正式本机录音状态
    micBackend.emit(_speechPcm(durationMs: 300));
    expect(device.isPhoneRecording, isFalse);
    expect(device.keyboardStandbyRingBuffer.isEmpty, isFalse);

    await device.stopKeyboardStandbyMic();
    expect(device.isKeyboardStandbyMicActive, isFalse);
    expect(micBackend.captureStoppedCount, 1);
  });

  test('Watch 可达时走 watchOnDemand 独立听写上屏，绝不碰手机麦克风', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_watch_ok_');
    addTearDown(() => root.delete(recursive: true));

    final watchBackend = FakeWatchBridgeBackend();
    watchBackend.nextDictationStopResult = (
      pcm: _speechPcm(durationMs: 900),
      sampleRate: 16000,
      error: null,
    );
    final watchSvc = WatchHardwareService(backend: watchBackend);
    addTearDown(watchSvc.dispose);
    await watchSvc.setLinkEnabled(true);

    var phoneMicStarted = false;
    final guard = LocalModelMemoryGuard();
    final localLlm = LocalLlmService(
      backend: _StubKeyboardLlmBackend(
        const DeviceLlmCapabilities(
          platform: 'ios',
          physicalMemoryBytes: 6 * 1024 * 1024 * 1024,
          availableMemoryBytes: 2400 * 1024 * 1024,
          osMajorVersion: 18,
          machineModel: 'iPhone16,1',
          llamaRuntimeLinked: true,
        ),
      ),
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.watchOnDemand,
        sourceLabel: '我的手表 实时麦',
        deviceName: '我的手表',
        supportsBleRealtime: true,
        canStartDirectly: true,
      ),
      startTempPhoneMicCapture: (_, {onError}) async {
        phoneMicStarted = true;
        return true;
      },
      startWatchDictation: watchSvc.startDictation,
      stopWatchDictation: watchSvc.stopDictation,
      cancelWatchDictation: watchSvc.cancelDictation,
      watchDictationLevels: watchSvc.dictationLevels,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async {
        expect(samples.length, greaterThan(1000));
        expect(sampleRate, 16000);
        return '手表直接语音上屏测试';
      },
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => raw,
      cloudReady: () => false,
      enablePolish: false,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      heartbeatInterval: Duration.zero,
    );
    addTearDown(svc.dispose);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 60000,
        sessionToken: 'watch-1',
      ),
    );
    expect(watchBackend.startDictationCalls, 1);
    expect(phoneMicStarted, isFalse);
    expect(svc.isDictating, isTrue);

    watchBackend.emitDictationLevel(180);
    await Future<void>.delayed(Duration.zero);
    expect(svc.currentBars.last, 180);
    expect(ipc.waveforms.where((w) => w.active).length, greaterThanOrEqualTo(2));

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 61000,
        sessionToken: 'watch-1',
      ),
    );
    expect(watchBackend.stopDictationCalls, 1);
    expect(phoneMicStarted, isFalse);
    expect(ipc.results.last.status, 'done');
    expect(ipc.results.last.audioSource, 'watch_on_demand');
    expect(ipc.results.last.text, '手表直接语音上屏测试');
  });

  test('Watch 未唤醒导致 startDictation 失败时显式报错，绝不静默打开手机麦', () async {
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_watch_fail_');
    addTearDown(() => root.delete(recursive: true));

    final watchBackend = FakeWatchBridgeBackend(
      initialStatus: const WatchBridgeStatus(
        supported: true,
        paired: true,
        watchAppInstalled: true,
        reachable: false,
      ),
    );
    final watchSvc = WatchHardwareService(backend: watchBackend);
    addTearDown(watchSvc.dispose);
    await watchSvc.setLinkEnabled(true);

    var phoneMicStarted = false;
    final guard = LocalModelMemoryGuard();
    final localLlm = LocalLlmService(
      backend: _StubKeyboardLlmBackend(
        const DeviceLlmCapabilities(
          platform: 'ios',
          physicalMemoryBytes: 6 * 1024 * 1024 * 1024,
          availableMemoryBytes: 2400 * 1024 * 1024,
          osMajorVersion: 18,
          machineModel: 'iPhone16,1',
          llamaRuntimeLinked: true,
        ),
      ),
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.watchOnDemand,
        sourceLabel: '我的手表 实时麦',
        deviceName: '我的手表',
        supportsBleRealtime: true,
        canStartDirectly: true,
      ),
      startTempPhoneMicCapture: (_, {onError}) async {
        phoneMicStarted = true;
        return true;
      },
      startWatchDictation: watchSvc.startDictation,
      stopWatchDictation: watchSvc.stopDictation,
      cancelWatchDictation: watchSvc.cancelDictation,
      watchDictationLevels: watchSvc.dictationLevels,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async => '不应走到这里',
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => raw,
      cloudReady: () => false,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      heartbeatInterval: Duration.zero,
    );
    addTearDown(svc.dispose);

    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 70000,
        sessionToken: 'watch-fail',
      ),
    );
    expect(phoneMicStarted, isFalse);
    expect(svc.isDictating, isFalse);
    expect(ipc.results.last.status, 'error');
    expect(ipc.results.last.error, contains('手表未唤醒'));
  });

  test('手机临时热麦空闲超时自动释放，且用户显式本机录音不受自动释放影响', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final micBackend = _FakePhoneMicCaptureBackend();
    final device = DeviceStore(
      gateway: FakeCardGateway(),
      phoneMicBackend: micBackend,
      keyboardStandbyIdleTimeout: const Duration(milliseconds: 90),
      autoStart: false,
    );
    addTearDown(device.dispose);

    await device.startKeyboardStandbyMic();
    expect(device.isKeyboardStandbyMicActive, isTrue);
    expect(micBackend.captureStartedCount, 1);

    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(device.isKeyboardStandbyMicActive, isFalse);
    expect(micBackend.captureStoppedCount, 1);

    // 用户显式开启本机录音后，不受临时热麦空闲超时影响
    await device.startPhoneRecording();
    expect(device.isPhoneRecording, isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 160));
    expect(device.isPhoneRecording, isTrue);
  });

  test('Watch 可达或 BLE 独立实时硬件就绪时，自动释放输入法手机临时热麦', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final micBackend = _FakePhoneMicCaptureBackend();
    final watchBackend = FakeWatchBridgeBackend(
      initialStatus: const WatchBridgeStatus(
        supported: true,
        paired: true,
        watchAppInstalled: true,
        reachable: false,
      ),
    );
    final watchSvc = WatchHardwareService(backend: watchBackend);
    addTearDown(watchSvc.dispose);
    await watchSvc.setLinkEnabled(true);

    final gateway = FakeCardGateway(
      initialSnapshot: const CardSnapshot(
        batteryLevel: 85,
        isCharging: false,
        wifiOpen: false,
        recording: false,
        fwVersion: '1.0.0',
        fwVersionCode: 100,
        wifiVersion: '',
        wifiVersionCode: 0,
        deviceName: 'DYJ_V1_TEST',
        deviceId: 'dyj_v1_test',
        deviceKind: DeviceKind.dyjV1,
        capabilities: HardwareCapabilities.dyjV1,
      ),
    );
    final device = DeviceStore(
      gateway: gateway,
      watchHardware: watchSvc,
      phoneMicBackend: micBackend,
      autoStart: false,
    );
    addTearDown(device.dispose);

    await device.startKeyboardStandbyMic();
    expect(device.isKeyboardStandbyMicActive, isTrue);

    // 1) BLE 独立实时硬件上线（dyjV1）-> 自动释放手机临时热麦
    await device.restoreLink();
    await Future<void>.delayed(Duration.zero);
    expect(device.isConnected, isTrue);
    expect(device.isKeyboardStandbyMicActive, isFalse);
    expect(micBackend.captureStoppedCount, 1);

    // 2) 切换到仅 Watch 可达场景 -> Watch 恢复 reachable 后同样自动释放手机临时热麦
    final mic2 = _FakePhoneMicCaptureBackend();
    final watchOnlyDevice = DeviceStore(
      gateway: FakeCardGateway(
        initialSnapshot: const CardSnapshot(
          batteryLevel: 88,
          isCharging: false,
          wifiOpen: false,
          recording: false,
          fwVersion: 'watchOS 11',
          fwVersionCode: 100,
          wifiVersion: '',
          wifiVersionCode: 0,
          deviceName: '我的手表',
          deviceId: 'apple_watch_paired',
          deviceKind: DeviceKind.appleWatch,
          capabilities: HardwareCapabilities.appleWatch,
        ),
      ),
      watchHardware: watchSvc,
      phoneMicBackend: mic2,
      autoStart: false,
    );
    addTearDown(watchOnlyDevice.dispose);

    await watchOnlyDevice.restoreLink();
    expect(watchOnlyDevice.isWatchDictationReady, isFalse);
    await watchOnlyDevice.startKeyboardStandbyMic();
    expect(watchOnlyDevice.isKeyboardStandbyMicActive, isTrue);

    watchBackend.emitStatus(
      watchBackend.currentStatus.copyWith(reachable: true),
    );
    await Future<void>.delayed(Duration.zero);
    expect(watchOnlyDevice.isWatchDictationReady, isTrue);
    expect(watchOnlyDevice.isKeyboardStandbyMicActive, isFalse);
    expect(mic2.captureStoppedCount, 1);
  });

  test('手机临时麦说完即关：stop/cancel/release_mic 立刻关闭临时麦，显式本机录音不被误关', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await Directory.systemTemp.createTemp('rc_voice_kbd_release_');
    addTearDown(() => root.delete(recursive: true));

    final micBackend = _FakePhoneMicCaptureBackend();
    var nowMs = 80000;
    final device = DeviceStore(
      gateway: FakeCardGateway(),
      phoneMicBackend: micBackend,
      keyboardStandbyIdleTimeout: const Duration(seconds: 30),
      now: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
      autoStart: false,
    );
    addTearDown(device.dispose);

    final guard = LocalModelMemoryGuard();
    final localLlm = LocalLlmService(
      backend: _StubKeyboardLlmBackend(
        const DeviceLlmCapabilities(
          platform: 'ios',
          physicalMemoryBytes: 6 * 1024 * 1024 * 1024,
          availableMemoryBytes: 2400 * 1024 * 1024,
          osMajorVersion: 18,
          machineModel: 'iPhone16,1',
          llamaRuntimeLinked: true,
        ),
      ),
      memoryGuard: guard,
      locator: LocalLlmModelLocator(rootOverride: Directory('${root.path}/models')),
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    final ipc = InMemoryVoiceKeyboardIpc();
    addTearDown(() => ipc.dispose());

    bool? standbyActiveDuringAsr;
    final svc = VoiceKeyboardPipelineService(
      resolveCapability: () => KeyboardSourceCapability(
        kind: (device.isPhoneRecording || device.isKeyboardStandbyMicActive)
            ? KeyboardAudioSourceKind.phoneMicLive
            : KeyboardAudioSourceKind.phoneMicOnDemand,
        sourceLabel: '手机实时麦',
        canStartDirectly: true,
      ),
      resolveActiveRingBuffer: () => device.isPhoneRecording
          ? device.phoneRingBuffer
          : (device.isKeyboardStandbyMicActive
                ? device.keyboardStandbyRingBuffer
                : null),
      onReleaseKeyboardStandbyMic: device.stopKeyboardStandbyMic,
      memoryGuard: guard,
      transcribeSamples: (samples, {sampleRate = 16000}) async {
        // 验证：还没等 ASR 跑完，取出样本后临时手机麦就已经立刻关掉了（橙灯即刻熄灭）
        standbyActiveDuringAsr = device.isKeyboardStandbyMicActive;
        return '用完即关成功';
      },
      localLlm: localLlm,
      cloudPolishFallback: (raw) async => raw,
      cloudReady: () => false,
      enablePolish: false,
      ipc: ipc,
      trailingSettleWait: Duration.zero,
      waveformPushInterval: Duration.zero,
      heartbeatInterval: Duration.zero,
      clock: () => DateTime.fromMillisecondsSinceEpoch(nowMs),
    );
    addTearDown(svc.dispose);

    // 1) 临时麦说完 stop -> 立即停止并释放 AVAudioEngine
    await device.startKeyboardStandbyMic();
    expect(device.isKeyboardStandbyMicActive, isTrue);
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 80000,
        sessionToken: 'rel-stop',
      ),
    );
    nowMs = 80800;
    micBackend.emit(_speechPcm(durationMs: 800));
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.stop,
        timestampMs: 80800,
        sessionToken: 'rel-stop',
      ),
    );
    expect(standbyActiveDuringAsr, isFalse);
    expect(device.isKeyboardStandbyMicActive, isFalse);
    expect(micBackend.captureStoppedCount, 1);
    expect(ipc.results.last.text, '用完即关成功');

    // 2) cancel 同样立即关闭临时手机麦
    await device.startKeyboardStandbyMic();
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.start,
        timestampMs: 81000,
        sessionToken: 'rel-cancel',
      ),
    );
    await svc.handleCommandNow(
      const KeyboardTimestampCommand(
        type: VoiceKeyboardCommandType.cancel,
        timestampMs: 81200,
        sessionToken: 'rel-cancel',
      ),
    );
    expect(device.isKeyboardStandbyMicActive, isFalse);
    expect(micBackend.captureStoppedCount, 2);

    // 3) 键盘右上角「手机麦 ×」显式 release_mic 指令立刻关闭临时麦
    await device.startKeyboardStandbyMic();
    expect(device.isKeyboardStandbyMicActive, isTrue);
    final relCmd = KeyboardTimestampCommand.fromMap({
      'type': 'release_mic',
      'timestampMs': 82000,
      'sessionToken': 'rel-manual',
    });
    expect(relCmd.type, VoiceKeyboardCommandType.releaseMic);
    expect(relCmd.toJson()['type'], 'release_mic');
    await svc.handleCommandNow(relCmd);
    expect(device.isKeyboardStandbyMicActive, isFalse);
    expect(micBackend.captureStoppedCount, 3);

    // 4) 若用户主动开启了「本机录音」，即使发 stop/release_mic 也不应关掉用户的本机录音
    await device.startPhoneRecording();
    expect(device.isPhoneRecording, isTrue);
    await svc.handleCommandNow(relCmd);
    expect(device.isPhoneRecording, isTrue);
    expect(micBackend.captureStoppedCount, 3);
    await device.stopPhoneRecording();
  });
}

class _FakePhoneMicCaptureBackend implements PhoneMicBackend {
  int captureStartedCount = 0;
  int captureStoppedCount = 0;
  void Function(Uint8List pcm16Mono16k)? _onPcm;

  void emit(Uint8List pcm) => _onPcm?.call(pcm);

  @override
  Future<PhoneMicPermission> checkPermission() async => PhoneMicPermission.granted;

  @override
  Future<PhoneMicPermission> requestPermission() async => PhoneMicPermission.granted;

  @override
  Future<void> startCapture(
    void Function(Uint8List pcm16Mono16k) onPcm, {
    void Function(String error)? onError,
  }) async {
    captureStartedCount++;
    _onPcm = onPcm;
  }

  @override
  Future<void> stopCapture() async {
    captureStoppedCount++;
    _onPcm = null;
  }
}
