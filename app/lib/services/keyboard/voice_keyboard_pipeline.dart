/// 录音卡语音输入法主应用侧管线：
///
/// 1. 自动识别当前音频源与实时能力：
///    - 硬件正在连续录音（BLE 实时流）：零延迟复用现有环形缓冲 + 推送 ~15Hz 波形；
///    - 支持独立实时流但待机的 BLE 硬件（如点一机/Omi/A1/键盘 V2.1）：点击输入法时**立即下发 BLE 实时推流**；
///    - 本机热麦待命 / 手机本机录音进行中：直接复用内存环形缓冲与实时波形（与 Watch 互不打架）；
///    - 仅支持文件切片的设备（如 Apple Watch / 飞书 D3200）且未开启热麦待命：显式提示一键开启手机麦待命。
/// 2. 结束时保留短暂尾音窗口，优先按 ±2s 能量找气口切片，未命中时兜底直接截取时间窗，确保短句必出字；
/// 3. 默认跳过耗时润色（`enablePolish: false`），ASR 转完立即上屏；`transcribeTimeout` 防后台识别卡死。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../ai/local_llm_models.dart';
import '../ai/local_llm_service.dart';
import '../ai/local_model_memory_guard.dart';
import '../audio/pcm_ring_buffer.dart';
import '../audio/phone_mic_service.dart';
import 'breath_boundary_snapper.dart';
import 'voice_keyboard_ipc.dart';

typedef KeyboardTranscribeFn = Future<String> Function(
  Float32List samples, {
  int sampleRate,
});

typedef KeyboardCloudPolishFn = Future<String> Function(String rawText);

enum KeyboardAudioSourceKind {
  bleLive('ble_live'),
  bleOnDemand('ble_on_demand'),
  watchOnDemand('watch_on_demand'),
  phoneMicLive('phone_mic_live'),
  phoneMicOnDemand('phone_mic_on_demand'),
  sliceOnlyFallback('slice_only_fallback'),
  none('none');

  const KeyboardAudioSourceKind(this.wireValue);
  final String wireValue;
}

class KeyboardSourceCapability {
  const KeyboardSourceCapability({
    required this.kind,
    required this.sourceLabel,
    this.deviceName = '',
    this.supportsBleRealtime = false,
    this.canStartDirectly = true,
  });

  final KeyboardAudioSourceKind kind;
  final String sourceLabel;
  final String deviceName;
  final bool supportsBleRealtime;
  final bool canStartDirectly;
}

