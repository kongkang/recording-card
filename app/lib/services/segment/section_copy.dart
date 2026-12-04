/// 清洗阶段标题 / 摘要字段映射。
///
/// 模型可能只回 `summary`，也可能同时给 `brief` / `overview`。
/// 用户可见的事件卡摘要优先用 `summary`，并回填到现有 `brief` / `overview`，
/// 避免中长轮因为字段名不一致而把摘要丢掉。
library;

import '../transcribe/utterance_builder.dart';
import 'audio_source_classifier.dart';

class SectionCopy {
  const SectionCopy({
    required this.title,
    required this.brief,
    required this.overview,
    required this.summary,
    this.audioSource = '',
    this.audioSourceReason = '',
  });

  final String title;
  final String brief;
  final String overview;
  final String summary;
  final String audioSource;
  final String audioSourceReason;

  factory SectionCopy.fromModel(Map<dynamic, dynamic> map) {
    String read(String key) => '${map[key] ?? ''}'.trim();
    final title = read('title');
    final summary = read('summary');
    final briefRaw = read('brief');
    final overviewRaw = read('overview');
    final brief = briefRaw.isNotEmpty ? briefRaw : summary;
    final overview = overviewRaw.isNotEmpty
        ? overviewRaw
        : (summary.isNotEmpty ? summary : brief);
    final resolvedSummary = summary.isNotEmpty ? summary : brief;
    final rawSource = read('audioSource').isNotEmpty
        ? read('audioSource')
        : read('audio_source');
    final source = rawSource.isEmpty ? '' : AudioSourceKind.normalize(rawSource);
    final reason = read('audioSourceReason').isNotEmpty
        ? read('audioSourceReason')
        : read('audio_source_reason');
    return SectionCopy(
      title: title,
      brief: brief,
      overview: overview,
      summary: resolvedSummary,
      audioSource: source,
      audioSourceReason: reason,
    );
  }

  /// 事件卡 2–3 行生活摘要：优先 summary，否则 brief。
  String get cardSummary => summary.isNotEmpty ? summary : brief;

  static final RegExp _legacyRawPattern = RegExp(
    r'^实时切片\s*#?\d*(?:（未识别到人声）)?$',
  );

  static String _truncateText(String text, int maxLen) {
    final clean = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.length <= maxLen) return clean;
    return '${clean.substring(0, maxLen)}…';
  }

  static bool _isUsableDescription(String text) {
    final t = text.trim();
    if (t.isEmpty) return false;
    if (!isMeaningfulSpeechText(t)) return false;
    if (_legacyRawPattern.hasMatch(t)) return false;
    if (isNoiseOrFillerText(t)) return false;
    return true;
  }

  /// 统一生成与描述严格同源一致的标题与摘要字段，杜绝 `"嗯，好的"` 标题与标题/描述脱节。
  static SectionCopy resolveConsistent({
    required String title,
    required String brief,
    required String overview,
    required String summary,
    required String bodySeedText,
    String fallbackTitle = '语音片段',
    String audioSource = '',
    String audioSourceReason = '',
  }) {
    final cleanedSeed = bodySeedText.replaceAll(RegExp(r'\s+'), ' ').trim();
    final candidateBrief = _isUsableDescription(brief)
        ? brief.trim()
        : (_isUsableDescription(summary)
              ? summary.trim()
              : (_isUsableDescription(overview) ? overview.trim() : ''));
    final resolvedBrief = candidateBrief.isNotEmpty
        ? candidateBrief
        : (isMeaningfulSpeechText(cleanedSeed)
              ? _truncateText(cleanedSeed, 68)
              : '尚无摘要');

    final candidateOverview = _isUsableDescription(overview)
        ? overview.trim()
        : (_isUsableDescription(summary) ? summary.trim() : '');
    final resolvedOverview = candidateOverview.isNotEmpty
        ? candidateOverview
        : (candidateBrief.isNotEmpty
              ? candidateBrief
              : (isMeaningfulSpeechText(cleanedSeed)
                    ? _truncateText(cleanedSeed, 120)
                    : resolvedBrief));

    final resolvedSummary = _isUsableDescription(summary)
        ? summary.trim()
        : resolvedBrief;

    final rawTitle = title.trim();
    final String resolvedTitle;
    if (!isMeaninglessTitle(rawTitle)) {
      resolvedTitle = rawTitle;
    } else {
      final titleSeed = candidateBrief.isNotEmpty
          ? candidateBrief
          : (candidateOverview.isNotEmpty ? candidateOverview : cleanedSeed);
      resolvedTitle = buildReadableFallbackTitle(
        titleSeed,
        fallback: fallbackTitle,
      );
    }

    return SectionCopy(
      title: resolvedTitle,
      brief: resolvedBrief,
      overview: resolvedOverview,
      summary: resolvedSummary,
      audioSource: audioSource.trim(),
      audioSourceReason: audioSourceReason.trim(),
    );
  }

  static List<String> evidenceSliceIds(
    Map<dynamic, dynamic> map, {
    Iterable<String> fallback = const [],
  }) {
    final raw = map['evidenceSliceIds'] ?? map['evidence_slice_ids'];
    final ids = <String>[
      if (raw is List)
        for (final v in raw)
          if ('$v'.trim().isNotEmpty) '$v'.trim(),
    ];
    if (ids.isNotEmpty) {
      return [...{...ids}];
    }
    return [...{for (final id in fallback) if (id.trim().isNotEmpty) id.trim()}];
  }
}
