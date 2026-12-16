/// 统一用户反馈界面 —— 支持 Bug 反馈（必带运行/报错日志 + 可选原始数据）与
/// 新需求反馈（文本 + 按住/长录语音自动转写，原始音频与文本一并提交至官网后台）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../core/models/recording.dart';
import '../core/platform/app_info.dart';
import '../core/storage/key_value_store.dart';
import '../core/store/device_store.dart';
import '../core/theme/tokens.dart';
import '../core/utils/rc_haptics.dart';
import '../services/auth_service.dart';
import '../services/feedback/app_diagnostics_log.dart';
import '../services/feedback/feedback_api_client.dart';
import '../services/feedback/feedback_voice_recorder.dart';
import '../services/net/model_gateway.dart';
import '../services/recordings/recording_store.dart';
import '../services/transcribe/model_manager_controller.dart';

class _SelectableRecording {
  _SelectableRecording({
    required this.recording,
    required this.title,
    required this.subtitle,
    required this.wavExists,
    required this.wavBytes,
  });

  final RecordingFile recording;
  final String title;
  final String subtitle;
  final bool wavExists;
  final int wavBytes;

  bool selected = false;
  bool includeTranscript = true;
  bool includeAudio = false;
}

class FeedbackSheet extends StatefulWidget {
  const FeedbackSheet({
    super.key,
    this.triggerSource = FeedbackTriggerSource.settings,
    this.initialType = FeedbackType.bug,
    this.apiClient,
    this.voiceRecorder,
    this.audioBackend,
    this.diagnosticsLog,
    this.device,
    this.auth,
    this.modelManager,
    this.modelGateway,
    this.recordingStore,
    this.crashStore,
  });

  final FeedbackTriggerSource triggerSource;
  final FeedbackType initialType;
  final FeedbackApiClient? apiClient;
  final FeedbackVoiceRecorder? voiceRecorder;
  final FeedbackAudioBackend? audioBackend;
  final AppDiagnosticsLog? diagnosticsLog;
  final DeviceStore? device;
  final AuthService? auth;
  final ModelManagerController? modelManager;
  final ModelGateway? modelGateway;
  final RecordingStore? recordingStore;
  final KeyValueStore? crashStore;

  static Future<void> show(
    BuildContext context, {
    FeedbackTriggerSource triggerSource = FeedbackTriggerSource.settings,
    FeedbackType initialType = FeedbackType.bug,
    FeedbackApiClient? apiClient,
    FeedbackVoiceRecorder? voiceRecorder,
    FeedbackAudioBackend? audioBackend,
    AppDiagnosticsLog? diagnosticsLog,
    DeviceStore? device,
    AuthService? auth,
    ModelManagerController? modelManager,
    ModelGateway? modelGateway,
    RecordingStore? recordingStore,
    KeyValueStore? crashStore,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => FractionallySizedBox(
        heightFactor: 0.92,
        child: FeedbackSheet(
          triggerSource: triggerSource,
          initialType: initialType,
          apiClient: apiClient,
          voiceRecorder: voiceRecorder,
          audioBackend: audioBackend,
          diagnosticsLog: diagnosticsLog,
          device: device,
          auth: auth,
          modelManager: modelManager,
          modelGateway: modelGateway,
          recordingStore: recordingStore,
          crashStore: crashStore,
        ),
      ),
    );
  }

  @override
  State<FeedbackSheet> createState() => _FeedbackSheetState();
}

class _FeedbackSheetState extends State<FeedbackSheet> {
  late FeedbackType _type = widget.initialType;
  late final TextEditingController _descCtrl = TextEditingController();
  late final TextEditingController _contactCtrl = TextEditingController(
    text: widget.auth?.session?.email?.trim().isNotEmpty == true
        ? widget.auth!.session!.email!.trim()
        : (widget.auth?.session?.account.trim() ?? ''),
  );