class VoiceKeyboardPipelineService extends ChangeNotifier {
  VoiceKeyboardPipelineService({
    PcmRingBuffer? ringBuffer,
    bool Function()? isRecordingActive,
    KeyboardSourceCapability Function()? resolveCapability,
    PcmRingBuffer? Function()? resolveActiveRingBuffer,
    int? Function()? lastPcmAtMsResolver,
    Future<Stream<Uint8List>?> Function()? startTempBleRealtimeStream,
    Future<void> Function()? stopTempBleRealtimeStream,
    Future<bool> Function(
      void Function(Uint8List pcm) onPcm, {
      void Function(String error)? onError,
    })?
    startTempPhoneMicCapture,
    Future<void> Function()? stopTempPhoneMicCapture,
    Future<bool> Function()? armFromDeepLink,
    bool Function()? isInForeground,
    Future<({bool ok, String? error})> Function(String requestId)?
    startWatchDictation,
    Future<({Uint8List? pcm, int sampleRate, String? error})> Function(
      String requestId,
    )?
    stopWatchDictation,
    Future<void> Function(String requestId)? cancelWatchDictation,
    Stream<int>? watchDictationLevels,
    void Function()? onKeyboardActivity,
    Future<void> Function()? onReleaseKeyboardStandbyMic,
    required LocalModelMemoryGuard memoryGuard,
    required KeyboardTranscribeFn transcribeSamples,
    required LocalLlmService localLlm,
    required KeyboardCloudPolishFn cloudPolishFallback,
    required bool Function() cloudReady,
    required VoiceKeyboardIpcTransport ipc,
    BreathBoundarySnapper snapper = const BreathBoundarySnapper(),
    Duration trailingSettleWait = const Duration(milliseconds: 350),
    Duration waveformPushInterval = const Duration(milliseconds: 66),
    Duration heartbeatInterval = const Duration(seconds: 2),
    Duration transcribeTimeout = const Duration(seconds: 12),
    bool enablePolish = false,
    List<String> Function()? hotwordsResolver,
    DateTime Function()? clock,
  }) : _legacyRingBuffer = ringBuffer,
       _legacyIsRecordingActive = isRecordingActive,
       _resolveCapability = resolveCapability,
       _resolveActiveRingBuffer = resolveActiveRingBuffer,
       _lastPcmAtMsResolver = lastPcmAtMsResolver,
       _startTempBleRealtimeStream = startTempBleRealtimeStream,
       _stopTempBleRealtimeStream = stopTempBleRealtimeStream,
       _startTempPhoneMicCapture = startTempPhoneMicCapture,
       _stopTempPhoneMicCapture = stopTempPhoneMicCapture,
       _armFromDeepLink = armFromDeepLink,
       _isInForeground = isInForeground ?? (() => true),
       _startWatchDictation = startWatchDictation,
       _stopWatchDictation = stopWatchDictation,
       _cancelWatchDictation = cancelWatchDictation,
       _watchDictationLevels = watchDictationLevels,
       _onKeyboardActivity = onKeyboardActivity,
       _onReleaseKeyboardStandbyMic = onReleaseKeyboardStandbyMic,
       _memoryGuard = memoryGuard,
       _transcribeSamples = transcribeSamples,
       _localLlm = localLlm,
       _cloudPolishFallback = cloudPolishFallback,
       _cloudReady = cloudReady,
       _ipc = ipc,
       _snapper = snapper,
       _trailingSettleWait = trailingSettleWait,
       _waveformPushInterval = waveformPushInterval,
       _heartbeatInterval = heartbeatInterval,
       _transcribeTimeout = transcribeTimeout,
       _enablePolish = enablePolish,
       _hotwordsResolver = hotwordsResolver,
       _clock = clock ?? DateTime.now {
    _cmdSub = _ipc.commands.listen(_onCommand);
    if (_heartbeatInterval > Duration.zero) {
      _heartbeatTimer = Timer.periodic(
        _heartbeatInterval,
        (_) => unawaited(publishHostState()),
      );
      scheduleMicrotask(() {
        if (!_disposed) {
          unawaited(publishHostState());
        }
      });
    }
  }

  final PcmRingBuffer? _legacyRingBuffer;
  final bool Function()? _legacyIsRecordingActive;
  final KeyboardSourceCapability Function()? _resolveCapability;
  final PcmRingBuffer? Function()? _resolveActiveRingBuffer;
  final int? Function()? _lastPcmAtMsResolver;
  final Future<Stream<Uint8List>?> Function()? _startTempBleRealtimeStream;
  final Future<void> Function()? _stopTempBleRealtimeStream;
  final Future<bool> Function(
    void Function(Uint8List pcm) onPcm, {
    void Function(String error)? onError,
  })?
  _startTempPhoneMicCapture;
  final Future<void> Function()? _stopTempPhoneMicCapture;
  final Future<bool> Function()? _armFromDeepLink;
  final bool Function() _isInForeground;
  final Future<({bool ok, String? error})> Function(String requestId)?
  _startWatchDictation;
  final Future<({Uint8List? pcm, int sampleRate, String? error})> Function(
    String requestId,
  )?
  _stopWatchDictation;
  final Future<void> Function(String requestId)? _cancelWatchDictation;
  final Stream<int>? _watchDictationLevels;
  final void Function()? _onKeyboardActivity;
  final Future<void> Function()? _onReleaseKeyboardStandbyMic;
  final LocalModelMemoryGuard _memoryGuard;
  final KeyboardTranscribeFn _transcribeSamples;
  final LocalLlmService _localLlm;
  final KeyboardCloudPolishFn _cloudPolishFallback;
  final bool Function() _cloudReady;
  final VoiceKeyboardIpcTransport _ipc;
  final BreathBoundarySnapper _snapper;
  final Duration _trailingSettleWait;
  final Duration _waveformPushInterval;
  final Duration _heartbeatInterval;
  final Duration _transcribeTimeout;
  final bool _enablePolish;
  final List<String> Function()? _hotwordsResolver;
  final DateTime Function() _clock;

