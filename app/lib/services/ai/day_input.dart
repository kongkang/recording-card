import 'dart:convert';
import 'dart:math' as math;

import '../../core/models/day_organization.dart';
import '../../core/models/record.dart';
import '../../core/models/segment_view.dart';
import '../../core/models/summary.dart';
import '../transcribe/utterance_builder.dart';

typedef DayRow = ({
  String id,
  String title,
  int startMs,
  int endMs,
  bool folded,
});
typedef DayLine = ({DayEvidence source, String text, int startMs});

/// 当地自然日的不可变快照。录音名称、原始 ID 和说话人等仅供本机查看。
class DayInput {
  DayInput._(this.date, this.rows, this.lines, this.skipped);

  final String date;
  final List<DayRow> rows;
  final List<DayLine> lines;
  final int skipped;
  late final int startMs = rows.first.startMs;
  late final int endMs = rows.map((r) => r.endMs).reduce(math.max);
  late final String range = rows.isEmpty
      ? ''
      : '${clock(startMs)}–${clock(endMs)}';
  late final Set<String> foldedIds = {
    for (final r in rows)
      if (r.folded) r.id,
  };

  // 允许改名和重新标记说话人，不为这些本机编辑重新计费。
  late final String digest = dayDigest(
    jsonEncode([
      date,
      for (final row in rows) [row.id, row.startMs, row.endMs],
      for (final line in lines)
        [line.source.eventId, line.startMs, line.source.digest],
    ]),
  );

  static String clock(int ms) {
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
  }

  static String keyFor(DateTime local) =>
      local.toIso8601String().split('T').first;
  static String ref(int i) => 'r${(i + 1).toString().padLeft(3, '0')}';

  /// 唯一上行数据白名单。原话作为 JSON 字符串，保留换行而不混淆引用编号。
  String payload() => jsonEncode({
    'date': date,
    'lines': [
      for (var i = 0; i < lines.length; i++)
        {'id': ref(i), 'time': clock(lines[i].startMs), 'text': lines[i].text},
    ],
  });

  DayOrganization get metadata => DayOrganization(
    date: date,
    digest: digest,
    foldedIds: foldedIds,
    evidence: [for (final line in lines) line.source],
  );

  factory DayInput.collect({
    required DateTime now,
    required Iterable<RecordEvent> events,
    required Map<String, SegmentView> views,
    required ({int startMs, int endMs}) Function(RecordEvent) window,
    required bool Function(RecordEvent) folded,
    required Set<String> excluded,
  }) {
    final start = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final end = DateTime(
      now.year,
      now.month,
      now.day + 1,
    ).millisecondsSinceEpoch;
    final rows = <DayRow>[];
    final lines = <DayLine>[];
    final seen = <String>{};
    var skipped = 0;
    for (final event in events) {
      if (excluded.contains(event.id) ||
          !seen.add(event.id) ||
          isSilentPlaceholderEvent(event)) {
        continue;
      }
      final view = views[event.id];
      if (view == null && event.dayOffset != 0) continue;
      final bounds = window(event);
      final duration = view == null ? parseDurationSeconds(event.dur) : null;
      final span = (
        startMs: bounds.startMs,
        endMs: duration == null
            ? bounds.endMs
            : bounds.startMs + duration * 1000,
      );
      if (span.startMs < start || span.startMs >= end) continue;
      if (event.live) {
        skipped++;
        continue;
      }
      final raw = event.raw.any((t) => isMeaningfulSpeechText(t.text));
      final turns = raw ? event.raw : event.dialog;
      final before = lines.length;
      for (var i = 0; i < turns.length; i++) {
        final turn = turns[i];
        final text = turn.text.trim();
        if (!isMeaningfulSpeechText(text)) continue;
        final rawLine = raw && view != null && i < view.utterances.length
            ? view.utterances[i]
            : null;
        final polished = !raw && view != null && i < view.turns.length
            ? view.turns[i]
            : null;
        final relative = rawLine?.startMs ?? polished?.startMs;
        final stamp = RegExp(
          r'(\d{1,2}):(\d{2})(?::(\d{2}))?',
        ).firstMatch(turn.src);
        final at = relative != null && view != null
            ? view.file.startAtMs + relative
            : stamp == null
            ? span.startMs
            : DateTime(
                now.year,
                now.month,
                now.day,
                int.parse(stamp[1]!),
                int.parse(stamp[2]!),
                int.parse(stamp[3] ?? '0'),
              ).millisecondsSinceEpoch;
        // 无绝对时间的导入转写，跨零点后的时钟会小于该条录音的开始时间。
        if (at < start ||
            at >= end ||
            (relative == null &&
                span.endMs >= end &&
                at < span.startMs - 59999)) {
          continue;
        }
        final evidence = DayEvidence(
          eventId: event.id,
          index: i,
          raw: raw,
          time:
              RegExp(r'\d{1,2}:\d{2}').firstMatch(turn.src)?.group(0) ??
              event.time,
          digest: dayDigest(text),
          utteranceId: rawLine?.id,
        );
        lines.add((source: evidence, text: text, startMs: at));
      }
      if (lines.length == before) {
        skipped++;
        continue;
      }
      rows.add((
        id: event.id,
        title: event.title.trim().isEmpty ? '未命名记录' : event.title,
        startMs: span.startMs,
        endMs: span.endMs.clamp(span.startMs, end - 1),
        folded: folded(event),
      ));
    }
    rows.sort(
      (a, b) => a.startMs == b.startMs
          ? a.id.compareTo(b.id)
          : a.startMs.compareTo(b.startMs),
    );
    lines.sort((a, b) {
      if (a.startMs != b.startMs) return a.startMs.compareTo(b.startMs);
      if (a.source.eventId != b.source.eventId) {
        return a.source.eventId.compareTo(b.source.eventId);
      }
      return a.source.index.compareTo(b.source.index);
    });
    return DayInput._(
      keyFor(now),
      List.unmodifiable(rows),
      List.unmodifiable(lines),
      skipped,
    );
  }
}