  late final FeedbackApiClient _apiClient =
      widget.apiClient ?? FeedbackApiClient();
  late final bool _ownsRecorder = widget.voiceRecorder == null;
  late final FeedbackVoiceRecorder _recorder =
      widget.voiceRecorder ??
      FeedbackVoiceRecorder(
        backend: widget.audioBackend,
        modelGateway: widget.modelGateway,
      );
  late final AppDiagnosticsLog _diag =
      widget.diagnosticsLog ?? AppDiagnosticsLog.instance;

  DiagnosticReportSnapshot? _logSnapshot;
  bool _loadingLogs = true;
  bool _showLogPreview = false;

  bool _featureAttachLogs = false;
  List<_SelectableRecording> _recordings = <_SelectableRecording>[];
  bool _loadingRecordings = true;
  bool _showRawPicker = false;

  // Voice recording state for feature requests
  StreamSubscription<FeedbackVoiceLevel>? _levelSub;
  StreamSubscription<int>? _maxDurSub;
  bool _isRecordingVoice = false;
  bool _handsFreeRecording = false;
  double _voiceLevel = 0.0;
  int _recordingMs = 0;
  FeedbackRecordedAudio? _recordedVoice;
  String _voiceTranscript = '';
  bool _transcribingVoice = false;
  String? _voiceHint;

  AudioPlayer? _audioPlayer;
  StreamSubscription<void>? _playerCompleteSub;
  bool _isPlayingVoice = false;

  bool _submitting = false;
  String? _errorMsg;
  FeedbackSubmitResult? _submittedResult;

  @override
  void initState() {
    super.initState();
    _diag.logAction(
      'feedback',
      'open FeedbackSheet (trigger=${widget.triggerSource.name})',
    );
    _levelSub = _recorder.levels.listen((evt) {
      if (!mounted) return;
      setState(() {
        _voiceLevel = evt.level;
        _recordingMs = evt.durationMs;
      });
    });
    _maxDurSub = _recorder.maxDurationReached.listen((_) {
      if (mounted && _isRecordingVoice) {
        unawaited(_finishVoiceRecording());
      }
    });
    unawaited(_loadDiagnostics());
    unawaited(_loadLocalRecordings());
  }

