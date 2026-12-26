import 'dart:async';

import 'package:flutter/material.dart';

import '../core/models/recording.dart';
import '../core/models/summary.dart';
import '../core/store/agent_config_store.dart';
import '../core/store/app_store.dart';
import '../core/store/device_store.dart';
import '../core/store/settings_store.dart';
import '../core/theme/tokens.dart';
import '../services/audio/recording_status.dart';
import '../services/recordings/recording_take.dart';
import '../services/segment/section_copy.dart';
import '../widgets/raw_audio_player.dart';
import '../widgets/store_scope.dart';
import 'styles/styled_chrome.dart';

String _duration(int ms) {
  final d = Duration(milliseconds: ms);
  String pair(int n) => n.toString().padLeft(2, '0');
  return [
    if (d.inHours > 0) pair(d.inHours),
    pair(d.inMinutes % 60),
    pair(d.inSeconds % 60),
  ].join(':');
}

String _date(RecordingTake t) {
  final d = DateTime.fromMillisecondsSinceEpoch(t.startMs);
  return '${d.year}/${d.month}/${d.day} ${RecordingTake.clock(d)}';
}

class DemandPage extends StatefulWidget {
  const DemandPage({
    super.key,
    required this.device,
    required this.settings,
    required this.agentConfig,
    required this.levels,
  });
  final DeviceStore device;
  final SettingsStore settings;
  final AgentConfigStore agentConfig;
  final RecordingLevels levels;
  @override
  State<DemandPage> createState() => _DemandPageState();
}

class _DemandPageState extends State<DemandPage> {
  bool _observedRecording = false;
  String? _savedFile;
  Timer? _noticeTimer;
  @override
  void initState() {
    super.initState();
    widget.device.retainClock();
    widget.device.addListener(_trackRecording);
    _trackRecording();
  }

