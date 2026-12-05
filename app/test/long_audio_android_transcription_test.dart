import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/services/audio/recording_status.dart';
import 'package:recording_card/services/recordings/recording_pipeline.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:recording_card/services/transcribe/local_asr_service.dart';
import 'package:recording_card/services/transcribe/slice_planner.dart';
import 'package:recording_card/services/transcribe/speech_models.dart';
import 'package:recording_card/services/transcribe/system_speech_client.dart';
import 'package:recording_card/services/transcribe/wav_io.dart';

import 'support/fake_gateway.dart';
import 'support/model_stub.dart';

const int _sampleRate = 16000;

Uint8List _buildPcmBytes(int durationMs, {int amplitude = 6000}) {
  final count = (_sampleRate * durationMs) ~/ 1000;
  final pcm = Uint8List(count * 2);
  if (amplitude <= 0) return pcm;
  final view = ByteData.sublistView(pcm);
  for (var i = 0; i < count; i++) {
    final v = (amplitude * math.sin(2 * math.pi * 220 * i / _sampleRate)).round();
    view.setInt16(i * 2, v.clamp(-32768, 32767), Endian.little);
  }
  return pcm;
}

Future<void> _writeSyntheticWav(
  String path,
  int durationMs, {
  int amplitude = 6000,
}) async {
  final pcm = _buildPcmBytes(durationMs, amplitude: amplitude);
  final out = Uint8List(44 + pcm.length);
  final h = ByteData.sublistView(out, 0, 44);
  out.setRange(0, 4, 'RIFF'.codeUnits);
  h.setUint32(4, 36 + pcm.length, Endian.little);
  out.setRange(8, 12, 'WAVE'.codeUnits);
  out.setRange(12, 16, 'fmt '.codeUnits);
  h.setUint32(16, 16, Endian.little);
  h.setUint16(20, 1, Endian.little);
  h.setUint16(22, 1, Endian.little);
  h.setUint32(24, _sampleRate, Endian.little);
  h.setUint32(28, _sampleRate * 2, Endian.little);
  h.setUint16(32, 2, Endian.little);
  h.setUint16(34, 16, Endian.little);
  out.setRange(36, 40, 'data'.codeUnits);
  h.setUint32(40, pcm.length, Endian.little);
  out.setRange(44, 44 + pcm.length, pcm);
  await File(path).writeAsBytes(out, flush: true);
}

class _LeaseTrackingLocalAsr extends LocalAsrService {
  bool fakeLoaded = false;
  bool fakeVadLoaded = false;
  int disposeCalls = 0;
  int detectCalls = 0;
  int transcribeCalls = 0;
  final List<int> detectChunkSampleCounts = [];
  Future<void> Function(int callIndex, _LeaseTrackingLocalAsr self)?
  onBeforeTranscribe;

  @override
  bool get hasActiveWorker => fakeLoaded || fakeVadLoaded;

  @override
  Future<void> loadVad(String vadPath) async {
    fakeVadLoaded = true;
  }

  @override
  Future<List<SpeechSpan>> detectSpeech(
    Float32List samples, {
    int sampleRate = 16000,
  }) async {
    detectCalls++;
    detectChunkSampleCounts.add(samples.length);
    if (samples.isEmpty) return const [];
    // 在每个块内返回两段人声（间隔 > 450ms），触发多切片规划
    final firstEnd = math.min(samples.length, sampleRate * 20);
    final secondStart = math.min(samples.length, sampleRate * 22);
    final out = <SpeechSpan>[SpeechSpan(0, firstEnd)];
    if (samples.length - secondStart > sampleRate) {
      out.add(SpeechSpan(secondStart, samples.length));
    }
    return out;
  }

  @override
  Future<void> load({
    required String modelPath,
    required String tokensPath,
    String language = 'auto',
    int numThreads = 2,
    String? nativeLibraryPath,
  }) async {
    fakeLoaded = true;
  }

  @override
  Future<AsrResult> transcribe(
    Float32List samples, {
    int sampleRate = 16000,
  }) async {
    if (!fakeLoaded) {
      throw const AsrNotReadyException('本地转写模型未加载');
    }
    final idx = ++transcribeCalls;
    await onBeforeTranscribe?.call(idx, this);
    return AsrResult(
      text: '第$idx段测试语音内容。',
      tokens: const [],
      timestampsMs: const [],
      audioMs: samples.length * 1000 ~/ sampleRate,
    );
  }

