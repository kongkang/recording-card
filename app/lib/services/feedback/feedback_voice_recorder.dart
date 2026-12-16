/// 反馈页专用长语音采集与离线/云端混合转写服务（`com.reai.recordingcard/feedback_audio`）。
///
/// 独立于硬件保底录音通道 `phone_mic`，支持最长 5 分钟 WAV 流式录制，
/// 录制完成后优先使用端侧本地双引擎（系统识别 + SenseVoice）按 30 秒分片转写，
/// 若端侧不可用且云端已登录则自动回退云端 ASR；无可用转写时如实提示，绝不编造文本。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../audio/phone_mic_service.dart';
import '../net/model_gateway.dart';
import '../transcribe/asr_models.dart';
import '../transcribe/local_asr_service.dart';
import '../transcribe/speech_engine.dart';
import '../transcribe/system_speech_client.dart';
import '../transcribe/wav_io.dart';

class FeedbackVoiceLevel {
  const FeedbackVoiceLevel({required this.level, required this.durationMs});

  final double level;
  final int durationMs;
}

class FeedbackRecordedAudio {
  const FeedbackRecordedAudio({
    required this.path,
    required this.durationMs,
    required this.bytes,
  });

  final String path;
  final int durationMs;
  final int bytes;
}

abstract interface class FeedbackAudioBackend {
  Stream<FeedbackVoiceLevel> get levels;
  Stream<int> get maxDurationReached;

  Future<PhoneMicPermission> checkPermission();
  Future<PhoneMicPermission> requestPermission();
  Future<String> start({String? path});
  Future<FeedbackRecordedAudio?> stop();
  Future<void> cancel();
  void dispose();
}

class PlatformFeedbackAudioBackend implements FeedbackAudioBackend {
  PlatformFeedbackAudioBackend({
    MethodChannel channel = const MethodChannel(
      'com.reai.recordingcard/feedback_audio',
    ),
  }) : _channel = channel {
    _channel.setMethodCallHandler(_handleIncoming);
  }

  final MethodChannel _channel;
  final StreamController<FeedbackVoiceLevel> _levels =
      StreamController<FeedbackVoiceLevel>.broadcast();
  final StreamController<int> _maxDur = StreamController<int>.broadcast();

  @override
  Stream<FeedbackVoiceLevel> get levels => _levels.stream;

  @override
  Stream<int> get maxDurationReached => _maxDur.stream;

  static PhoneMicPermission _parsePerm(String? raw) => switch (raw) {
    'granted' => PhoneMicPermission.granted,
    'notDetermined' => PhoneMicPermission.notDetermined,
    _ => PhoneMicPermission.denied,
  };

  Future<void> _handleIncoming(MethodCall call) async {
    final map = call.arguments is Map
        ? Map<String, dynamic>.from(call.arguments as Map)
        : const <String, dynamic>{};
    switch (call.method) {
      case 'onLevel':
        if (!_levels.isClosed) {
          _levels.add(
            FeedbackVoiceLevel(
              level: ((map['level'] as num?)?.toDouble() ?? 0.0).clamp(
                0.0,
                1.0,
              ),
              durationMs: (map['durationMs'] as num?)?.toInt() ?? 0,
            ),
          );
        }
      case 'onMaxDuration':
        if (!_maxDur.isClosed) {
          _maxDur.add((map['durationMs'] as num?)?.toInt() ?? 300000);
        }
    }
  }

  @override
  Future<PhoneMicPermission> checkPermission() async {
    try {
      final raw = await _channel.invokeMethod<String>('checkPermission');
      return _parsePerm(raw);
    } on MissingPluginException {
      return PhoneMicPermission.denied;
    } on PlatformException {
      return PhoneMicPermission.denied;
    }
  }

  @override
  Future<PhoneMicPermission> requestPermission() async {
    try {
      final raw = await _channel.invokeMethod<String>('requestPermission');
      return _parsePerm(raw);
    } on MissingPluginException {
      return PhoneMicPermission.denied;
    } on PlatformException {
      return PhoneMicPermission.denied;
    }
  }

  @override
  Future<String> start({String? path}) async {
    final out = await _channel.invokeMethod<String>('start', {
      'path': ?path,
    });
    return out ?? '';
  }

  @override
  Future<FeedbackRecordedAudio?> stop() async {
    try {
      final res = await _channel.invokeMethod<Map<Object?, Object?>>('stop');
      if (res == null) return null;
      final p = '${res['path'] ?? ''}';
      if (p.isEmpty) return null;
      return FeedbackRecordedAudio(
        path: p,
        durationMs: (res['durationMs'] as num?)?.toInt() ?? 0,
        bytes: (res['bytes'] as num?)?.toInt() ?? 0,
      );
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } on MissingPluginException {
      // ignore
    } on PlatformException {
      // ignore
    }
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    unawaited(_levels.close());
    unawaited(_maxDur.close());
  }
}

class FeedbackVoiceTranscribeResult {
  const FeedbackVoiceTranscribeResult({
    required this.text,
    this.error,
    this.usedCloudFallback = false,
  });

  final String text;
  final String? error;
  final bool usedCloudFallback;
}

typedef FeedbackSamplesTranscribeFn =
    Future<String> Function(Float32List samples, {int sampleRate});

class FeedbackVoiceRecorder {
  FeedbackVoiceRecorder({
    FeedbackAudioBackend? backend,
    ModelGateway? modelGateway,
    FeedbackSamplesTranscribeFn? transcribeSamples,
    SystemSpeechClient? systemSpeech,
    ModelInstaller? modelInstaller,
    SpeechEngine Function()? localAsrFactory,
  }) : _backend = backend ?? PlatformFeedbackAudioBackend(),
       _modelGateway = modelGateway,
       _transcribeSamples = transcribeSamples,
       _systemSpeech = systemSpeech,
       _modelInstaller = modelInstaller,
       _localAsrFactory = localAsrFactory;