  void _trackRecording() {
    if (!widget.device.hasActiveRecording) return;
    _observedRecording = true;
    _noticeTimer?.cancel();
    _savedFile = null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final saved = StoreScope.of(context).lastCompletedFile;
    if (!_observedRecording ||
        saved == null ||
        widget.device.hasActiveRecording) {
      return;
    }
    _observedRecording = false;
    _savedFile = saved;
    _noticeTimer?.cancel();
    _noticeTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _savedFile = null);
    });
  }

  @override
  void dispose() {
    _noticeTimer?.cancel();
    widget.device.removeListener(_trackRecording);
    widget.device.releaseClock();
    super.dispose();
  }

  Future<void> _showError(String message) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('录音提示'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _toggle() async {
    final device = widget.device;
    String? error;
    try {
      if (device.isWatchFallbackRecording) {
        await device.stopWatchFailoverRecording();
      } else if (device.isPhoneRecording) {
        await device.stopPhoneRecording();
        error = device.phoneRecordingError;
      } else if (device.isConnected) {
        error = await device.setRecordingState(!device.isRecording);
      } else if (!await device.startPhoneRecording(
        islandEnabled: widget.agentConfig.islandEnabled,
      )) {
        error = device.phoneRecordingError ?? '本机麦克风无法启动';
      }
    } on Object catch (e) {
      error = e.toString();
    }
    if (error != null) {
      await _showError(error);
    } else if (mounted) {
      StoreScope.of(context).setFilter(FeedFilter.all);
    }
  }

  Widget _panel(BuildContext context, RecordingTake? saved) {
    final d = widget.device;
    final c = context.rc;
    final active = d.hasActiveRecording;
    final prefs = widget.settings;
    final busy =
        d.recordingBusy ||
        d.phoneRecordingBusy ||
        d.watchFailoverBusy ||
        d.isLinkBusy;
    final physical =
        d.isConnected &&
        !d.activeCapabilities.hasRemoteRecordControl &&
        !d.isCompanionRecording;
    final output = !prefs.transcribe
        ? '仅录音'
        : prefs.originalOnly
        ? '只要原文'
        : [
            '转写',
            if (prefs.autoPolish) '润色',
            if (prefs.autoSummary) '总结',
          ].join(' · ');
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: c.card,
        border: Border.all(color: c.sep),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                d.isConnected ? Icons.bluetooth : Icons.mic_none_rounded,
                size: 17,
                color: c.ink,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  !active && !d.isConnected
                      ? '本机麦克风'
                      : d.activeRecordingDeviceLabel,
                  style: TextStyle(fontSize: 13, color: c.ink),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          FittedBox(
            child: Text(
              activeRecordingClock(d),
              key: const Key('take-clock'),
              style: TextStyle(
                color: c.label,
                fontSize: 40,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 9),
            child: RepaintBoundary(
              child: CustomPaint(
                key: const Key('take-wave'),
                size: const Size(double.infinity, 28),
                painter: _LevelPainter(
                  active ? widget.levels : null,
                  active ? const Color(0xFFE0422E) : c.ax,
                ),
              ),
            ),
          ),
          if (physical)
            Text(active ? '请用机身按键停止录音' : '请用机身按键开始录音')
          else
            FilledButton.icon(
              key: const Key('take-toggle'),
              onPressed: busy ? null : _toggle,
              style: FilledButton.styleFrom(
                backgroundColor: active ? const Color(0xFFCF3829) : c.label,
                foregroundColor: active ? Colors.white : c.bg,
                minimumSize: const Size(162, 50),
              ),
              icon: Icon(
                active ? Icons.stop_rounded : Icons.circle,
                color: active ? Colors.white : const Color(0xFFFF6048),
                size: 20,
              ),
              label: Text(
                busy
                    ? '请稍候'
                    : active
                    ? '停止并保存'
                    : '开始录音',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          const SizedBox(height: 10),
          Text(
            active
                ? '录音中 · $output'
                : saved != null
                ? '已保存 1 条录音 · ${_duration(saved.durationMs)}'
                : output,
            key: const Key('take-notice'),
            style: TextStyle(
              fontSize: 12,
              color: !active && saved != null ? c.okInk : c.sec,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = StoreScope.of(context);
    final c = context.rc;
    final takes = store.recordingTakes;
    final history = store.filter == FeedFilter.summary;
    final saved = _savedFile == null || store.liveSaveError != null
        ? null
        : takes.where((t) => t.containsFile(_savedFile!)).firstOrNull;
    final sums = store.summaries
        .where((s) => s.state == SummaryState.done)
        .toList();
    final count = history ? sums.length : takes.length;
    final error = store.liveSaveError ?? store.loadError ?? store.syncError;
    return RefreshIndicator(
      key: const Key('demand-home'),
      onRefresh: () async {
        if (history) {
          await store.refreshSummariesOnly();
          return;
        }
        if (widget.device.isConnected && !widget.device.hasActiveRecording) {
          final error = await store.syncRecordings();
          if (error != null) await _showError(error);
        } else {
          await store.refreshFromStore();
        }
      },
      child: ListView.builder(
        key: const Key('take-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 112),
        itemCount: 1 + count,
        itemBuilder: (context, i) {
          if (i == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '录音',
                        style: TextStyle(
                          color: c.label,
                          fontSize: 26,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('demand-settings'),
                      onPressed: () => store.go(RootTab.setting),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('按需录音', style: TextStyle(color: c.ink)),
                          Icon(Icons.expand_more, size: 18, color: c.ink),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                ListenableBuilder(
                  listenable: widget.device,
                  builder: (ctx, _) => _panel(ctx, saved),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        history ? '历史总结' : '我的录音',
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                          color: c.label,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('demand-history'),
                      onPressed: () => store.setFilter(
                        history ? FeedFilter.all : FeedFilter.summary,
                      ),
                      child: Text(
                        history ? '返回录音' : '历史总结',
                        style: TextStyle(color: c.ink),
                      ),
                    ),
                  ],
                ),
                if (error != null) Text(error),
                if (count == 0 && error == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 24),
                    child: Center(
                      child: Text(
                        history ? '还没有总结' : '还没有录音',
                        style: TextStyle(color: c.sec),
                      ),
                    ),
                  ),
              ],
            );
          }
          final take = history ? null : takes[i - 1];
          final sum = history ? sums[i - 1] : null;
          final status = take == null
              ? ''
              : take.parts.any((p) => p.file.stage == RecordingStage.failed)
              ? ' · 处理失败'
              : take.parts.any((p) => p.file.stage != RecordingStage.ready)
              ? widget.settings.transcribe
                    ? ' · 等待转写'
                    : ' · 仅录音'
              : '';
          return Material(
            color: c.card,
            clipBehavior: Clip.antiAlias,
            borderRadius: BorderRadius.vertical(
              top: Radius.circular(i == 1 ? 16 : 0),
              bottom: Radius.circular(i == count ? 16 : 0),
            ),
            child: ListTile(
              key: Key('take-row-${take?.id ?? sum!.id}'),
              leading: DecoratedBox(
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Icon(
                    history ? Icons.article_outlined : Icons.graphic_eq_rounded,
                    color: c.ink,
                    size: 20,
                  ),
                ),
              ),
              title: Text(
                take?.title ?? sum?.title ?? '总结',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: c.label,
                  fontWeight: FontWeight.w600,
                  fontSize: 15,
                ),
              ),
              subtitle: Text(
                take == null ? sum!.time : '${_date(take)}$status',
                style: TextStyle(color: c.sec, fontSize: 12),
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (take != null)
                    Text(
                      _duration(take.durationMs),
                      style: TextStyle(color: c.sec, fontSize: 12),
                    ),
                  Icon(Icons.chevron_right, color: c.ax, size: 18),
                ],
              ),
              onTap: () => take == null
                  ? store.openSum(sum!.id, fresh: true)
                  : store.navSub(RouteEntry('take', take.id), fresh: true),
            ),
          );
        },
      ),
    );
  }
}

