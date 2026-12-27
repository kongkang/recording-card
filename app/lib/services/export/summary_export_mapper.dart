/// 把业务模型 [SummaryCard] 与关联 [RecordEvent] 映射成完整两部分导出用的 [ExportDocument]：
/// - 第一部分：图文纪要（概览与关键现场图 / 逻辑结构 / 信息点与配图 / 行动项 / 来源记录）
/// - 第二部分：文字记录（默认 AI 智能优化版，可选原文；联动确认后的说话人标记）
library;

import '../../core/models/record.dart';
import '../../core/models/summary.dart';
import 'export_document.dart';

ExportDocument exportDocumentFromSummary(
  SummaryCard card, {
  List<RecordEvent> sourceEvents = const [],
  TranscriptExportMode transcriptMode = TranscriptExportMode.aiOptimized,
  List<ExportImageItem> Function(RecordEvent event)? photosResolver,
  String Function(RecordEvent event, String rawSpeaker)? speakerResolver,
  String Function(RecordEvent event, int turnIndex, String rawSpeaker)?
  turnSpeakerResolver,
  bool preferResolvedTurns = false,
  String Function(String text, List<RecordEvent> events)? aliasTextTransformer,
}) {
  final orderedEvents = sortEventsChronological(sourceEvents);
  final eventsById = {for (final e in orderedEvents) e.id: e};

  String transformText(String raw) =>
      aliasTextTransformer?.call(raw, orderedEvents) ?? raw;

  String resolveSpk(RecordEvent event, String rawSpk, [int? turnIndex]) =>
      (turnIndex != null
          ? turnSpeakerResolver?.call(event, turnIndex, rawSpk)
          : null) ??
      speakerResolver?.call(event, rawSpk) ??
      (rawSpk.trim().startsWith('说话人') || rawSpk.trim() == '未区分'
          ? rawSpk.trim()
          : '说话人 ${rawSpk.trim()}（推测）');

  List<ExportImageItem> photosForEvent(RecordEvent event) {
    if (card.day != null) return const [];
    if (photosResolver != null) return photosResolver(event);
    return [
      for (final p in event.photos)
        if (!p.excluded)
          ExportImageItem(
            path: p.path,
            caption: '${event.title} · 现场照片（${p.time}）',
          ),
    ];
  }

  final allScenePhotos = <ExportImageItem>[
    for (final e in orderedEvents) ...photosForEvent(e),
  ];

  final sections = <ExportSection>[
    ExportSection(
      heading: card.day == null ? '第一部分：图文纪要' : '第一部分：全天整理',
      isPartHeader: true,
    ),
  ];

  final overviewText = transformText((card.overview ?? '').trim());
  if (overviewText.isNotEmpty || allScenePhotos.isNotEmpty) {
    sections.add(
      ExportSection(
        heading: '概览',
        body: overviewText.isEmpty ? null : overviewText,
        images: allScenePhotos.take(4).toList(growable: false),
      ),
    );
  }

  if (card.structure.isNotEmpty) {
    sections.add(
      ExportSection(
        heading: card.day == null ? '逻辑结构' : '按话题整理',
        bullets: [
          for (final branch in card.structure)
            transformText(
              branch.leaves.isEmpty
                  ? branch.name
                  : '${branch.name}：${branch.leaves.join('、')}',
            ),
        ],
      ),
    );
  }

  if (card.points.isNotEmpty) {
    final pointImages = <ExportImageItem>[];
    final seenImgKeys = <String>{};
    for (final p in card.points) {
      for (final s in p.sources) {
        final ev = eventsById[s.eventId];
        if (ev == null) continue;
        for (final img in photosForEvent(ev)) {
          final k = '${img.path}|${img.caption}';
          if (seenImgKeys.add(k)) pointImages.add(img);
        }
      }
    }
    sections.add(
      ExportSection(
        heading: '信息点',
        bullets: [
          for (final p in card.points)
            if (p.sources.isNotEmpty)
              '来源：${p.sources.map((s) => '${s.label} · ${s.range}').join('、')}',
        ],
        body: card.points
            .map((p) => transformText('${p.title}\n${p.detail}'))
            .join('\n\n'),
        images: pointImages,
      ),
    );
  }

  if (card.todos.isNotEmpty) {
    sections.add(
      ExportSection(
        heading: '行动项',
        bullets: [
          for (final (i, t) in card.todos.indexed)
            if (card.day != null && card.checkedTodos.contains(i))
              '已完成 · ${transformText(t)}'
            else
              transformText(t),
        ],
        ordered: true,
      ),
    );
  }

  if (card.day case final day? when day.waiting.isNotEmpty) {
    sections.add(
      ExportSection(
        heading: '等待中',
        bullets: [for (final item in day.waiting) item.text],
      ),
    );
  }

  final srcDesc = card.srcDesc;
  if (srcDesc != null && srcDesc.trim().isNotEmpty) {
    sections.add(
      ExportSection(
        heading: '来源记录',
        bullets: srcDesc.split('；').where((s) => s.trim().isNotEmpty).toList(),
      ),
    );
  }

  sections.add(
    ExportSection(
      heading: card.day == null
          ? '第二部分：文字记录（${transcriptMode.label}）'
          : '第二部分：本次转写',
      isPartHeader: true,
    ),
  );

  if (card.day case final day?) {
    // 只导出经确认的逐句来源。不能从更新后的事件拼入未选中的转写、跨日内容或图片。
    final lines = <String, List<String>>{};
    for (final line in day.evidence) {
      final text = line.resolve(eventsById[line.eventId]);
      (lines[line.eventId] ??= []).add(
        '${line.time} · ${text ?? '来源已变化，无法定位原话'}',
      );
    }
    for (final id in card.srcIds) {
      sections.add(
        ExportSection(
          heading: eventsById[id]?.title ?? '来源不可用',
          body: lines[id]?.join('\n'),
        ),
      );
    }
  } else if (transcriptMode == TranscriptExportMode.aiOptimized) {
    var addedAnyEventTranscript = false;
    for (final e in orderedEvents) {
      final eventImages = photosForEvent(e);
      if (isSilentPlaceholderEvent(e) && eventImages.isEmpty) continue;
      final turns = e.dialog.isNotEmpty ? e.dialog : e.raw;
      final turnLines = <String>[
        for (var ti = 0; ti < turns.length; ti++)
          if (cleanSpokenFillers(turns[ti].text).isNotEmpty)
            '${turns[ti].src.replaceFirst('来源 ', '').trim()} · ${resolveSpk(e, turns[ti].spk, ti)}：${transformText(cleanSpokenFillers(turns[ti].text))}',
      ];
      final fallback = isSilentPlaceholderEvent(e)
          ? ''
          : transformText(
              (e.longText.trim().isNotEmpty ? e.longText : e.brief).trim(),
            );
      final bodyText = turnLines.isNotEmpty ? turnLines.join('\n') : fallback;
      if (bodyText.isEmpty && eventImages.isEmpty) continue;
      if (bodyText.isNotEmpty) addedAnyEventTranscript = true;
      sections.add(
        ExportSection(
          heading: '${e.time} · ${e.title}（${e.dur}）',
          body: bodyText.isEmpty ? null : bodyText,
          images: eventImages,
        ),
      );
    }
    // 仅当 orderedEvents 为空（或无可用事件文本）时回退输出 card.fullText，避免同一批对话重复导出两遍
    if (!addedAnyEventTranscript) {
      final resolvedFull = card.resolvedFullText(
        orderedEvents,
        speakerResolver: speakerResolver,
        turnSpeakerResolver: turnSpeakerResolver,
        preferResolvedTurns: preferResolvedTurns,
        aliasTextTransformer: aliasTextTransformer,
      );
      if (resolvedFull.isNotEmpty) {
        sections.add(
          ExportSection(heading: '全文（AI 智能优化版）', body: resolvedFull),
        );
      }
    }
  } else {
    if (orderedEvents.isEmpty && card.fullText.trim().isNotEmpty) {
      sections.add(
        ExportSection(
          heading: '原始文字记录',
          body: card.resolvedFullText(
            orderedEvents,
            speakerResolver: speakerResolver,
            turnSpeakerResolver: turnSpeakerResolver,
            preferResolvedTurns: preferResolvedTurns,
            aliasTextTransformer: aliasTextTransformer,
          ),
        ),
      );
    }
    for (final e in orderedEvents) {
      final eventImages = photosForEvent(e);
      if (isSilentPlaceholderEvent(e) && eventImages.isEmpty) continue;
      final rawTurns = e.raw;
      final lines = <String>[];
      if (rawTurns.isNotEmpty) {
        for (var ti = 0; ti < rawTurns.length; ti++) {
          final t = rawTurns[ti];
          lines.add('${t.src} · ${resolveSpk(e, t.spk, ti)}：${t.text}');
        }
      } else if (e.dialog.isNotEmpty) {
        lines.add('（该记录无独立未润色原文，以下为本地转写内容）');
        for (var ti = 0; ti < e.dialog.length; ti++) {
          final t = e.dialog[ti];
          lines.add('${t.src} · ${resolveSpk(e, t.spk, ti)}：${t.text}');
        }
      } else if (!isSilentPlaceholderEvent(e)) {
        final fallback = (e.longText.trim().isNotEmpty ? e.longText : e.brief)
            .trim();
        if (fallback.isNotEmpty) lines.add(fallback);
      }
      if (lines.isEmpty && eventImages.isEmpty) continue;
      sections.add(
        ExportSection(
          heading: '${e.time} · ${e.title}（${e.dur}）',
          body: lines.isEmpty ? null : lines.join('\n'),
          images: eventImages,
        ),
      );
    }
  }

  return ExportDocument(
    title: card.title ?? '录音总结',
    meta: card.subDesc ?? '',
    overview: overviewText,
    sections: sections,
    markdown: card.markdown ?? '',
    transcriptMode: card.day == null
        ? transcriptMode
        : TranscriptExportMode.rawOriginal,
    overviewImages: allScenePhotos.take(4).toList(growable: false),
  );
}
