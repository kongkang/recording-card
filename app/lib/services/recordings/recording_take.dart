import 'dart:collection';

import '../../core/device/card_gateway.dart';
import '../../core/models/recording.dart';
import '../../core/models/segment_view.dart';

/// 一次录音内可回放的区间。共享音频文件中已删除的区间不再显示或播放。
class TakePart {
  const TakePart(this.file, this.startMs, this.endMs, this.offsetMs);

  final RecordingFile file;
  final int startMs;
  final int endMs;
  final int offsetMs;
  int get durationMs => endMs - startMs;

  bool contains(int ms) => ms >= startMs && (endMs == 0 || ms < endMs);
}

/// 按采集会话展示，不改写原始文件、话题、照片或引用 ID。
class RecordingTake {
  RecordingTake._();

  final List<TakePart> parts = [];
  final _aliases = <String>{};
  bool containsFile(String name) =>
      _aliases.contains(name) ||
      parts.any((part) => part.file.deviceName == name);
  String get id => parts.first.file.deviceName;
  int get startMs => parts.first.file.startAtMs + parts.first.startMs;
  int get durationMs => parts.last.offsetMs + parts.last.durationMs;

  String get title {
    for (final part in parts) {
      for (final segment in part.file.segments) {
        if (!part.contains(segment.startAtMs - part.file.startAtMs)) continue;
        final title = segment.title.trim();
        if (title.isNotEmpty &&
            !title.startsWith('实时切片') &&
            title != '未识别到语音') {
          return title;
        }
      }
    }
    return '录音 ${clock(DateTime.fromMillisecondsSinceEpoch(startMs))}';
  }

  static String clock(DateTime d) =>
      '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  /// 一个话题可能跨多次录音。只列出完全属于这次录音的整理结果。
  Iterable<SegmentView> organized(Iterable<SegmentView> views) {
    final names = {for (final part in parts) part.file.deviceName};
    return views.where((view) {
      if (!names.contains(view.file.deviceName)) return false;
      if (view.mergedChildren.any((v) => !names.contains(v.file.deviceName))) {
        return false;
      }
      final segment = view.segment;
      if (segment.fallback ||
          !view.file.allowSummary ||
          (segment.summary.trim().isEmpty && view.turns.isEmpty)) {
        return false;
      }
      return parts.any(
        (p) =>
            p.file.deviceName == view.file.deviceName &&
            p.contains(segment.startAtMs - p.file.startAtMs),
      );
    });
  }

  (int, int) locate(int elapsedMs) {
    final i = parts.lastIndexWhere((part) => part.offsetMs <= elapsedMs);
    final index = i < 0 ? 0 : i;
    final part = parts[index];
    return (
      index,
      part.startMs + (elapsedMs - part.offsetMs).clamp(0, part.durationMs),
    );
  }

  void _add(RecordingFile file, int start, int end) {
    parts.add(TakePart(file, start, end, parts.isEmpty ? 0 : durationMs));
  }

  void _append(RecordingFile file, Set<String> excluded) {
    final cuts = file.segments.where((s) => excluded.contains(s.id)).toList()
      ..sort((a, b) => a.startAtMs.compareTo(b.startAtMs));
    if (cuts.isEmpty) {
      _add(file, 0, file.durationMs);
      return;
    }
    if (cuts.length == file.segments.length) return;
    var cursor = 0;
    for (final cut in cuts) {
      final start = (cut.startAtMs - file.startAtMs).clamp(0, file.durationMs);
      final end = cut.endAtMs == null
          ? file.durationMs
          : (cut.endAtMs! - file.startAtMs).clamp(0, file.durationMs);
      if (cursor < start) _add(file, cursor, start);
      if (end > cursor) cursor = end;
    }
    if (cursor < file.durationMs) _add(file, cursor, file.durationMs);
  }

  static bool _isCardFile(RecordingFile f) =>
      f.resolvedSourceLane == RecordingSourceLane.ble &&
      f.deviceName.toUpperCase().endsWith('.APM') &&
      !f.isExternalImported;