  Future<void> _loadDiagnostics() async {
    try {
      final snap = await _diag.buildDiagnosticReport(
        device: widget.device,
        auth: widget.auth,
        modelManager: widget.modelManager,
        crashStore: widget.crashStore,
      );
      if (mounted) {
        setState(() {
          _logSnapshot = snap;
          _loadingLogs = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _loadingLogs = false);
      }
    }
  }

  Future<void> _loadLocalRecordings() async {
    final store = widget.recordingStore;
    if (store == null && Platform.environment.containsKey('FLUTTER_TEST')) {
      if (mounted) setState(() => _loadingRecordings = false);
      return;
    }
    try {
      final rs = store ?? RecordingStore();
      final all = await rs.loadAll();
      final items = <_SelectableRecording>[];
      for (final rec in all.take(15)) {
        final title = _titleForRecording(rec);
        final durSec = (rec.durationMs / 1000).round();
        final durLabel = durSec >= 60
            ? '${durSec ~/ 60}分${durSec % 60}秒'
            : '$durSec秒';
        final dt = DateTime.fromMillisecondsSinceEpoch(rec.startAtMs);
        final timeStr =
            '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
        var wavExists = false;
        var wavBytes = 0;
        final wp = rec.wavPath;
        if (wp != null && wp.isNotEmpty) {
          final f = File(wp);
          if (f.existsSync()) {
            wavExists = true;
            wavBytes = await f.length();
          }
        }
        items.add(
          _SelectableRecording(
            recording: rec,
            title: title,
            subtitle: '$timeStr · $durLabel · ${rec.resolvedSourceDeviceLabel}',
            wavExists: wavExists,
            wavBytes: wavBytes,
          ),
        );
      }
      if (mounted) {
        setState(() {
          _recordings = items;
          _loadingRecordings = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _loadingRecordings = false);
      }
    }
  }

  static String _titleForRecording(RecordingFile rec) {
    for (final s in rec.segments) {
      if (s.title.trim().isNotEmpty) return s.title.trim();
    }
    for (final t in rec.turns) {
      if (t.text.trim().isNotEmpty) {
        final first = t.text.trim();
        return first.length > 24 ? '${first.substring(0, 24)}…' : first;
      }
    }
    for (final u in rec.utterances) {
      if (u.text.trim().isNotEmpty) {
        final first = u.text.trim();
        return first.length > 24 ? '${first.substring(0, 24)}…' : first;
      }
    }
    return rec.deviceName;
  }

  @override
  void dispose() {
    unawaited(_levelSub?.cancel());
    unawaited(_maxDurSub?.cancel());
    unawaited(_playerCompleteSub?.cancel());
    if (_audioPlayer != null) {
      unawaited(_audioPlayer!.dispose());
    }
    if (_isRecordingVoice) {
      unawaited(_recorder.cancelRecording());
    }
    if (_ownsRecorder) {
      _recorder.dispose();
    }
    _descCtrl.dispose();
    _contactCtrl.dispose();
    super.dispose();
  }

  Future<void> _beginVoiceRecording({required bool handsFree}) async {
    if (_isRecordingVoice || _submitting) return;
    await _stopAudioPlayback();
    setState(() {
      _errorMsg = null;
      _voiceHint = null;
    });
    final err = await _recorder.startRecording();
    if (!mounted) return;
    if (err != null) {
      setState(() => _voiceHint = err);
      return;
    }
    RCHaptics.light();
    setState(() {
      _isRecordingVoice = true;
      _handsFreeRecording = handsFree;
      _recordingMs = 0;
      _voiceLevel = 0.08;
    });
  }

  Future<void> _finishVoiceRecording() async {
    if (!_isRecordingVoice) return;
    final recorded = await _recorder.stopRecording();
    if (!mounted) return;
    RCHaptics.light();
    setState(() {
      _isRecordingVoice = false;
      _handsFreeRecording = false;
      _voiceLevel = 0.0;
    });

    if (recorded == null || recorded.path.isEmpty) {
      setState(() => _voiceHint = '未采集到有效录音，请再试一次');
      return;
    }

    setState(() {
      _recordedVoice = recorded;
      _transcribingVoice = true;
      _voiceHint = '正在转写语音内容…';
    });

    final res = await _recorder.transcribeWavFile(recorded.path);
    if (!mounted) return;
    setState(() {
      _transcribingVoice = false;
      if (res.text.isNotEmpty) {
        _voiceTranscript = res.text;
        final existing = _descCtrl.text.trim();
        _descCtrl.text = existing.isEmpty
            ? res.text
            : '$existing\n${res.text}';
        _voiceHint = res.usedCloudFallback
            ? '已完成云端转写，原始音频与文本将一并发送'
            : '已完成转写，可在上方继续修改或补充文字';
      } else {
        _voiceHint = res.error ?? '语音已保存，提交时将一并上传原始音频';
      }
    });
  }

  Future<void> _discardVoiceClip() async {
    await _stopAudioPlayback();
    final oldPath = _recordedVoice?.path;
    if (oldPath != null && oldPath.isNotEmpty) {
      try {
        final f = File(oldPath);
        if (f.existsSync()) await f.delete();
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _recordedVoice = null;
      _voiceTranscript = '';
      _voiceHint = null;
      _recordingMs = 0;
    });
  }

  Future<void> _togglePlayVoice() async {
    final path = _recordedVoice?.path;
    if (path == null || path.isEmpty) return;
    if (_isPlayingVoice) {
      await _stopAudioPlayback();
      return;
    }
    try {
      final player = _audioPlayer ??= AudioPlayer();
      _playerCompleteSub ??= player.onPlayerComplete.listen((_) {
        if (mounted) setState(() => _isPlayingVoice = false);
      });
      await player.play(DeviceFileSource(path));
      if (mounted) setState(() => _isPlayingVoice = true);
    } catch (_) {
      if (mounted) {
        setState(() => _voiceHint = '音频试听暂不可用，提交时仍会附上原始音频');
      }
    }
  }

  Future<void> _stopAudioPlayback() async {
    if (!_isPlayingVoice) return;
    try {
      await _audioPlayer?.stop();
    } catch (_) {}
    if (mounted) setState(() => _isPlayingVoice = false);
  }

  List<FeedbackRawAttachment> _buildSelectedRawAttachments() {
    final list = <FeedbackRawAttachment>[];
    for (final item in _recordings) {
      if (!item.selected) continue;
      final rec = item.recording;
      if (item.includeTranscript) {
        final jsonBytes = utf8.encode(
          const JsonEncoder.withIndent('  ').convert({
            'deviceName': rec.deviceName,
            'session': rec.session,
            'startAtMs': rec.startAtMs,
            'durationMs': rec.durationMs,
            'stage': rec.stage.name,
            'error': rec.error,
            'sourceLane': rec.resolvedSourceLane.name,
            'sourceDeviceLabel': rec.resolvedSourceDeviceLabel,
            'utterances': [for (final u in rec.utterances) u.toJson()],
            'turns': [for (final t in rec.turns) t.toJson()],
            'segments': [for (final s in rec.segments) s.toJson()],
          }),
        );
        list.add(
          FeedbackRawAttachment(
            kind: 'raw_transcript',
            filename: '${RecordingStore.dirNameFor(rec.deviceName)}_data.json',
            mimeType: 'application/json',
            title: '${item.title} · 转写与分段',
            bytes: jsonBytes,
            recordingId: rec.id,
          ),
        );
      }
      if (item.includeAudio && item.wavExists && rec.wavPath != null) {
        list.add(
          FeedbackRawAttachment(
            kind: 'raw_audio',
            filename: '${RecordingStore.dirNameFor(rec.deviceName)}.wav',
            mimeType: 'audio/wav',
            title: '${item.title} · 原始音频',
            filePath: rec.wavPath,
            recordingId: rec.id,
          ),
        );
      }
    }
    return list;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _errorMsg = null;
    });

    if (_isRecordingVoice) {
      await _finishVoiceRecording();
      if (!mounted) return;
    }

    final includeLogs = _type == FeedbackType.bug || _featureAttachLogs;
    final logsText = includeLogs
        ? (_logSnapshot?.text ??
              '=== 录音卡诊断报告 ===\n(无日志上下文)')
        : '';

    final desc = _descCtrl.text.trim();
    if (_type == FeedbackType.bug && desc.isEmpty) {
      setState(() => _errorMsg = '请简单描述你遇到的问题，方便快速定位');
      return;
    }
    if (_type == FeedbackType.feature &&
        desc.isEmpty &&
        _voiceTranscript.trim().isEmpty &&
        _recordedVoice == null) {
      setState(() => _errorMsg = '请填写需求说明，或按住语音按钮讲述你的想法');
      return;
    }

    setState(() => _submitting = true);

    final version = await appVersion();
    final dev = widget.device;
    final hardwareInfo = dev == null
        ? ''
        : (dev.isConnected
              ? '${dev.activeKind.displayModel} / 固件 ${dev.fwVersion.isEmpty ? "-" : dev.fwVersion} / 电量 ${dev.batteryKnown ? "${dev.battery}%" : "-"}'
              : '未连接外设');
    final rawAttachments = _buildSelectedRawAttachments();
    final titleSeed = desc.isNotEmpty
        ? desc
        : (_voiceTranscript.trim().isNotEmpty
              ? _voiceTranscript.trim()
              : (_type == FeedbackType.bug ? 'Bug 反馈' : '语音新需求反馈'));
    final firstLine = titleSeed.split('\n').first.trim();
    final title = firstLine.length > 60
        ? '${firstLine.substring(0, 60)}…'
        : firstLine;

    final req = FeedbackSubmitRequest(
      type: _type,
      triggerSource: widget.triggerSource,
      title: title,
      description: desc,
      transcript: _voiceTranscript.trim(),
      contact: _contactCtrl.text.trim(),
      userAccount: widget.auth?.session?.account ?? '',
      platform: Platform.operatingSystem,
      appVersion: version,
      osVersion: Platform.operatingSystemVersion,
      deviceModel: Platform.isIOS ? 'iPhone' : (Platform.isAndroid ? 'Android' : Platform.operatingSystem),
      hardwareInfo: hardwareInfo,
      logsText: logsText,
      voiceAudioPath: _type == FeedbackType.feature ? _recordedVoice?.path : null,
      voiceDurationMs: _type == FeedbackType.feature ? (_recordedVoice?.durationMs ?? 0) : 0,
      rawAttachments: rawAttachments,
    );

    final res = await _apiClient.submit(req);
    if (!mounted) return;
    if (!res.ok) {
      setState(() {
        _submitting = false;
        _errorMsg = res.message;
      });
      return;
    }

    _diag.logAction('feedback', 'submitted id=${res.id} type=${_type.name}');
    final vp = _recordedVoice?.path;
    if (vp != null && vp.isNotEmpty) {
      try {
        final f = File(vp);
        if (f.existsSync()) await f.delete();
      } catch (_) {}
    }

    setState(() {
      _submitting = false;
      _submittedResult = res;
    });
  }

