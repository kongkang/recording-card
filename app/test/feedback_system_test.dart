/// 用户反馈系统（使用/报错日志采集、摇一摇唤起、首次引导、设置顶部入口、
/// Bug 必带日志+可选原始数据、新需求长语音+转写同传）全链路测试。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/agent_config_store.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/pages/app_shell.dart';
import 'package:recording_card/pages/feedback_sheet.dart';
import 'package:recording_card/pages/setting_page.dart';
import 'package:recording_card/services/audio/phone_mic_service.dart';
import 'package:recording_card/services/feedback/app_diagnostics_log.dart';
import 'package:recording_card/services/feedback/feedback_api_client.dart';
import 'package:recording_card/services/feedback/feedback_voice_recorder.dart';
import 'package:recording_card/services/feedback/shake_detector_service.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:recording_card/services/transcribe/wav_io.dart';

import 'support/fake_gateway.dart';
import 'support/test_transitions.dart';

class _FakeShakeBackend implements ShakeBackend {
  VoidCallback? _cb;
  bool started = false;

  @override
  Future<bool> start(VoidCallback onShake) async {
    _cb = onShake;
    started = true;
    return true;
  }

  @override
  Future<void> stop() async {
    started = false;
  }

  void emitShake() {
    _cb?.call();
  }

  @override
  void dispose() {
    _cb = null;
  }
}

class _FakeFeedbackAudioBackend implements FeedbackAudioBackend {
  _FakeFeedbackAudioBackend(this.wavFile);

  final File wavFile;
  final StreamController<FeedbackVoiceLevel> _levels =
      StreamController<FeedbackVoiceLevel>.broadcast();
  final StreamController<int> _maxDur = StreamController<int>.broadcast();

  bool recording = false;

  @override
  Stream<FeedbackVoiceLevel> get levels => _levels.stream;

  @override
  Stream<int> get maxDurationReached => _maxDur.stream;

  @override
  Future<PhoneMicPermission> checkPermission() async =>
      PhoneMicPermission.granted;

  @override
  Future<PhoneMicPermission> requestPermission() async =>
      PhoneMicPermission.granted;

  @override
  Future<String> start({String? path}) async {
    recording = true;
    _levels.add(const FeedbackVoiceLevel(level: 0.65, durationMs: 1200));
    return wavFile.path;
  }

  @override
  Future<FeedbackRecordedAudio?> stop() async {
    recording = false;
    final wavBytes = encodeWav(Float32List(16000)); // 1s @ 16kHz
    wavFile.writeAsBytesSync(wavBytes, flush: true);
    return FeedbackRecordedAudio(
      path: wavFile.path,
      durationMs: 1000,
      bytes: wavBytes.length,
    );
  }

  @override
  Future<void> cancel() async {
    recording = false;
  }

  @override
  void dispose() {
    unawaited(_levels.close());
    unawaited(_maxDur.close());
  }
}

class _CapturedMultipart {
  _CapturedMultipart({required this.fields, required this.fileParts});
  final Map<String, String> fields;
  final List<({String name, String filename, String content})> fileParts;
}

_CapturedMultipart _parseRawMultipart(List<int> bodyBytes, String contentType) {
  final m = RegExp(r'boundary="?([^"\s;]+)"?').firstMatch(contentType);
  final boundary = m!.group(1)!;
  final raw = utf8.decode(bodyBytes, allowMalformed: true);
  final segments = raw.split('--$boundary');
  final fields = <String, String>{};
  final fileParts = <({String name, String filename, String content})>[];
  for (final seg in segments) {
    final lowerSeg = seg.toLowerCase();
    if (!lowerSeg.contains('content-disposition:')) continue;
    final splitIdx = seg.indexOf('\r\n\r\n');
    if (splitIdx < 0) continue;
    final header = seg.substring(0, splitIdx);
    var content = seg.substring(splitIdx + 4);
    if (content.endsWith('\r\n')) {
      content = content.substring(0, content.length - 2);
    }
    final nameMatch = RegExp(r'name="([^"]+)"').firstMatch(header);
    if (nameMatch == null) continue;
    final name = nameMatch.group(1)!;
    final fnMatch = RegExp(r'filename="([^"]+)"').firstMatch(header);
    if (fnMatch != null) {
      fileParts.add((name: name, filename: fnMatch.group(1)!, content: content));
    } else {
      fields[name] = content;
    }
  }
  return _CapturedMultipart(fields: fields, fileParts: fileParts);
}