  // 断档补传与实时片按时间对齐。只选一个播放源，已删时间段对两份音频均生效。
  // 扫描一次所有起止点，避免长录音的每个切片都要重新检查全部前序区间。
  void _joinBackfill(List<RecordingFile> files, Set<String> excluded) {
    final changes = SplayTreeMap<int, List<(int, bool)>>();
    void interval(int start, int end, int index) {
      if (end <= start) return;
      (changes[start] ??= []).add((index, true));
      (changes[end] ??= []).add((index, false));
    }

    final priority = <int>[];
    for (final (i, file) in files.indexed) {
      _aliases.add(file.deviceName);
      final card = _isCardFile(file);
      final ready =
          file.stage == RecordingStage.ready &&
          (file.wavPath?.isNotEmpty ?? false);
      // 用已完成的卡端文件补足断档。尚在补传时保留实时片。
      priority.add(
        !card
            ? 1
            : ready
            ? 0
            : 2,
      );
      final end = file.startAtMs + file.durationMs;
      interval(file.startAtMs, end, i);
      final cuts = file.segments.where((s) => excluded.contains(s.id)).toList();
      if (cuts.isNotEmpty && cuts.length == file.segments.length) {
        interval(file.startAtMs, end, -1);
      } else {
        for (final cut in cuts) {
          interval(cut.startAtMs, cut.endAtMs ?? end, -1);
        }
      }
    }
    final active = SplayTreeSet<int>((a, b) {
      final cmp = priority[a].compareTo(priority[b]);
      return cmp == 0 ? a.compareTo(b) : cmp;
    });
    int? source;
    var from = 0;
    var blocked = 0;
    for (final entry in changes.entries) {
      for (final (index, begin) in entry.value) {
        if (index < 0) {
          blocked += begin ? 1 : -1;
        } else if (begin) {
          active.add(index);
        } else {
          active.remove(index);
        }
      }
      final next = blocked > 0 ? null : active.firstOrNull;
      if (next == source) continue;
      if (source != null) {
        final file = files[source];
        _add(file, from - file.startAtMs, entry.key - file.startAtMs);
      }
      source = next;
      from = entry.key;
    }
  }

  static final _partSuffix = RegExp(r'#p\d+$');

  static List<RecordingTake> group(
    List<RecordingFile> files, {
    Set<String> excluded = const {},
  }) {
    final sorted = [...files]
      ..sort((a, b) {
        final time = a.startAtMs.compareTo(b.startAtMs);
        return time != 0 ? time : a.seq.compareTo(b.seq);
      });
    // 仅在固件会话号能唯一确定一次采集时关联补传。编号复用时保留独立记录。
    final captures = <String, Set<String>>{};
    for (final f in files) {
      final id = f.captureId?.trim() ?? '';
      if (id.isNotEmpty &&
          f.resolvedSourceLane == RecordingSourceLane.ble &&
          CardFile.isHexSession(f.session)) {
        captures.putIfAbsent(CardFile.sessionKey(f.session), () => {}).add(id);
      }
    }
    final groups = <List<RecordingFile>>[];
    final active = <(RecordingSourceLane, String), List<RecordingFile>>{};
    for (final file in sorted) {
      // 直播流自己的会话 ID 从开始到尾片保持不变，设备号可能稍后才到。
      var capture = file.captureId?.trim() ?? '';
      // 卡端列表和下载响应可能使用不同大小写的同一个会话号。
      final session = file.resolvedSourceLane == RecordingSourceLane.ble
          ? CardFile.sessionKey(file.session)
          : file.session.trim();
      final linked = captures[session];
      if (_isCardFile(file) && linked?.length == 1) capture = linked!.single;
      final key = (
        file.resolvedSourceLane,
        capture.isNotEmpty
            ? 'live:$capture'
            : session.isNotEmpty && !file.isExternalImported
            ? 'session:$session'
            : 'file:${file.deviceName.replaceFirst(_partSuffix, '')}',
      );
      final previous = active[key];
      final last = previous?.lastOrNull;
      final boundary =
          last != null &&
          capture.isEmpty &&
          (last.explicitSessionEnd ||
              last.segments.any((s) => s.explicitSessionEnd) ||
              (file.seq > 0 && last.seq > 0 && file.seq <= last.seq));
      final group = previous == null || boundary ? <RecordingFile>[] : previous;
      if (group != previous) {
        active[key] = group;
        groups.add(group);
      }
      group.add(file);
      if (capture.isEmpty &&
          (file.explicitSessionEnd ||
              file.segments.any((s) => s.explicitSessionEnd))) {
        active.remove(key);
      }
    }
    final result = <RecordingTake>[];
    for (final group in groups.reversed) {
      final take = RecordingTake._();
      if (group.any(_isCardFile) &&
          group.any((f) => f.captureId?.isNotEmpty == true)) {
        take._joinBackfill(group, excluded);
      } else {
        for (final file in group) {
          take._append(file, excluded);
        }
      }
      if (take.parts.isNotEmpty) result.add(take);
    }
    return result;
  }
}