  final FeedbackAudioBackend _backend;
  final ModelGateway? _modelGateway;
  final FeedbackSamplesTranscribeFn? _transcribeSamples;
  final SystemSpeechClient? _systemSpeech;
  final ModelInstaller? _modelInstaller;
  final SpeechEngine Function()? _localAsrFactory;

  bool _recording = false;
  bool get isRecording => _recording;

  Stream<FeedbackVoiceLevel> get levels => _backend.levels;
  Stream<int> get maxDurationReached => _backend.maxDurationReached;

  Future<String?> startRecording() async {
    var perm = await _backend.checkPermission();
    if (perm != PhoneMicPermission.granted) {
      perm = await _backend.requestPermission();
    }
    if (perm != PhoneMicPermission.granted) {
      return '需要麦克风权限才能语音输入想法，请在系统设置中允许访问';
    }
    try {
      await _backend.start();
      _recording = true;
      return null;
    } on PlatformException catch (e) {
      _recording = false;
      return e.message ?? '无法启动语音录制';
    } on Object catch (e) {
      _recording = false;
      return '无法启动语音录制：$e';
    }
  }

  Future<FeedbackRecordedAudio?> stopRecording() async {
    _recording = false;
    return _backend.stop();
  }

  Future<void> cancelRecording() async {
    _recording = false;
    await _backend.cancel();
  }

  /// 将录制的长语音按 30 秒窗口切分转写，尽量保留完整想法表达。
  Future<FeedbackVoiceTranscribeResult> transcribeWavFile(String wavPath) async {
    final file = File(wavPath);
    if (!file.existsSync()) {
      return const FeedbackVoiceTranscribeResult(
        text: '',
        error: '录音文件不存在',
      );
    }

    WavHeader header;
    try {
      header = readWavHeaderSync(wavPath);
    } catch (e) {
      return FeedbackVoiceTranscribeResult(
        text: '',
        error: '读取录音头失败：$e',
      );
    }
    if (header.frames <= 0 || header.durationMs < 350) {
      return const FeedbackVoiceTranscribeResult(
        text: '',
        error: '说话时间太短，未能识别到内容（音频已保留，可直接重试或补充文字）',
      );
    }

    final chunkFrames = header.sampleRate * 30;
    final segments = <String>[];
    String? localErr;

    for (var start = 0; start < header.frames; start += chunkFrames) {
      final end = (start + chunkFrames).clamp(0, header.frames);
      final samples = readWavPcmWindowFloat32(wavPath, header, start, end);
      if (samples.isEmpty) continue;
      try {
        final chunkText = await _transcribeChunk(
          samples,
          sampleRate: header.sampleRate,
        );
        if (chunkText.trim().isNotEmpty) {
          segments.add(chunkText.trim());
        }
      } on Object catch (e) {
        localErr ??= '$e';
      }
    }

    if (segments.isNotEmpty) {
      return FeedbackVoiceTranscribeResult(text: segments.join('\n'));
    }

    final gw = _modelGateway;
    if (gw != null && gw.hasSession && gw.isCloudEnabled) {
      try {
        final wavBytes = await file.readAsBytes();
        final res = await gw.transcribe(wavBytes, filename: 'feedback.wav');
        if (res.text.trim().isNotEmpty) {
          return FeedbackVoiceTranscribeResult(
            text: res.text.trim(),
            usedCloudFallback: true,
          );
        }
      } on Object catch (e) {
        localErr ??= '$e';
      }
    }

    return FeedbackVoiceTranscribeResult(
      text: '',
      error: localErr != null
          ? '语音已保存，自动转写暂不可用（$localErr），提交时将一并发送原始音频'
          : '未识别到文字，但原始语音已保存，可直接提交或补充文字说明',
    );
  }

  Future<String> _transcribeChunk(
    Float32List samples, {
    required int sampleRate,
  }) async {
    if (_transcribeSamples != null) {
      return _transcribeSamples(samples, sampleRate: sampleRate);
    }

    Object? sysErr;
    try {
      final sys = _systemSpeech ?? SystemSpeechClient();
      await sys.requestAuthorization();
      final res = await sys.transcribeSamples(
        samples,
        sampleRate: sampleRate,
        language: 'auto',
      );
      if (res.text.trim().isNotEmpty) return res.text.trim();
    } on Object catch (e) {
      sysErr = e;
    }

    final installer = _modelInstaller ?? ModelInstaller();
    final asrStatus = await installer.status(senseVoiceSpec);
    if (asrStatus.installed) {
      final modelPath = await installer.resolve(senseVoiceSpec, 'model.int8.onnx');
      final tokensPath = await installer.resolve(senseVoiceSpec, 'tokens.txt');
      if (modelPath != null &&
          modelPath.isNotEmpty &&
          tokensPath != null &&
          tokensPath.isNotEmpty) {
        final engine = _localAsrFactory != null
            ? _localAsrFactory()
            : LocalAsrService(idleReleaseDelay: const Duration(seconds: 15));
        try {
          await engine.load(
            modelPath: modelPath,
            tokensPath: tokensPath,
            language: 'auto',
          );
          final res = await engine.transcribe(samples, sampleRate: sampleRate);
          if (res.text.trim().isNotEmpty) return res.text.trim();
        } finally {
          await engine.dispose();
        }
      }
    }

    if (sysErr != null) throw sysErr;
    return '';
  }

  void dispose() {
    _backend.dispose();
  }
}