  static String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String _formatClock(int ms) {
    final totalSec = (ms / 1000).floor().clamp(0, 3600);
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return ClipRRect(
      borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      child: Material(
        color: c.bg,
        child: Column(
          children: [
            _buildHeader(c),
            Divider(height: 1, color: c.sep),
            Expanded(
              child: _submittedResult != null
                  ? _buildSuccessView(c, _submittedResult!)
                  : _buildFormBody(c, bottomInset),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(RCColorScheme c) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
      child: Column(
        children: [
          Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: c.ax,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '内容反馈',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        color: c.label,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.triggerSource == FeedbackTriggerSource.shake
                          ? '已通过摇一摇快速唤起 · 直达产品与研发团队'
                          : 'Bug 排查与新需求都会直达后台处理',
                      style: TextStyle(fontSize: 12, color: c.sec),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const Key('fb-close-btn'),
                onPressed: () => Navigator.of(context).maybePop(),
                icon: Icon(Icons.close, color: c.sec),
                tooltip: '关闭',
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSuccessView(RCColorScheme c, FeedbackSubmitResult res) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: c.ok.withValues(alpha: 0.14),
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.check_rounded, color: c.okInk, size: 30),
          ),
          const SizedBox(height: 16),
          Text(
            '反馈已收到',
            style: TextStyle(
              fontSize: 20,
              fontWeight: FontWeight.w700,
              color: c.label,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            '感谢你的反馈，内容与附件已同步至官方后台。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 14, color: c.ink),
          ),
          if (res.id != null) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.sep),
              ),
              child: Text(
                '反馈单号：${res.id}',
                style: TextStyle(
                  fontSize: 12.5,
                  fontFamily: 'monospace',
                  color: c.sec,
                ),
              ),
            ),
          ],
          const SizedBox(height: 24),
          SizedBox(
            width: double.infinity,
            height: 46,
            child: FilledButton(
              key: const Key('fb-done-btn'),
              style: FilledButton.styleFrom(
                backgroundColor: c.label,
                foregroundColor: c.card,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => Navigator.of(context).maybePop(),
              child: const Text('完成'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFormBody(RCColorScheme c, double bottomInset) {
    return ListView(
      padding: EdgeInsets.fromLTRB(18, 14, 18, 24 + bottomInset),
      children: [
        _buildTypeSelector(c),
        const SizedBox(height: 16),
        if (_type == FeedbackType.feature) ...[
          _buildFeaturePromptBanner(c),
          const SizedBox(height: 12),
        ],
        _buildDescriptionField(c),
        if (_type == FeedbackType.feature) ...[
          const SizedBox(height: 14),
          _buildFeatureVoicePanel(c),
        ],
        const SizedBox(height: 16),
        _buildLogsSection(c),
        const SizedBox(height: 16),
        _buildRawDataSection(c),
        const SizedBox(height: 16),
        _buildContactField(c),
        if (_errorMsg != null) ...[
          const SizedBox(height: 12),
          Container(
            key: const Key('fb-error-banner'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: c.danger.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.danger.withValues(alpha: 0.35)),
            ),
            child: Text(
              _errorMsg!,
              style: TextStyle(fontSize: 13, color: c.danger),
            ),
          ),
        ],
        const SizedBox(height: 18),
        SizedBox(
          height: 48,
          child: FilledButton(
            key: const Key('fb-submit-btn'),
            style: FilledButton.styleFrom(
              backgroundColor: c.label,
              foregroundColor: c.card,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
            ),
            onPressed: _submitting ? null : _submit,
            child: _submitting
                ? SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.2,
                      color: c.card,
                    ),
                  )
                : Text(
                    _type == FeedbackType.bug
                        ? '提交 Bug 与日志'
                        : '提交新需求反馈',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildTypeSelector(RCColorScheme c) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Row(
        children: [
          Expanded(
            child: _TypeTab(
              key: const Key('fb-type-bug'),
              label: 'Bug 反馈',
              selected: _type == FeedbackType.bug,
              onTap: () => setState(() {
                _type = FeedbackType.bug;
                _errorMsg = null;
              }),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: _TypeTab(
              key: const Key('fb-type-feature'),
              label: '新需求',
              selected: _type == FeedbackType.feature,
              onTap: () => setState(() {
                _type = FeedbackType.feature;
                _errorMsg = null;
              }),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFeaturePromptBanner(RCColorScheme c) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.info.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.info.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.tips_and_updates_outlined, size: 18, color: c.info),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '尽量把你在什么场景、想解决什么问题说清楚——支持直接打字，或按住下方按钮用长语音慢慢讲（原始语音与转写文字会一起发给团队）。',
              style: TextStyle(fontSize: 12.5, height: 1.45, color: c.ink),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDescriptionField(RCColorScheme c) {
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _type == FeedbackType.bug ? '遇到了什么问题' : '你的想法与使用场景',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: c.label,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const Key('fb-desc-input'),
            controller: _descCtrl,
            minLines: 4,
            maxLines: 8,
            style: TextStyle(fontSize: 14, color: c.label, height: 1.5),
            decoration: InputDecoration(
              isCollapsed: true,
              border: InputBorder.none,
              hintText: _type == FeedbackType.bug
                  ? '例如：刚才连接录音卡同步时提示超时，操作步骤是……'
                  : '可以直接打字，或用下方语音按钮讲述（转写后会自动填入这里）…',
              hintStyle: TextStyle(fontSize: 13.5, color: c.sec),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFeatureVoicePanel(RCColorScheme c) {
    return Container(
      key: const Key('fb-voice-panel'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.mic_none_rounded, size: 18, color: c.label),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '语音表达想法（支持长语音）',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: c.label,
                  ),
                ),
              ),
              if (!_isRecordingVoice)
                TextButton(
                  key: const Key('fb-voice-handsfree-btn'),
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => _beginVoiceRecording(handsFree: true),
                  child: Text(
                    '点击长录',
                    style: TextStyle(fontSize: 12.5, color: c.info),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          if (_isRecordingVoice) ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: c.danger.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.danger.withValues(alpha: 0.3)),
              ),
              child: Row(
                children: [
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: c.danger,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          _handsFreeRecording
                              ? '正在长语音录制中… ${_formatClock(_recordingMs)} / 05:00'
                              : '松开即可结束录音并转写… ${_formatClock(_recordingMs)}',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: c.danger,
                          ),
                        ),
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(3),
                          child: LinearProgressIndicator(
                            value: _voiceLevel.clamp(0.06, 1.0),
                            minHeight: 4,
                            backgroundColor: c.sep,
                            valueColor: AlwaysStoppedAnimation<Color>(c.danger),
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_handsFreeRecording) ...[
                    const SizedBox(width: 10),
                    FilledButton(
                      key: const Key('fb-voice-stop-btn'),
                      style: FilledButton.styleFrom(
                        backgroundColor: c.danger,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        minimumSize: const Size(0, 34),
                      ),
                      onPressed: _finishVoiceRecording,
                      child: const Text('结束', style: TextStyle(fontSize: 12.5)),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
          ],
          if (!_handsFreeRecording)
            GestureDetector(
              key: const Key('fb-voice-hold-btn'),
              onLongPressStart: (_) => _beginVoiceRecording(handsFree: false),
              onLongPressEnd: (_) => _finishVoiceRecording(),
              onLongPressCancel: () => _finishVoiceRecording(),
              child: Container(
                height: 46,
                decoration: BoxDecoration(
                  color: _isRecordingVoice
                      ? c.danger
                      : c.label.withValues(alpha: 0.06),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _isRecordingVoice ? c.danger : c.ax,
                  ),
                ),
                alignment: Alignment.center,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.mic_rounded,
                      size: 18,
                      color: _isRecordingVoice ? Colors.white : c.label,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      _isRecordingVoice ? '正在聆听，松开结束录音' : '按住说话（松开自动转写）',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: _isRecordingVoice ? Colors.white : c.label,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          if (_recordedVoice != null) ...[
            const SizedBox(height: 10),
            Container(
              key: const Key('fb-voice-clip-card'),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: c.bg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.sep),
              ),
              child: Row(
                children: [
                  IconButton(
                    key: const Key('fb-voice-play-btn'),
                    onPressed: _togglePlayVoice,
                    icon: Icon(
                      _isPlayingVoice
                          ? Icons.stop_circle_outlined
                          : Icons.play_circle_outline,
                      color: c.label,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已录制语音 · ${_formatClock(_recordedVoice!.durationMs)}',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: c.label,
                          ),
                        ),
                        if (_transcribingVoice)
                          Text(
                            '正在转写为文字…',
                            style: TextStyle(fontSize: 11.5, color: c.info),
                          )
                        else
                          Text(
                            '提交时将随附原始音频与转写文本',
                            style: TextStyle(fontSize: 11.5, color: c.sec),
                          ),
                      ],
                    ),
                  ),
                  IconButton(
                    key: const Key('fb-voice-delete-btn'),
                    onPressed: _discardVoiceClip,
                    icon: Icon(Icons.delete_outline, size: 19, color: c.sec),
                    tooltip: '删除重录',
                  ),
                ],
              ),
            ),
          ],
          if (_voiceHint != null) ...[
            const SizedBox(height: 8),
            Text(
              _voiceHint!,
              style: TextStyle(fontSize: 12, color: c.sec),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildLogsSection(RCColorScheme c) {
    final isBug = _type == FeedbackType.bug;
    final snap = _logSnapshot;
    final summary = _loadingLogs
        ? '正在收集运行与报错日志…'
        : snap == null
            ? '暂无日志内容'
            : '${snap.totalLines} 条记录 · ${snap.errorCount} 条异常 · ${_formatBytes(snap.bytes)}';

    return Container(
      key: const Key('fb-logs-card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (isBug)
                Icon(Icons.lock_outline_rounded, size: 18, color: c.okInk)
              else
                Checkbox(
                  key: const Key('fb-logs-optional-check'),
                  value: _featureAttachLogs,
                  onChanged: (v) =>
                      setState(() => _featureAttachLogs = v ?? false),
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              const SizedBox(width: 6),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '运行与报错日志',
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: c.label,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: (isBug ? c.ok : c.sec).withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            isBug ? 'Bug 反馈必带' : '可选附带',
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w600,
                              color: isBug ? c.okInk : c.sec,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      summary,
                      style: TextStyle(fontSize: 12, color: c.sec),
                    ),
                  ],
                ),
              ),
              TextButton(
                key: const Key('fb-logs-preview-btn'),
                onPressed: snap == null
                    ? null
                    : () => setState(() => _showLogPreview = !_showLogPreview),
                child: Text(
                  _showLogPreview ? '收起' : '预览日志',
                  style: TextStyle(fontSize: 12.5, color: c.info),
                ),
              ),
            ],
          ),
          if (_showLogPreview && snap != null) ...[
            const SizedBox(height: 8),
            Container(
              key: const Key('fb-logs-preview-box'),
              width: double.infinity,
              constraints: const BoxConstraints(maxHeight: 180),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: c.bg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: c.sep),
              ),
              child: SingleChildScrollView(
                child: Text(
                  snap.text,
                  style: TextStyle(
                    fontSize: 11,
                    fontFamily: 'monospace',
                    height: 1.45,
                    color: c.ink,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRawDataSection(RCColorScheme c) {
    final selectedCount = _recordings.where((r) => r.selected).length;
    return Container(
      key: const Key('fb-raw-data-section'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            key: const Key('fb-raw-data-toggle'),
            onTap: () => setState(() => _showRawPicker = !_showRawPicker),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '选择性上传原始数据（默认不上传）',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.label,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _loadingRecordings
                            ? '正在扫描本机录音记录…'
                            : selectedCount > 0
                                ? '已勾选 $selectedCount 条记录用于协助排查'
                                : _recordings.isEmpty
                                    ? '本机暂无可附带的录音记录'
                                    : '按需勾选有问题的录音转写或原始音频（共 ${_recordings.length} 条可选）',
                        style: TextStyle(fontSize: 12, color: c.sec),
                      ),
                    ],
                  ),
                ),
                Icon(
                  _showRawPicker
                      ? Icons.keyboard_arrow_up
                      : Icons.keyboard_arrow_down,
                  color: c.sec,
                ),
              ],
            ),
          ),
          if (_showRawPicker && _recordings.isNotEmpty) ...[
            const SizedBox(height: 10),
            Divider(height: 1, color: c.sep),
            for (var i = 0; i < _recordings.length; i++) ...[
              _buildRecordingRow(c, _recordings[i], i),
              if (i < _recordings.length - 1) Divider(height: 1, color: c.sep),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildRecordingRow(
    RCColorScheme c,
    _SelectableRecording item,
    int index,
  ) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Checkbox(
                key: Key('fb-raw-check-$index'),
                value: item.selected,
                onChanged: (v) => setState(() {
                  item.selected = v ?? false;
                  if (item.selected && !item.includeTranscript && !item.includeAudio) {
                    item.includeTranscript = true;
                  }
                }),
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: c.label,
                      ),
                    ),
                    Text(
                      item.subtitle,
                      style: TextStyle(fontSize: 11.5, color: c.sec),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (item.selected)
            Padding(
              padding: const EdgeInsets.only(left: 36, top: 4),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  FilterChip(
                    key: Key('fb-raw-transcript-$index'),
                    label: const Text('原始转写与分段', style: TextStyle(fontSize: 12)),
                    selected: item.includeTranscript,
                    onSelected: (v) =>
                        setState(() => item.includeTranscript = v),
                  ),
                  if (item.wavExists)
                    FilterChip(
                      key: Key('fb-raw-audio-$index'),
                      label: Text(
                        '原始音频 (${_formatBytes(item.wavBytes)})',
                        style: const TextStyle(fontSize: 12),
                      ),
                      selected: item.includeAudio,
                      onSelected: (v) => setState(() => item.includeAudio = v),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildContactField(RCColorScheme c) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Row(
        children: [
          Text(
            '联系方式',
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: c.label,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: TextField(
              key: const Key('fb-contact-input'),
              controller: _contactCtrl,
              style: TextStyle(fontSize: 13.5, color: c.label),
              decoration: InputDecoration(
                isCollapsed: true,
                border: InputBorder.none,
                hintText: '邮箱 / 微信 / 手机号（选填，便于回访）',
                hintStyle: TextStyle(fontSize: 13, color: c.sec),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TypeTab extends StatelessWidget {
  const _TypeTab({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? c.label : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: selected ? c.card : c.sec,
          ),
        ),
      ),
    );
  }
}