  final PcmRingBuffer _tempRingBuffer = PcmRingBuffer();
  StreamSubscription<KeyboardTimestampCommand>? _cmdSub;
  StreamSubscription<Uint8List>? _tempBleSub;
  StreamSubscription<int>? _watchLevelSub;
  Timer? _heartbeatTimer;
  Future<void> _serial = Future<void>.value();
  LocalLlmRoutingOverride polishOverride = LocalLlmRoutingOverride.auto;

  bool _active = false;
  String _phase = 'idle';
  String _sessionToken = '';
  int _tStartMs = 0;
  bool _usedTempBle = false;
  bool _usedTempPhoneMic = false;
  bool _usedWatchDictation = false;
  String _watchDictationId = '';
  PcmRingBuffer? _sessionRingBuffer;
  KeyboardSourceCapability _activeCap = const KeyboardSourceCapability(
    kind: KeyboardAudioSourceKind.none,
    sourceLabel: '未就绪',
    canStartDirectly: false,
  );
  final List<int> _bars32 = List<int>.filled(32, 0);
  double _currentAudioLevel = 0.0;
  int _lastWavePushMs = 0;
  int _lastStateLevelPushMs = 0;
  bool _disposed = false;

  bool get isDictating => _active;
  List<int> get currentBars => List.unmodifiable(_bars32);
  bool get enablePolish => _enablePolish;