class _LevelPainter extends CustomPainter {
  _LevelPainter(this.levels, this.color) : super(repaint: levels);
  final RecordingLevels? levels;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final brush = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = 1.5;
    final count = levels?.length ?? 56;
    final middle = size.height / 2;
    for (var i = 0; i < count; i++) {
      final x = (i + 0.5) * size.width / count;
      final radius = 1.1 + (levels?[i] ?? 0) * (middle - 2);
      canvas.drawLine(
        Offset(x, middle - radius),
        Offset(x, middle + radius),
        brush,
      );
    }
  }

  @override
  bool shouldRepaint(_LevelPainter old) =>
      levels != old.levels || color != old.color;
}

class TakeDetailPage extends StatefulWidget {
  const TakeDetailPage({super.key, required this.id});
  final String id;
  @override
  State<TakeDetailPage> createState() => _TakeDetailPageState();
}

class _TakeDetailPageState extends State<TakeDetailPage> {
  final _player = GlobalKey<RawAudioPlayerState>();
  int index = 0;
  bool edited = false;

  void _seek(int i, int ms, {bool play = true}) {
    if (!mounted) return;
    setState(() => index = i);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && index == i) {
        _player.currentState?.seekToFileMs(ms, autoPlay: play);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final store = StoreScope.of(context);
    final take = store.recordingTakes
        .where((t) => t.containsFile(widget.id))
        .firstOrNull;
    if (take == null) return Center(child: Text(store.loadError ?? '未找到这条录音'));
    final parts = take.parts;
    final current = index.clamp(0, parts.length - 1);
    final part = parts[current];
    final c = context.rc;
    final lines = <(int, int, int, String)>[];
    final organized = take.organized(store.segmentViews.values).toList()
      ..sort((a, b) => a.segment.startAtMs.compareTo(b.segment.startAtMs));
    final hasEdited =
        organized.isNotEmpty ||
        parts.any(
          (p) =>
              p.file.allowPolish &&
              p.file.utterances.isNotEmpty &&
              p.file.turns.isNotEmpty,
        );
    final showEdited = hasEdited && edited;
    var hasLegacyText = false;
    for (final (i, p) in parts.indexed) {
      final f = p.file;
      void line(int ms, String text) {
        if (!p.contains(ms) || text.trim().isEmpty) return;
        lines.add((i, ms, p.offsetMs + ms - p.startMs, text));
      }

      if (f.turns.isNotEmpty &&
          (f.utterances.isEmpty || (showEdited && f.allowPolish))) {
        for (final t in f.turns) {
          line(t.startMs, t.text);
        }
        hasLegacyText |= f.utterances.isEmpty;
      } else if (f.utterances.isNotEmpty) {
        for (final u in f.utterances) {
          line(u.startMs, u.text);
        }
      } else {
        final content = f.segments.where(SectionCopy.hasStoredText);
        for (final s in content) {
          hasLegacyText = true;
          line(
            (s.startAtMs - f.startAtMs).clamp(0, f.durationMs),
            SectionCopy.storedText(s),
          );
        }
        if (content.isEmpty) {
          line(
            p.startMs,
            f.error ?? (f.stage == RecordingStage.ready ? '未识别到语音' : '等待转写'),
          );
        }
      }
    }
    lines.sort((a, b) => a.$3.compareTo(b.$3));
    final rawLabel = hasLegacyText ? '录音文字' : '转写原文';
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            take.title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.bold,
              color: c.label,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Text(
              '${_date(take)} · ${_duration(take.durationMs)}',
              style: TextStyle(fontSize: 13, color: c.sec),
            ),
          ),
          RawAudioPlayer(
            key: _player,
            fileKey: part.file.deviceName,
            wavPath: part.file.wavPath,
            durationHintMs: part.file.durationMs,
            clipStartMs: part.startMs,
            clipEndMs: part.endMs < part.file.durationMs ? part.endMs : null,
            allowDelete: false,
            directOnly: true,
            timelineOffsetMs: part.offsetMs,
            timelineDurationMs: take.durationMs > 0 ? take.durationMs : null,
            onTimelineSeek: take.durationMs <= 0
                ? null
                : (elapsed, playing) {
                    final (i, ms) = take.locate(elapsed);
                    _seek(i, ms, play: playing);
                  },
            onCompleted: () {
              if (current + 1 < parts.length) {
                _seek(current + 1, parts[current + 1].startMs);
              } else if (current > 0) {
                setState(() => index = 0);
              }
            },
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  showEdited ? '整理结果' : rawLabel,
                  style: TextStyle(
                    color: c.label,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (hasEdited)
                TextButton(
                  key: const Key('take-output'),
                  onPressed: () => setState(() => edited = !edited),
                  child: Text(
                    showEdited ? rawLabel : '查看整理结果',
                    style: TextStyle(color: c.ink),
                  ),
                ),
            ],
          ),
          Expanded(
            child: ListView.builder(
              key: const Key('take-transcript'),
              padding: const EdgeInsets.only(bottom: 64),
              itemCount: lines.length + (showEdited ? organized.length : 0),
              itemBuilder: (context, i) {
                if (showEdited && i < organized.length) {
                  final section = organized[i].segment;
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(section.title),
                    subtitle: Text(
                      section.summary.isNotEmpty
                          ? section.summary
                          : section.brief,
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () async {
                      await _player.currentState?.pausePlayback();
                      if (mounted) store.openDetail(section.id);
                    },
                  );
                }
                final (fileIndex, ms, absolute, text) =
                    lines[i - (showEdited ? organized.length : 0)];
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    text,
                    style: TextStyle(
                      color: c.label,
                      fontSize: 16,
                      height: 1.55,
                    ),
                  ),
                  subtitle: Text(
                    _duration(absolute),
                    style: TextStyle(color: c.sec, fontSize: 12),
                  ),
                  onTap: () => _seek(fileIndex, ms),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
