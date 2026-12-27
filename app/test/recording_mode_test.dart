import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/models/summary.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/services/audio/phone_mic_service.dart';
import 'package:recording_card/services/audio/recording_status.dart';
import 'package:recording_card/services/recordings/recording_take.dart';
import 'package:recording_card/services/transcribe/wav_io.dart';
import 'package:recording_card/widgets/raw_audio_player.dart';

import 'support/fake_gateway.dart';
import 'support/harness.dart';

class _FailingPreferences extends InMemoryStore {
  bool failing = true;

  @override
  Future<void> setBool(String key, bool value) async {
    if (failing) throw StateError('测试写入失败');
    await super.setBool(key, value);
  }
}

class _Mic implements PhoneMicBackend {
  PhoneMicPermission permission = PhoneMicPermission.granted;
  void Function(Uint8List)? send;
  @override
  Future<PhoneMicPermission> checkPermission() async => permission;
  @override
  Future<PhoneMicPermission> requestPermission() async => permission;
  @override
  Future<void> startCapture(
    void Function(Uint8List) onPcm, {
    void Function(String)? onError,
  }) async => send = onPcm;
  @override
  Future<void> stopCapture() async => send = null;
}

RecordingFile _file(
  String name,
  int seq, {
  String session = 'a',
  String? capture,
  int? start,
  String lane = 'phone',
  bool end = false,
}) {
  final at = start ?? 1730000000000 + seq * 1000;
  return RecordingFile(
    deviceName: name,
    seq: seq,
    startAtMs: at,
    createdAtMs: at,
    durationMs: 1000,
    apmPath: '',
    session: session,
    sourceLane: lane,
    explicitSessionEnd: end,
    captureId: capture,
    stage: RecordingStage.ready,
    utterances: [
      RawUtterance(
        id: 'u$name',
        sliceId: 's$name',
        startMs: 100,
        endMs: 460,
        text: '原文 $name',
      ),
    ],
    segments: [
      SegmentRecord(
        id: 'seg$name',
        sessionId: session,
        index: 0,
        startAtMs: at,
        endAtMs: at + 1000,
        title: '录音 $name',
        brief: '',
        longText: '',
        status: SegmentStatus.closed,
      ),
    ],
  );
}