  KeyboardSourceCapability currentCapability() {
    final resolver = _resolveCapability;
    if (resolver != null) return resolver();
    final active = _legacyIsRecordingActive?.call() ?? false;
    if (active && _legacyRingBuffer != null) {
      return const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.bleLive,
        sourceLabel: '录音卡实时流',
        supportsBleRealtime: true,
        canStartDirectly: true,
      );
    }
    return const KeyboardSourceCapability(
      kind: KeyboardAudioSourceKind.none,
      sourceLabel: '请先开启录音',
      supportsBleRealtime: false,
      canStartDirectly: false,
    );
  }

  Future<void> publishHostState({
    String? phaseOverride,
    bool? canStartDirectlyOverride,
  }) async {
    if (_disposed) return;
    final cap = currentCapability();
    await _ipc.publishState(
      KeyboardHostState(
        ready: true,
        phase: phaseOverride ?? _phase,
        audioSource: cap.kind.wireValue,
        sourceLabel: cap.sourceLabel,
        canStartDirectly: canStartDirectlyOverride ?? cap.canStartDirectly,
        supportsBleRealtime: cap.supportsBleRealtime,
        deviceName: cap.deviceName,
        audioLevel: _active ? _currentAudioLevel : 0.0,
        lastPcmAtMs: _lastPcmAtMsResolver?.call() ?? 0,
        updatedAtMs: _clock().millisecondsSinceEpoch,
      ),
    );
  }

  /// 供 `LiveAudioRecorder.onAudioSamples` / `DeviceStore.onPhonePcmSamples` 调用：
  /// 仅在键盘激活听写期间计算实时波形电平与连续 RMS，并节流推送给键盘扩展。
  void ingestLivePcmFrame(Uint8List pcm16le) {
    if (!_active || pcm16le.length < 2) return;
    final nowMs = _clock().millisecondsSinceEpoch;
    final rms = _computeNormalizedRms(pcm16le);
    _currentAudioLevel = (rms * 4.5).clamp(0.0, 1.0);

    if (_waveformPushInterval > Duration.zero &&
        nowMs - _lastWavePushMs < _waveformPushInterval.inMilliseconds) {
      return;
    }
    _pushWaveLevelByte((rms * 900).round().clamp(4, 255), nowMs: nowMs);
  }

  void _ingestWatchLevelByte(int levelByte) {
    if (!_active || !_usedWatchDictation) return;
    final clamped = levelByte.clamp(4, 255);
    _currentAudioLevel = (clamped / 255.0).clamp(0.0, 1.0);
    _pushWaveLevelByte(clamped, nowMs: _clock().millisecondsSinceEpoch);
  }

  void _pushWaveLevelByte(int levelByte, {required int nowMs}) {
    _lastWavePushMs = nowMs;
    for (var i = 0; i < 31; i++) {
      _bars32[i] = _bars32[i + 1];
    }
    _bars32[31] = levelByte;

    unawaited(
      _ipc.publishWaveform(
        active: true,
        bars32: List<int>.of(_bars32),
        timestampMs: nowMs,
      ),
    );
    if (nowMs - _lastStateLevelPushMs >= 100) {
      _lastStateLevelPushMs = nowMs;
      unawaited(publishHostState(phaseOverride: 'recording'));
    }
    notifyListeners();
  }

  static double _computeNormalizedRms(Uint8List pcm16le) {
    final samples = pcm16le.length ~/ 2;
    if (samples <= 0) return 0.0;
    final step = math.max(1, samples ~/ 160);
    final view = ByteData.sublistView(pcm16le);
    var sumSq = 0.0;
    var count = 0;
    for (var i = 0; i < samples; i += step) {
      final v = view.getInt16(i * 2, Endian.little) / 32768.0;
      sumSq += v * v;
      count++;
    }
    return count > 0 ? math.sqrt(sumSq / count) : 0.0;
  }

  void _onCommand(KeyboardTimestampCommand cmd) {
    _serial = _serial.then((_) => _handleCommand(cmd)).catchError((Object e) {
      debugPrint('[voice-kbd] 处理键盘命令异常：$e');
    });
  }

  Future<void> handleCommandNow(KeyboardTimestampCommand cmd) =>
      _handleCommand(cmd);

  Future<void> _stopTempCaptures() async {
    final watchSub = _watchLevelSub;
    _watchLevelSub = null;
    if (watchSub != null) {
      try {
        await watchSub.cancel();
      } on Object catch (_) {}
    }
    final sub = _tempBleSub;
    _tempBleSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } on Object catch (_) {}
    }
    if (_usedTempBle) {
      _usedTempBle = false;
      try {
        await _stopTempBleRealtimeStream?.call();
      } on Object catch (_) {}
    }
    if (_usedTempPhoneMic) {
      _usedTempPhoneMic = false;
      try {
        await _stopTempPhoneMicCapture?.call();
      } on Object catch (_) {}
    }
  }

  void _ingestTempChunk(Uint8List pcm16le) {
    if (pcm16le.length < 2) return;
    final evenLen = pcm16le.length & ~1;
    final aligned = evenLen == pcm16le.length
        ? pcm16le
        : Uint8List.sublistView(pcm16le, 0, evenLen);
    _tempRingBuffer.append(
      aligned,
      endTimestampMs: _clock().millisecondsSinceEpoch,
    );
    ingestLivePcmFrame(aligned);
  }

  Future<bool> _tryStartPhoneMicTemp(String sessionToken) async {
    final startMic = _startTempPhoneMicCapture;
    if (startMic == null) {
      return false;
    }
    try {
      _tempRingBuffer.clear();
      final ok = await startMic(
        _ingestTempChunk,
        onError: (err) {
          debugPrint('[voice-kbd] 临时手机麦采集异常：$err');
        },
      );
      if (ok) {
        _usedTempPhoneMic = true;
        _sessionRingBuffer = _tempRingBuffer;
        return true;
      }
      return false;
    } on Object catch (e) {
      final parsed = PhoneMicStartException.tryParse(e);
      if (parsed != null &&
          (parsed.kind == PhoneMicErrorKind.backgroundRestricted ||
              parsed.kind == PhoneMicErrorKind.permissionDenied)) {
        _phase = 'needs_arm';
        await _ipc.publishResult(
          KeyboardDictationResult(
            status: 'needs_arm',
            sessionToken: sessionToken,
            error: parsed.userMessage,
            audioSource: _activeCap.kind.wireValue,
            needsForegroundArm: true,
          ),
        );
        await publishHostState(
          phaseOverride: 'needs_arm',
          canStartDirectlyOverride: false,
        );
        return false;
      }
      await _ipc.publishResult(
        KeyboardDictationResult(
          status: 'error',
          sessionToken: sessionToken,
          error: parsed?.userMessage ?? '无法开启手机麦克风：$e',
          audioSource: _activeCap.kind.wireValue,
        ),
      );
      return false;
    }
  }

  static Float32List _pcm16ToFloat32(Uint8List pcm16le) {
    final samples = pcm16le.length ~/ 2;
    final out = Float32List(samples);
    final view = ByteData.sublistView(pcm16le);
    for (var i = 0; i < samples; i++) {
      out[i] = view.getInt16(i * 2, Endian.little) / 32768.0;
    }
    return out;
  }

  Future<void> _publishDictationError(
    String sessionToken,
    String error, {
    int? pipelineStartMs,
  }) async {
    _phase = 'error';
    await _ipc.publishResult(
      KeyboardDictationResult(
        status: 'error',
        sessionToken: sessionToken,
        error: error,
        audioSource: _activeCap.kind.wireValue,
        elapsedMs: pipelineStartMs == null
            ? 0
            : _clock().millisecondsSinceEpoch - pipelineStartMs,
      ),
    );
    _phase = 'idle';
    await publishHostState(phaseOverride: 'idle');
  }

  Future<void> _handleCommand(KeyboardTimestampCommand cmd) async {
    if (_disposed) return;
    switch (cmd.type) {
      case VoiceKeyboardCommandType.arm:
        if (_armFromDeepLink != null) {
          await _armFromDeepLink();
        }
        _phase = 'idle';
        await publishHostState(phaseOverride: 'idle');
        await _ipc.publishResult(
          KeyboardDictationResult(
            status: 'idle',
            sessionToken: cmd.sessionToken,
            audioSource: currentCapability().kind.wireValue,
          ),
        );
        notifyListeners();

      case VoiceKeyboardCommandType.start:
        _onKeyboardActivity?.call();
        await _stopTempCaptures();
        _usedWatchDictation = false;
        _watchDictationId = '';
        final cap = currentCapability();
        _activeCap = cap;
        _sessionRingBuffer = null;

        if (cap.kind == KeyboardAudioSourceKind.none) {
          _active = false;
          _phase = 'error';
          await _ipc.publishResult(
            KeyboardDictationResult(
              status: 'error',
              sessionToken: cmd.sessionToken,
              error: '请先在录音卡中开启录音后再使用语音输入法',
              audioSource: cap.kind.wireValue,
            ),
          );
          await publishHostState(phaseOverride: 'error');
          return;
        }

        if (cap.kind == KeyboardAudioSourceKind.bleLive ||
            cap.kind == KeyboardAudioSourceKind.phoneMicLive) {
          final liveRing = _resolveActiveRingBuffer?.call() ?? _legacyRingBuffer;
          if (liveRing == null) {
            _active = false;
            _phase = 'error';
            await _ipc.publishResult(
              KeyboardDictationResult(
                status: 'error',
                sessionToken: cmd.sessionToken,
                error: '实时音频缓冲区未就绪，请重试',
                audioSource: cap.kind.wireValue,
              ),
            );
            await publishHostState(phaseOverride: 'error');
            return;
          }
          _sessionRingBuffer = liveRing;
        } else if (cap.kind == KeyboardAudioSourceKind.bleOnDemand) {
          final startBle = _startTempBleRealtimeStream;
          Stream<Uint8List>? stream;
          if (startBle != null) {
            try {
              stream = await startBle();
            } on Object catch (e) {
              debugPrint('[voice-kbd] BLE 实时推流开启失败，尝试手机麦回退：$e');
              stream = null;
            }
          }
          if (stream != null) {
            _tempRingBuffer.clear();
            _usedTempBle = true;
            _sessionRingBuffer = _tempRingBuffer;
            _tempBleSub = stream.listen(
              _ingestTempChunk,
              onError: (Object e) {
                debugPrint('[voice-kbd] BLE 实时流异常：$e');
              },
            );
          } else {
            final micOk = await _tryStartPhoneMicTemp(cmd.sessionToken);
            if (!micOk) {
              _active = false;
              return;
            }
          }
        } else if (cap.kind == KeyboardAudioSourceKind.watchOnDemand) {
          final startWatch = _startWatchDictation;
          if (startWatch == null) {
            _active = false;
            _phase = 'error';
            await _ipc.publishResult(
              KeyboardDictationResult(
                status: 'error',
                sessionToken: cmd.sessionToken,
                error: '手表听写服务未就绪',
                audioSource: cap.kind.wireValue,
              ),
            );
            await publishHostState(phaseOverride: 'error');
            return;
          }
          final reqId = cmd.sessionToken.isNotEmpty
              ? cmd.sessionToken
              : 'watch_${_clock().millisecondsSinceEpoch}';
          final res = await startWatch(reqId);
          if (!res.ok) {
            _active = false;
            _phase = 'error';
            await _ipc.publishResult(
              KeyboardDictationResult(
                status: 'error',
                sessionToken: cmd.sessionToken,
                error: res.error ?? '手表未唤醒，请抬腕点亮手表后再试',
                audioSource: cap.kind.wireValue,
              ),
            );
            await publishHostState(phaseOverride: 'error');
            return;
          }
          _usedWatchDictation = true;
          _watchDictationId = reqId;
          _watchLevelSub = _watchDictationLevels?.listen(_ingestWatchLevelByte);
        } else {
          // phoneMicOnDemand 或 sliceOnlyFallback（飞书 D3200 / 未唤醒手表经引导开启手机麦）
          final micOk = await _tryStartPhoneMicTemp(cmd.sessionToken);
          if (!micOk) {
            _active = false;
            return;
          }
        }

        _active = true;
        _phase = 'recording';
        _sessionToken = cmd.sessionToken;
        _tStartMs = cmd.timestampMs;
        _lastWavePushMs = 0;
        _lastStateLevelPushMs = 0;
        _currentAudioLevel = 0.05;
        _bars32.fillRange(0, 32, 8);
        await _ipc.publishWaveform(
          active: true,
          bars32: List<int>.of(_bars32),
          timestampMs: cmd.timestampMs,
        );
        await _ipc.publishResult(
          KeyboardDictationResult(
            status: 'recording',
            sessionToken: _sessionToken,
            audioSource: _activeCap.kind.wireValue,
          ),
        );
        await publishHostState(phaseOverride: 'recording');
        notifyListeners();

      case VoiceKeyboardCommandType.releaseMic:
        _active = false;
        _phase = 'idle';
        _currentAudioLevel = 0.0;
        _sessionRingBuffer = null;
        if (_usedWatchDictation) {
          final reqId = _watchDictationId;
          _usedWatchDictation = false;
          _watchDictationId = '';
          unawaited(_cancelWatchDictation?.call(reqId));
        }
        await _stopTempCaptures();
        try {
          await _onReleaseKeyboardStandbyMic?.call();
        } on Object catch (_) {}
        _bars32.fillRange(0, 32, 0);
        await _ipc.publishWaveform(
          active: false,
          bars32: List<int>.of(_bars32),
          timestampMs: cmd.timestampMs,
        );
        await _ipc.publishResult(
          KeyboardDictationResult(
            status: 'idle',
            sessionToken: cmd.sessionToken.isNotEmpty
                ? cmd.sessionToken
                : _sessionToken,
            audioSource: currentCapability().kind.wireValue,
          ),
        );
        await publishHostState(phaseOverride: 'idle');
        notifyListeners();

      case VoiceKeyboardCommandType.cancel:
        _active = false;
        _phase = 'idle';
        _currentAudioLevel = 0.0;
        _sessionRingBuffer = null;
        if (_usedWatchDictation) {
          final reqId = _watchDictationId;
          _usedWatchDictation = false;
          _watchDictationId = '';
          unawaited(_cancelWatchDictation?.call(reqId));
        }
        await _stopTempCaptures();
        try {
          await _onReleaseKeyboardStandbyMic?.call();
        } on Object catch (_) {}
        _bars32.fillRange(0, 32, 0);
        await _ipc.publishWaveform(
          active: false,
          bars32: List<int>.of(_bars32),
          timestampMs: cmd.timestampMs,
        );
        await _ipc.publishResult(
          KeyboardDictationResult(
            status: 'idle',
            sessionToken: cmd.sessionToken.isNotEmpty
                ? cmd.sessionToken
                : _sessionToken,
            audioSource: _activeCap.kind.wireValue,
          ),
        );
        await publishHostState(phaseOverride: 'idle');
        notifyListeners();

      case VoiceKeyboardCommandType.stop:
        if (!_active && cmd.sessionToken != _sessionToken) return;
        _active = false;
        _phase = 'processing';
        _currentAudioLevel = 0.0;
        final token = cmd.sessionToken.isNotEmpty
            ? cmd.sessionToken
            : _sessionToken;
        final tStart = _tStartMs;
        final tEnd = cmd.timestampMs >= tStart ? cmd.timestampMs : tStart;
        final pipelineStartMs = _clock().millisecondsSinceEpoch;
        final wasWatch = _usedWatchDictation;
        final watchReqId = _watchDictationId;
        _usedWatchDictation = false;
        _watchDictationId = '';
        final ring =
            _sessionRingBuffer ??
            _resolveActiveRingBuffer?.call() ??
            _legacyRingBuffer;
        _sessionRingBuffer = null;

        _bars32.fillRange(0, 32, 0);
        await _ipc.publishWaveform(
          active: false,
          bars32: List<int>.of(_bars32),
          timestampMs: tEnd,
        );
        await _ipc.publishResult(
          KeyboardDictationResult(
            status: 'processing',
            sessionToken: token,
            audioSource: _activeCap.kind.wireValue,
          ),
        );
        await publishHostState(phaseOverride: 'processing');
        notifyListeners();

        late final Float32List samplesToTranscribe;
        late final int sampleRateToTranscribe;

        if (wasWatch) {
          await _stopTempCaptures();
          final stopWatch = _stopWatchDictation;
          if (stopWatch == null) {
            await _publishDictationError(
              token,
              '手表听写服务未就绪',
              pipelineStartMs: pipelineStartMs,
            );
            return;
          }
          try {
            final res = await stopWatch(watchReqId).timeout(const Duration(seconds: 12));
            if (res.pcm == null || res.pcm!.length < 2) {
              await _publishDictationError(
                token,
                res.error ?? '未采集到手表语音，请靠近手表再试',
                pipelineStartMs: pipelineStartMs,
              );
              return;
            }
            samplesToTranscribe = _pcm16ToFloat32(res.pcm!);
            sampleRateToTranscribe = res.sampleRate;
          } on TimeoutException {
            await _publishDictationError(
              token,
              '手表语音回传超时，请靠近手表重试',
              pipelineStartMs: pipelineStartMs,
            );
            return;
          } on Object catch (e) {
            await _publishDictationError(
              token,
              '手表语音获取失败：$e',
              pipelineStartMs: pipelineStartMs,
            );
            return;
          }
        } else {
          // 给蓝牙尾部音频与后气口留短暂到达窗口，再释放临时采集链路
          if (_trailingSettleWait > Duration.zero) {
            await Future<void>.delayed(_trailingSettleWait);
          }
          await _stopTempCaptures();

          if (ring == null || ring.isEmpty) {
            try {
              await _onReleaseKeyboardStandbyMic?.call();
            } on Object catch (_) {}
            await _publishDictationError(
              token,
              '这段时间窗内未获取到有效录音音频',
              pipelineStartMs: pipelineStartMs,
            );
            return;
          }

          // 时钟微偏校正：若 tEnd 超出最新缓冲尾时间戳，钳位以防切空
          final latestMs = ring.latestTimestampMs;
          final effEnd = (latestMs > 0 && tEnd > latestMs + 200) ? latestMs : tEnd;
          final effStart = math.min(tStart, effEnd > 200 ? effEnd - 200 : effEnd);

          var slice = _snapper.snapAndSlice(
            ring,
            tStartMs: effStart,
            tEndMs: effEnd,
            maxSearchMs: 2000,
          )?.slice;
          if (slice == null) {
            final fallbackSlice = ring.slice(
              startMs: effStart,
              endMs: effEnd,
              preRollMs: 300,
              postRollMs: 400,
            );
            if (fallbackSlice != null && fallbackSlice.durationMs >= 150) {
              slice = fallbackSlice;
            }
          }
          // 「说完即关」：已从内存切片拿到音频样本后，立即释放临时手机麦并熄灭系统橙色灯（正式本机录音不受影响）
          try {
            await _onReleaseKeyboardStandbyMic?.call();
          } on Object catch (_) {}

          if (slice == null) {
            await _publishDictationError(
              token,
              '这段时间窗内未获取到有效录音音频',
              pipelineStartMs: pipelineStartMs,
            );
            return;
          }
          samplesToTranscribe = slice.floatSamples;
          sampleRateToTranscribe = slice.sampleRate;
        }

        try {
          // 1) 单槽位申请 ASR，硬超时防挂起
          await _memoryGuard.acquire(
            LocalHeavyModelSlot.asr,
            reason: 'voice_keyboard_asr',
          );
          final rawText = (await _transcribeSamples(
            samplesToTranscribe,
            sampleRate: sampleRateToTranscribe,
          ).timeout(_transcribeTimeout)).trim();
          if (rawText.isEmpty) {
            await _publishDictationError(
              token,
              '未识别到有效语音内容',
              pipelineStartMs: pipelineStartMs,
            );
            return;
          }

          // 2) 当前默认跳过润色直出识别内容，保证秒出字且不在后台卡死
          var finalText = rawText;
          var routeLabel = '语音直出';
          if (_enablePolish) {
            if (_isInForeground()) {
              try {
                final polishOutcome = await _localLlm.polishShortText(
                  rawText,
                  cloudFallback: _cloudPolishFallback,
                  cloudReady: _cloudReady(),
                  hotwords: _hotwordsResolver?.call() ?? const [],
                  override: polishOverride,
                  unloadAfterCompactDevice: true,
                );
                if (polishOutcome.text.trim().isNotEmpty) {
                  finalText = polishOutcome.text.trim();
                }
                routeLabel = polishOutcome.route.label;
              } on Object catch (e) {
                debugPrint('[voice-kbd] 前台润色回退原始转写：$e');
              }
            } else if (_cloudReady()) {
              try {
                final cloudText = (await _cloudPolishFallback(rawText)).trim();
                if (cloudText.isNotEmpty) {
                  finalText = cloudText;
                  routeLabel = '云端极速润色';
                }
              } on Object catch (e) {
                debugPrint('[voice-kbd] 后台云端润色失败，直出转写：$e');
              }
            }
          }

          _phase = 'done';
          await _ipc.publishResult(
            KeyboardDictationResult(
              status: 'done',
              sessionToken: token,
              text: finalText,
              rawText: rawText,
              routeLabel: routeLabel,
              audioSource: _activeCap.kind.wireValue,
              elapsedMs: _clock().millisecondsSinceEpoch - pipelineStartMs,
            ),
          );
          _phase = 'idle';
          await publishHostState(phaseOverride: 'idle');
        } on TimeoutException {
          _phase = 'error';
          await _ipc.publishResult(
            KeyboardDictationResult(
              status: 'error',
              sessionToken: token,
              error: '语音识别超时，请靠近麦克风再试一次',
              audioSource: _activeCap.kind.wireValue,
              elapsedMs: _clock().millisecondsSinceEpoch - pipelineStartMs,
            ),
          );
          _phase = 'idle';
          await publishHostState(phaseOverride: 'idle');
        } on Object catch (e) {
          _phase = 'error';
          await _ipc.publishResult(
            KeyboardDictationResult(
              status: 'error',
              sessionToken: token,
              error: '语音输入处理失败：$e',
              audioSource: _activeCap.kind.wireValue,
              elapsedMs: _clock().millisecondsSinceEpoch - pipelineStartMs,
            ),
          );
          _phase = 'idle';
          await publishHostState(phaseOverride: 'idle');
        } finally {
          // 在紧凑机型或空闲时主动卸掉重模型保后台安全
          if (_localLlm.deviceTier != DeviceLlmCapabilityTier.fullLocal) {
            await _memoryGuard.releaseAll(reason: 'voice_keyboard_finished');
          }
        }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    unawaited(_stopTempCaptures());
    unawaited(_cmdSub?.cancel());
    super.dispose();
  }
}