void main() {
  test('1. AppDiagnosticsLog 收集 debugPrint、脱敏令牌、持久化并生成报告', () async {
    final tmpDir = Directory.systemTemp.createTempSync('rc-diag-');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final log = AppDiagnosticsLog(logDirOverride: tmpDir);
    log.install();
    addTearDown(() => log.resetForTest());

    debugPrint('[ble] connected token=secret_abc123 Authorization: Bearer eyJabc.def.ghi');
    log.logAction('nav', 'open setting');
    log.logError('sync', 'timeout', error: StateError('socket closed'));

    await log.flush();
    final snap = await log.buildDiagnosticReport(
      crashStore: InMemoryStore(),
    );
    expect(snap.totalLines, greaterThanOrEqualTo(3));
    expect(snap.errorCount, greaterThanOrEqualTo(1));
    expect(snap.text, contains('[REDACTED]'));
    expect(snap.text, isNot(contains('secret_abc123')));
    expect(snap.text, isNot(contains('eyJabc.def.ghi')));
    expect(snap.text, contains('open setting'));

    // Reload from disk in a fresh instance
    final log2 = AppDiagnosticsLog(logDirOverride: tmpDir);
    await log2.loadPersistedTail();
    expect(log2.entries.length, greaterThanOrEqualTo(3));
  });

  test('2. FeedbackApiClient 校验 Bug 必带日志，以及新需求原始音频+转写文本同传', () async {
    final tmpDir = Directory.systemTemp.createTempSync('rc-fb-api-');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final requests = <_CapturedMultipart>[];
    final mockClient = MockClient((req) async {
      final ct = req.headers['content-type'] ?? '';
      requests.add(_parseRawMultipart(req.bodyBytes, ct));
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({
            'ok': true,
            'id': 'fb_test_1',
            'attachmentCount': 2,
            'message': '反馈已提交',
          }),
        ),
        201,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final client = FeedbackApiClient(
      baseUrl: 'https://ai-card.app.reai.com',
      httpClient: mockClient,
    );

    // Bug missing logs must fail client-side before sending
    final badRes = await client.submit(
      const FeedbackSubmitRequest(
        type: FeedbackType.bug,
        triggerSource: FeedbackTriggerSource.shake,
        title: 'bug',
        description: 'crashed',
        transcript: '',
        contact: 'u@example.com',
        userAccount: '',
        platform: 'ios',
        appVersion: '1.0.4',
        osVersion: '18.0',
        deviceModel: 'iPhone',
        hardwareInfo: '',
        logsText: '   ',
      ),
    );
    expect(badRes.ok, isFalse);
    expect(requests, isEmpty);

    // Feature with voice wav + transcript + raw attachment
    final voiceWav = File('${tmpDir.path}/voice.wav')
      ..writeAsBytesSync(encodeWav(Float32List(8000)));
    final res = await client.submit(
      FeedbackSubmitRequest(
        type: FeedbackType.feature,
        triggerSource: FeedbackTriggerSource.settings,
        title: '支持导出 Notion',
        description: '希望能一键导出到 Notion',
        transcript: '希望能一键导出到 Notion 数据库',
        contact: 'vip@client.com',
        userAccount: 'vip@client.com',
        platform: 'ios',
        appVersion: '1.0.4 (2026121601)',
        osVersion: '18.0',
        deviceModel: 'iPhone',
        hardwareInfo: '',
        logsText: '',
        voiceAudioPath: voiceWav.path,
        voiceDurationMs: 500,
        rawAttachments: [
          FeedbackRawAttachment(
            kind: 'raw_transcript',
            filename: 'rec_data.json',
            mimeType: 'application/json',
            title: '测试记录',
            bytes: utf8.encode('{"turns":[]}'),
          ),
        ],
      ),
    );
    expect(res.ok, isTrue, reason: res.message);
    expect(res.id, 'fb_test_1');
    expect(requests.length, 1);

    final captured = requests.first;
    final payload = jsonDecode(captured.fields['payload']!) as Map<String, dynamic>;
    expect(payload['type'], 'feature');
    expect(payload['transcript'], '希望能一键导出到 Notion 数据库');
    expect(
      captured.fileParts.any((f) => f.name == 'voice_audio' && f.filename == 'feature_voice.wav'),
      isTrue,
      reason: 'fileParts=${captured.fileParts.map((e) => '${e.name}:${e.filename}').toList()} fields=${captured.fields.keys.toList()}',
    );
    expect(
      captured.fileParts.any((f) => f.name == 'raw_data_0' && f.filename == 'rec_data.json'),
      isTrue,
    );
  });

  testWidgets('3. SettingPage 顶部展示「内容反馈」入口且在「账号与云端鉴权」之上', (
    tester,
  ) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: Scaffold(
          body: SettingPage(
            settings: SettingsStore(store: InMemoryStore()),
            agentConfig: AgentConfigStore(store: InMemoryStore()),
            onOpenFeedback: () => tapped = true,
          ),
        ),
      ),
    );
    await tester.pump();

    final fbEntry = find.byKey(const Key('set-feedback-entry'));
    final authEntry = find.byKey(const Key('set-auth-entry'));
    expect(fbEntry, findsOneWidget);
    expect(authEntry, findsOneWidget);
    expect(find.text('内容反馈'), findsOneWidget);
    expect(
      tester.getTopLeft(fbEntry).dy,
      lessThan(tester.getTopLeft(authEntry).dy),
    );

    await tester.tap(fbEntry);
    await tester.pump();
    expect(tapped, isTrue);
  });

  testWidgets('4. AppShell 首次打开展示摇一摇引导且确认后不再弹出，摇一摇唤起反馈页并防重入', (
    tester,
  ) async {
    final prefs = InMemoryStore();
    final fakeShake = _FakeShakeBackend();
    final store = AppStore();
    final device = DeviceStore(gateway: FakeCardGateway());
    final agentConfig = AgentConfigStore(store: InMemoryStore());
    addTearDown(() {
      device.dispose();
      agentConfig.dispose();
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: AppShell(
          store: store,
          device: device,
          agentConfig: agentConfig,
          showShakeFeedbackGuide: true,
          shakeBackend: fakeShake,
          prefs: prefs,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('shake-feedback-guide-dialog')), findsOneWidget);
    expect(find.text('遇到问题？使劲摇一摇手机'), findsOneWidget);
    expect(find.textContaining('使劲摇一摇手机'), findsWidgets);
    await tester.tap(find.byKey(const Key('shake-guide-confirm')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('shake-feedback-guide-dialog')), findsNothing);
    expect(await prefs.getBool('rc.feedback.shakeGuideShown.v104'), isTrue);

    // Emit shake -> opens FeedbackSheet
    expect(fakeShake.started, isTrue);
    fakeShake.emitShake();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fb-type-bug')), findsOneWidget);
    expect(find.byKey(const Key('fb-logs-card')), findsOneWidget);

    // Second shake while open does not stack another modal
    fakeShake.emitShake();
    await tester.pump();
    expect(find.byKey(const Key('fb-type-bug')), findsOneWidget);
  });

  testWidgets('5. FeedbackSheet 支持 Bug 必带日志+可选原始数据，以及新需求长语音转写与音频同传', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 932);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final tmpDir = Directory.systemTemp.createTempSync('rc-fb-ui-');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final recStore = RecordingStore(root: Directory('${tmpDir.path}/recs'));
    final recWav = File('${tmpDir.path}/recs/REC_001/raw.wav');
    await tester.runAsync(() async {
      await recWav.parent.create(recursive: true);
      await recWav.writeAsBytes(encodeWav(Float32List(4000)), flush: true);
      await recStore.save(
        RecordingFile(
          deviceName: 'REC_001.APM',
          session: 's1',
          seq: 1,
          startAtMs: DateTime(2026, 12, 16, 10, 0).millisecondsSinceEpoch,
          apmPath: '${tmpDir.path}/recs/REC_001/raw.apm',
          wavPath: recWav.path,
          durationMs: 12000,
          createdAtMs: DateTime(2026, 12, 16, 10, 1).millisecondsSinceEpoch,
          utterances: const [
            RawUtterance(
              id: 'u1',
              sliceId: '0001',
              startMs: 0,
              endMs: 1000,
              text: '测试原始句子',
            ),
          ],
        ),
      );
      await recStore.loadAll();
    });

    final captured = <_CapturedMultipart>[];
    final mockClient = MockClient((req) async {
      captured.add(
        _parseRawMultipart(req.bodyBytes, req.headers['content-type'] ?? ''),
      );
      return http.Response.bytes(
        utf8.encode(
          jsonEncode({'ok': true, 'id': 'fb_ui_99', 'attachmentCount': 2}),
        ),
        201,
        headers: const {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final voiceTmp = File('${tmpDir.path}/fb_voice.wav');
    final fakeAudio = _FakeFeedbackAudioBackend(voiceTmp);
    final recorder = FeedbackVoiceRecorder(
      backend: fakeAudio,
      transcribeSamples: (samples, {int sampleRate = 16000}) async =>
          '希望能把每周重点同步到日程里',
    );
    addTearDown(recorder.dispose);

    final diag = AppDiagnosticsLog(logDirOverride: Directory('${tmpDir.path}/logs'));
    diag.logError('ble', 'GATT write failed');

    // Part A: Bug mode with mandatory logs + optional raw data
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: Scaffold(
          body: FeedbackSheet(
            key: const Key('sheet-bug'),
            triggerSource: FeedbackTriggerSource.shake,
            apiClient: FeedbackApiClient(
              baseUrl: 'https://ai-card.app.reai.com',
              httpClient: mockClient,
            ),
            voiceRecorder: recorder,
            diagnosticsLog: diag,
            recordingStore: recStore,
            crashStore: InMemoryStore(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pumpAndSettle();

    // Logs preview
    final previewBtn = find.byKey(const Key('fb-logs-preview-btn'));
    expect(tester.widget<TextButton>(previewBtn).onPressed, isNotNull);
    await tester.ensureVisible(previewBtn);
    await tester.tap(previewBtn);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('fb-logs-preview-box')), findsOneWidget);
    expect(find.textContaining('GATT write failed'), findsOneWidget);

    // Raw data picker defaults unchecked -> open & select first recording
    final rawToggle = find.byKey(const Key('fb-raw-data-toggle'));
    await tester.ensureVisible(rawToggle);
    await tester.tap(rawToggle);
    await tester.pumpAndSettle();
    final check0 = find.byKey(const Key('fb-raw-check-0'));
    await tester.ensureVisible(check0);
    await tester.tap(check0);
    await tester.pump();

    final descField = find.byKey(const Key('fb-desc-input'));
    await tester.ensureVisible(descField);
    await tester.enterText(descField, '蓝牙偶尔写命令失败');
    await tester.ensureVisible(find.byKey(const Key('fb-submit-btn')));
    await tester.tap(find.byKey(const Key('fb-submit-btn')));
    for (var i = 0; i < 40 && find.byKey(const Key('fb-done-btn')).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    await tester.pump();

    expect(find.textContaining('fb_ui_99'), findsOneWidget);
    expect(captured.length, 1);
    expect(captured.first.fileParts.any((p) => p.name == 'logs'), isTrue);
    expect(captured.first.fileParts.any((p) => p.name == 'raw_data_0'), isTrue);

    // Part B: Feature mode with hold-to-speak voice + auto-transcribe
    captured.clear();
    await tester.pumpWidget(
      MaterialApp(
        theme: testTheme(),
        home: Scaffold(
          body: FeedbackSheet(
            key: const Key('sheet-feature'),
            triggerSource: FeedbackTriggerSource.settings,
            initialType: FeedbackType.feature,
            apiClient: FeedbackApiClient(
              baseUrl: 'https://ai-card.app.reai.com',
              httpClient: mockClient,
            ),
            voiceRecorder: recorder,
            diagnosticsLog: diag,
            recordingStore: recStore,
            crashStore: InMemoryStore(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final holdBtn = find.byKey(const Key('fb-voice-hold-btn'));
    await tester.ensureVisible(holdBtn);
    final gesture = await tester.startGesture(tester.getCenter(holdBtn));
    await tester.pump(const Duration(milliseconds: 700)); // trigger longPressStart
    await tester.pump();
    expect(fakeAudio.recording, isTrue, reason: 'longPressStart did not start fakeAudio');
    await gesture.up();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('fb-voice-clip-card')), findsOneWidget);
    expect(find.text('希望能把每周重点同步到日程里'), findsWidgets);

    await tester.ensureVisible(find.byKey(const Key('fb-submit-btn')));
    await tester.tap(find.byKey(const Key('fb-submit-btn')));
    for (var i = 0; i < 40 && find.byKey(const Key('fb-done-btn')).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump();
    }
    await tester.pump();

    expect(captured.length, 1);
    final featPayload =
        jsonDecode(captured.first.fields['payload']!) as Map<String, dynamic>;
    expect(featPayload['type'], 'feature');
    expect(featPayload['transcript'], '希望能把每周重点同步到日程里');
    expect(
      captured.first.fileParts.any((p) => p.name == 'voice_audio'),
      isTrue,
    );
  });
}