Future<void> _tap(WidgetTester tester, String key) async {
  final target = find.byKey(Key(key));
  await tester.ensureVisible(target);
  await tester.tap(target);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

void main() {
  test('按需录音波形仅展示真实音量，跨输入帧累积，下一次启停清零', () {
    final meter = RecordingLevels();
    addTearDown(meter.dispose);
    var changes = 0;
    meter.addListener(() => changes++);
    final pcm = Uint8List(1280);
    for (var i = 1; i < pcm.length; i += 2) {
      pcm[i] = 16;
    }
    meter.addPcm(pcm);
    expect(changes, 0);
    meter.addPcm(pcm);
    final loud = meter[meter.length - 1];
    expect(loud, greaterThan(0));
    expect(changes, 1);
    meter.addPcm(Uint8List(2560));
    expect(meter[meter.length - 1], 0);
    expect(meter[meter.length - 2], loud);
    meter.reset();
    expect(meter[meter.length - 2], 0);
  });

  testWidgets('偏好写入失败时保留原文模式，明确提示并可重试', (tester) async {
    final prefs = _FailingPreferences();
    final settings = SettingsStore(store: prefs);
    addTearDown(settings.dispose);
    await pumpShell(tester, settings: settings);
    await _tap(tester, 'nav-setting');
    await _tap(tester, 'set-original-only');
    expect(settings.originalOnly, isTrue);
    expect(find.byKey(const Key('preference-error')), findsOneWidget);
    expect(await prefs.getBool(SettingsStore.originalKey), isNull);
    prefs.failing = false;
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('preference-error')), findsNothing);
    expect(await prefs.getBool(SettingsStore.originalKey), isTrue);
  });

  test('老用户保留时间线和原清洗开关，原文模式与按需录音跨重启保留', () async {
    final preferences = InMemoryStore();
    await preferences.setBool('rc.set.trans.clean', false);
    final settings = SettingsStore(store: preferences);
    addTearDown(settings.dispose);
    await settings.load();
    expect(settings.onDemand, isFalse);
    expect(settings.autoPolish, isFalse);
    expect(settings.autoSummary, isTrue);
    await settings.setValue(SettingsStore.transcribeKey, false);
    await settings.setOriginalOnly(true);
    await settings.setValue(SettingsStore.demandKey, true);
    final restored = SettingsStore(store: preferences);
    addTearDown(restored.dispose);
    await restored.load();
    expect(
      restored.transcribe && restored.onDemand && restored.originalOnly,
      isTrue,
    );
    expect(restored.autoPolish || restored.autoSummary, isFalse);
    await restored.setOriginalOnly(false);
    expect(restored.autoPolish, isFalse);
    expect(restored.autoSummary, isTrue);
    await restored.resetAll();
    expect(restored.onDemand, isTrue);
    expect(restored.needsTimelineLesson, isTrue);
    expect(restored.originalOnly, isFalse);
  });

  test('一次启停一条，不跨设备、显式停录或缺失会话合并', () {
    final files = [
      _file('a', 1),
      _file('b', 2, end: true),
      _file('c', 3),
      _file('watch', 1, lane: 'watch'),
      _file('unknown1', 1, session: ''),
      _file('unknown2', 2, session: ''),
    ];
    final takes = RecordingTake.group(files.reversed.toList());
    expect(takes, hasLength(5));
    final first = takes.singleWhere((t) => t.id == 'a');
    expect(first.durationMs, 2000);
    expect(first.locate(1000), (1, 0));
    expect(first.locate(1500), (1, 500));
    expect(
      RecordingTake.group([_file('first', 1), _file('second', 1)]),
      hasLength(2),
    );
    expect(
      RecordingTake.group([
        _file('card-1', 1, lane: 'ble', session: 'aB123456'),
        _file('card-2', 2, lane: 'ble', session: 'AB123456'),
      ]).single.parts,
      hasLength(2),
    );
    final live = RecordingTake.group(
      [
        _file('slice-a', 1, session: 'local', capture: 'live-1', end: true),
        _file('slice-b', 2, session: 'card', capture: 'live-1'),
        _file('slice-c', 3, session: 'card', capture: 'live-2'),
      ].map((f) => RecordingFile.fromJson(f.toJson())).toList(),
    );
    expect(live, hasLength(2));
    expect(live.last.durationMs, 2000);
  });

  test('同一硬件录音断档补传只出现一次，重叠不重复播放或恢复已删部分', () {
    final live1 = _file(
      'live1',
      1,
      lane: 'ble',
      capture: 'stream',
      session: 'aabb1234',
    );
    final live2 = _file(
      'live2',
      2,
      lane: 'ble',
      capture: 'stream',
      session: 'aabb1234',
    );
    final card =
        _file(
            'card.APM',
            1,
            lane: 'ble',
            session: 'AABB1234',
            start: live1.startAtMs + 500,
          )
          ..durationMs = 2000
          ..wavPath = 'card.wav';
    final take = RecordingTake.group([live2, card, live1]).single;
    expect(take.durationMs, 2500);
    expect(take.locate(499), (0, 499));
    expect(take.locate(500), (1, 0));
    expect(take.containsFile('live2'), isTrue);
    expect(take.parts.last.file, card);
    final deleted = RecordingTake.group(
      [live2, card, live1],
      excluded: {'seglive2'},
    ).single;
    expect(deleted.durationMs, 1500);
    expect(deleted.locate(1000), (2, 1500));
    card.stage = RecordingStage.transcribing;
    final pending = RecordingTake.group([live2, card, live1]).single;
    expect(pending.parts.first.file, live1);
    expect(pending.parts[1].file, live2);
    expect(pending.durationMs, 2500);
    // 不把两次独立的录音按复用的固件编号强行合并。
    final other = _file(
      'other',
      1,
      lane: 'ble',
      capture: 'different',
      session: 'aabb1234',
    );
    expect(RecordingTake.group([live1, live2, other]), hasLength(2));
  });

  test('共享文件删除一段后，按需模式无法回听或显示已删除部分', () {
    final file = _file('shared', 1);
    file.durationMs = 2000;
    file.segments = [...file.segments, ..._file('kept', 2).segments];
    final takes = RecordingTake.group([file], excluded: {'segshared'});
    expect(takes.single.title, '录音 kept');
    expect(takes.single.durationMs, 1000);
    expect(takes.single.locate(0), (0, 1000));
    expect(takes.single.parts.single.contains(100), isFalse);
    expect(
      RecordingTake.group([file], excluded: {'segshared', 'segkept'}),
      isEmpty,
    );
  });

  testWidgets('simple-settings · 原文开关、独立选项与高级设置可达', (tester) async {
    final settings = SettingsStore(store: InMemoryStore());
    addTearDown(settings.dispose);
    await pumpShell(tester, settings: settings, size: const Size(320, 680));
    await _tap(tester, 'nav-setting');
    expect(find.byKey(const Key('simple-settings')), findsOneWidget);
    expect(find.byKey(const Key('sw-0')), findsNothing);
    await _tap(tester, 'set-auto-summary');
    expect(settings.autoSummary, isFalse);
    expect(settings.autoPolish, isTrue);
    await _tap(tester, 'set-original-only');
    expect(find.byKey(const Key('set-auto-polish')), findsNothing);
    expect(settings.autoSummary || settings.autoPolish, isFalse);
    await _tap(tester, 'set-original-only');
    expect(settings.autoSummary, isFalse);
    expect(settings.autoPolish, isTrue);
    await _tap(tester, 'set-auto-polish');
    expect(settings.originalOnly, isTrue);
    await _tap(tester, 'set-advanced');
    expect(find.byKey(const Key('advanced-settings')), findsOneWidget);
    expect(find.byKey(const Key('sw-0')), findsOneWidget);
    await _tap(tester, 'crumb-back');
    await _tap(tester, 'mode-demand');
    await _tap(tester, 'nav-timeline');
    expect(find.byKey(const Key('demand-home')), findsOneWidget);
    expect(find.text('只要原文'), findsOneWidget);
    await _tap(tester, 'demand-settings');
    await _tap(tester, 'mode-timeline');
    await _tap(tester, 'learn-source');
    await _tap(tester, 'learn-enable');
    expect(find.byKey(const Key('focus-home')), findsOneWidget);
    await _tap(tester, 'focus-expand');
    expect(find.byKey(const Key('demand-home')), findsNothing);
    expect(find.byKey(const Key('timeline-refresh')), findsOneWidget);
  });

  for (final width in [390.0, 900.0]) {
    testWidgets('按需录音 $width · 原文、回听进度与历史总结保持完整', (tester) async {
      final settings = SettingsStore(store: InMemoryStore());
      addTearDown(settings.dispose);
      await settings.setValue(SettingsStore.demandKey, true);
      final dir = Directory.systemTemp.createTempSync('rc-take-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final first = _file('first', 1)
        ..turns = const [
          PolishedTurn(
            id: 'turn',
            startMs: 100,
            endMs: 460,
            speakerLabel: '未区分',
            text: '整理后的句子',
            srcUtteranceIds: ['ufirst'],
          ),
        ];
      final second = _file('second', 2);
      for (final file in [first, second]) {
        file.wavPath = '${dir.path}/${file.deviceName}.wav';
        File(file.wavPath!).writeAsBytesSync(encodeWav(Float32List(16000)));
      }
      final store = AppStore(events: const [], loadPersistedState: false)
        ..recordingFiles = [second, first]
        ..summaries = [
          SummaryCard(id: 'sum1', time: '10:00', state: SummaryState.done)
            ..title = '历史讨论',
        ];
      await pumpShell(
        tester,
        settings: settings,
        store: store,
        size: Size(width, 844),
      );
      expect(find.byKey(const Key('take-row-first')), findsOneWidget);
      expect(find.byKey(const Key('take-row-second')), findsNothing);
      await _tap(tester, 'demand-history');
      expect(find.text('历史讨论'), findsOneWidget);
      await _tap(tester, 'demand-history');
      await _tap(tester, 'take-row-first');
      expect(find.text('原文 first'), findsOneWidget);
      expect(find.text('原文 second'), findsOneWidget);
      expect(find.text('整理后的句子'), findsNothing);
      final slider = tester.widget<Slider>(
        find.byKey(const Key('raw-audio-slider')),
      );
      expect(slider.max, 2000);
      slider.onChangeEnd!(1500);
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<RawAudioPlayer>(find.byType(RawAudioPlayer)).fileKey,
        'second',
      );
      expect(tester.widget<Slider>(find.byType(Slider)).value, 1500);
      await _tap(tester, 'take-output');
      expect(find.text('整理后的句子'), findsOneWidget);
      await _tap(tester, 'take-output');
      expect(find.text('原文 first'), findsOneWidget);
    });
  }

  testWidgets('按需录音 · 旧音频部分缺失时仍能用同一进度条找到后续音频', (tester) async {
    final settings = SettingsStore(store: InMemoryStore());
    addTearDown(settings.dispose);
    await settings.setValue(SettingsStore.demandKey, true);
    final dir = Directory.systemTemp.createTempSync('rc-missing-part-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final first = _file('first', 1);
    final second = _file('second', 2)..wavPath = '${dir.path}/second.wav';
    File(second.wavPath!).writeAsBytesSync(encodeWav(Float32List(16000)));
    final store = AppStore(events: const [], loadPersistedState: false)
      ..recordingFiles = [first, second];
    await pumpShell(tester, settings: settings, store: store);
    await _tap(tester, 'take-row-first');
    expect(find.textContaining('此处缺少音频'), findsOneWidget);
    expect(
      tester.widget<InkWell>(find.byKey(const Key('raw-audio-toggle'))).onTap,
      isNull,
    );
    final slider = tester.widget<Slider>(
      find.byKey(const Key('raw-audio-slider')),
    );
    slider.onChangeEnd!(1250);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('此处缺少音频'), findsNothing);
    expect(
      tester.widget<Slider>(find.byKey(const Key('raw-audio-slider'))).value,
      1250,
    );
  });

  testWidgets('learn-enable · 体验途中开始录音时锁定，停录后可继续核对并启用', (tester) async {
    final settings = SettingsStore(store: InMemoryStore());
    addTearDown(settings.dispose);
    await settings.load();
    final device = DeviceStore(
      gateway: FakeCardGateway(),
      phoneMicBackend: _Mic(),
    );
    await pumpShell(tester, settings: settings, device: device);
    await _tap(tester, 'demand-settings');
    await _tap(tester, 'mode-timeline');
    await _tap(tester, 'learn-source');
    expect(await device.startPhoneRecording(islandEnabled: false), isTrue);
    await tester.pump();
    expect(disabledOf(tester, const Key('learn-enable')), isTrue);
    expect(find.byKey(const Key('learn-error')), findsOneWidget);
    expect(settings.needsTimelineLesson, isTrue);
    await device.stopPhoneRecording();
    await tester.pump();
    expect(disabledOf(tester, const Key('learn-enable')), isFalse);
    await _tap(tester, 'learn-enable');
    expect(settings.focusedTimeline, isTrue);
  });

  testWidgets('按需录音 · 麦克风权限拒绝时保留原因，录音中锁定模式', (tester) async {
    final settings = SettingsStore(store: InMemoryStore());
    addTearDown(settings.dispose);
    await settings.setValue(SettingsStore.demandKey, true);
    final mic = _Mic()..permission = PhoneMicPermission.denied;
    final device = DeviceStore(
      gateway: FakeCardGateway(),
      phoneMicBackend: mic,
    );
    await pumpShell(tester, settings: settings, device: device);
    await _tap(tester, 'take-toggle');
    expect(find.textContaining('需要开启麦克风权限'), findsOneWidget);
    expect(device.isPhoneRecording, isFalse);
    await tester.tap(find.text('知道了'));
    await tester.pumpAndSettle();
    mic.permission = PhoneMicPermission.granted;
    await _tap(tester, 'take-toggle');
    expect(device.isPhoneRecording, isTrue);
    expect(find.text('停止并保存'), findsOneWidget);
    await _tap(tester, 'nav-setting');
    await _tap(tester, 'mode-timeline');
    expect(settings.onDemand, isTrue);
    expect(find.textContaining('请先结束本次录音'), findsOneWidget);
    await _tap(tester, 'nav-timeline');
    await _tap(tester, 'take-toggle');
    expect(device.isPhoneRecording, isFalse);
  });
}