  @override
  Future<void> loadSpeakerEmbedding(String modelPath) async {}

  @override
  Future<List<double>> embedSpeaker(
    Float32List samples, {
    int sampleRate = 16000,
  }) async => const [];

  @override
  Future<void> dispose() async {
    disposeCalls++;
    fakeLoaded = false;
    fakeVadLoaded = false;
  }
}

class _TestModels implements SpeechModelProvider {
  _TestModels(this.root);
  final Directory root;

  @override
  Future<SpeechModelPaths?> resolve() async {
    final dir = Directory('${root.path}/models');
    if (!await dir.exists()) await dir.create(recursive: true);
    final m = File('${dir.path}/model.int8.onnx')..writeAsBytesSync(const [1]);
    final t = File('${dir.path}/tokens.txt')..writeAsStringSync('a 0\n');
    final v = File('${dir.path}/silero_vad.onnx')..writeAsBytesSync(const [1]);
    return SpeechModelPaths(
      asrModelPath: m.path,
      tokensPath: t.path,
      vadPath: v.path,
    );
  }
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('rc_long_audio_test_');
  });

  tearDown(() async {
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });

  test('wav_io 流式头部解析、窗口读取与分块切片与全量解析字节级一致', () async {
    final wavPath = '${tmp.path}/long_150s.wav';
    await _writeSyntheticWav(wavPath, 150 * 1000, amplitude: 7000);

    final fullWav = readWavFile(wavPath);
    final header = readWavHeaderSync(wavPath);
    expect(header.sampleRate, 16000);
    expect(header.channels, 1);
    expect(header.bitsPerSample, 16);
    expect(header.frames, fullWav.frames);
    expect(header.durationMs, 150000);

    // 读取跨越 60s 边界的窗口
    final startFrame = 58 * _sampleRate;
    final endFrame = 63 * _sampleRate;
    final winSamples = readWavPcmWindowFloat32(
      wavPath,
      header,
      startFrame,
      endFrame,
    );
    final fullFloat = fullWav.toFloat32();
    expect(winSamples.length, endFrame - startFrame);
    for (var i = 0; i < winSamples.length; i += 400) {
      expect(winSamples[i], closeTo(fullFloat[startFrame + i], 1e-6));
    }

    // 流式分块写出 WAV 切片并与 WavPcm.sliceWav 逐字节一致
    final sliceOutPath = '${tmp.path}/slice_chunk.wav';
    await writeWavSliceToFile(
      sourcePath: wavPath,
      header: header,
      startFrame: startFrame,
      endFrame: endFrame,
      outputPath: sliceOutPath,
    );
    final streamedBytes = await File(sliceOutPath).readAsBytes();
    final expectedBytes = fullWav.sliceWav(startFrame, endFrame);
    expect(streamedBytes, expectedBytes);

    // 非法 WAV 头抛 FormatException
    final badPath = '${tmp.path}/bad.wav';
    await File(badPath).writeAsBytes(Uint8List(20));
    expect(() => readWavHeaderSync(badPath), throwsFormatException);
  });

  test('LocalAsrService 与 RoutingSpeechEngine 批处理租约阻止中途释放内存，结束租约后延迟回收', () async {
    final local = _LeaseTrackingLocalAsr();
    final routing = RoutingSpeechEngine(
      localEngine: local,
      systemSpeech: SystemSpeechClient(),
    );

    await local.load(modelPath: 'm', tokensPath: 't');
    expect(routing.isBatchPinned, isFalse);

    routing.beginBatchSession();
    expect(routing.isBatchPinned, isTrue);

    // 批处理期间触发后台/内存压力释放，不得强杀正在使用的 worker
    await routing.releaseMemory();
    expect(local.disposeCalls, 0);
    expect(local.fakeLoaded, isTrue);

    // 退出批处理租约后，延迟的回收立即执行
    routing.endBatchSession();
    await Future<void>.delayed(Duration.zero);
    expect(routing.isBatchPinned, isFalse);
    expect(local.disposeCalls, 1);
    expect(local.fakeLoaded, isFalse);
  });

  test('RecordingPipeline 对 >120s 长 WAV 分块 VAD 并抵御批处理中途 releaseMemory', () async {
    final longWavPath = '${tmp.path}/session_long.wav';
    // 135 秒 > 2 个 60s VAD 块（60s + 60s + 15s）
    await _writeSyntheticWav(longWavPath, 135 * 1000, amplitude: 8000);

    final store = RecordingStore(root: Directory('${tmp.path}/rec_store'));
    final engine = _LeaseTrackingLocalAsr();
    var triggeredRelease = false;
    late RoutingSpeechEngine routing;
    routing = RoutingSpeechEngine(
      localEngine: engine,
      systemSpeech: SystemSpeechClient(),
    );
    engine.onBeforeTranscribe = (callIdx, self) async {
      expect(self.isBatchPinned, isTrue);
      if (callIdx == 1 && !triggeredRelease) {
        triggeredRelease = true;
        // 模拟 Android 退后台或 onTrimMemory 回调
        await routing.releaseMemory();
      }
    };

    final pipeline = RecordingPipeline(
      gateway: FakeCardGateway(),
      store: store,
      engine: routing,
      models: _TestModels(tmp),
      slicePlanner: const SlicePlanner(),
    );

    final file = RecordingFile(
      deviceName: 'long_test.apm',
      session: 'S_LONG',
      seq: 1,
      startAtMs: 1733376000000,
      timeSynced: true,
      apmPath: '${tmp.path}/long_test.apm',
      wavPath: longWavPath,
      durationMs: 135 * 1000,
      createdAtMs: 1733376000000,
      stage: RecordingStage.transcoding,
    );
    await File(file.apmPath).writeAsBytes(const [1, 2, 3]);
    await store.save(file);

    final report = await pipeline.transcribeLocalPendingOnly();
    expect(report.failed, 0);
    expect(report.ready, 1);
    expect(triggeredRelease, isTrue);

    // 135s -> 3 个 VAD 分块：60s + 60s + 15s
    expect(engine.detectCalls, 3);
    expect(engine.detectChunkSampleCounts, [
      60 * _sampleRate,
      60 * _sampleRate,
      15 * _sampleRate,
    ]);

    final saved = await store.load('long_test.apm');
    expect(saved, isNotNull);
    expect(saved!.stage, RecordingStage.ready);
    expect(saved.slices.length, greaterThanOrEqualTo(3));
    expect(saved.utterances.length, saved.slices.length);
    // 验证第 2/3 个分块的语音时间戳已正确叠加偏移（末片覆盖到 135s，且起点 > 100s）
    expect(saved.utterances.last.startMs, greaterThan(100 * 1000));
    expect(saved.utterances.last.endMs, equals(135 * 1000));
    // 批处理结束后触发延迟释放
    expect(engine.disposeCalls, 1);
  });

  test('AppStore 手动重试可将 previously failed 的本地大文件成功转写为 ready', () async {
    final wavPath = '${tmp.path}/failed_local.wav';
    await _writeSyntheticWav(wavPath, 20 * 1000, amplitude: 7500);

    final store = RecordingStore(root: Directory('${tmp.path}/rec_store_2'));
    final engine = _LeaseTrackingLocalAsr();
    final pipeline = RecordingPipeline(
      gateway: FakeCardGateway(),
      store: store,
      engine: engine,
      models: _TestModels(tmp),
    );

    final failedFile = RecordingFile(
      deviceName: 'failed_local.apm',
      session: 'S_FAIL',
      seq: 1,
      startAtMs: 1733376100000,
      timeSynced: true,
      apmPath: '${tmp.path}/failed_local.apm',
      wavPath: wavPath,
      durationMs: 20 * 1000,
      createdAtMs: 1733376100000,
      stage: RecordingStage.failed,
      error: '本地转写模型未加载',
    );
    await store.save(failedFile);

    final appStore = AppStore(jsonStore: JsonStore(store: InMemoryStore()));
    appStore.attachPipeline(
      pipeline: pipeline,
      store: store,
      generator: await SummaryModel().generator(),
      status: RecordingStatusController(),
    );
    await appStore.refreshFromStore();

    expect(appStore.pendingLocalAudioCount, 0);
    expect(appStore.hasRetryableFailedLocalAudio, isTrue);

    final result = await appStore.transcribeAndOrganizePending(
      reason: 'manual',
    );
    expect(result.failed, 0);
    expect(result.transcribed, 1);
    final updated = await store.load('failed_local.apm');
    expect(updated?.stage, RecordingStage.ready);
    expect(appStore.hasRetryableFailedLocalAudio, isFalse);
  });
}
