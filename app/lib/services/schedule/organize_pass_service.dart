/// 中轮 / 长轮的保守实现：只吃上一轮已经整理好的段落，再合并成更少的阶段。
///
/// 不把两小时原始逐句塞进提示词，也不替换短轮的滚动清洗算法。
/// 模型没返回可解析结果时保持上一轮原文，不编造段落。
library;

import 'dart:convert';
import 'dart:math' as math;

import '../analysis/chat_completion.dart';
import '../recordings/cleaned_dialogue.dart';
import '../segment/audio_source_classifier.dart';
import '../segment/fast_topic_segment_agent.dart';
import '../segment/section_copy.dart';

class OrganizedParagraph {
  const OrganizedParagraph({
    required this.speaker,
    required this.text,
    required this.startAtMs,
    required this.endAtMs,
    this.srcUtteranceIds = const [],
  });

  final String speaker;
  final String text;
  final int startAtMs;
  final int endAtMs;
  final List<String> srcUtteranceIds;

  Map<String, dynamic> toJson() => {
    'speaker': speaker,
    'text': text,
    'startAtMs': startAtMs,
    'endAtMs': endAtMs,
    if (srcUtteranceIds.isNotEmpty) 'srcUtteranceIds': srcUtteranceIds,
  };

  factory OrganizedParagraph.fromJson(Map<String, dynamic> json) =>
      OrganizedParagraph(
        speaker: '${json['speaker'] ?? ''}',
        text: '${json['text'] ?? ''}',
        startAtMs: (json['startAtMs'] as num?)?.toInt() ?? 0,
        endAtMs: (json['endAtMs'] as num?)?.toInt() ?? 0,
        srcUtteranceIds: [
          for (final id in (json['srcUtteranceIds'] as List? ?? const []))
            '$id',
        ],
      );

  TopicParagraph toTopicParagraph() => TopicParagraph(
    speaker: speaker,
    text: text,
    startAtMs: startAtMs,
    endAtMs: endAtMs,
    srcUtteranceIds: srcUtteranceIds,
  );
}

class OrganizedSection {
  const OrganizedSection({
    required this.anchorId,
    required this.title,
    required this.brief,
    required this.overview,
    required this.startAtMs,
    required this.endAtMs,
    this.tags = const [],
    this.paragraphs = const [],
    this.summary = '',
    this.evidenceSliceIds = const [],
    this.lowValue = false,
    this.conclusions = const [],
    this.audioSource = '',
    this.audioSourceReason = '',
  });

  final String anchorId;
  final String title;
  final String brief;
  final String overview;
  final int startAtMs;
  final int endAtMs;
  final List<String> tags;
  final List<OrganizedParagraph> paragraphs;
  final String summary;
  final List<String> evidenceSliceIds;
  final bool lowValue;
  final List<String> conclusions;
  final String audioSource;
  final String audioSourceReason;

  Map<String, dynamic> toJson() => {
    'anchorId': anchorId,
    'title': title,
    'brief': brief,
    'overview': overview,
    'startAtMs': startAtMs,
    'endAtMs': endAtMs,
    if (tags.isNotEmpty) 'tags': tags,
    'paragraphs': [for (final p in paragraphs) p.toJson()],
    if (summary.isNotEmpty) 'summary': summary,
    if (evidenceSliceIds.isNotEmpty) 'evidenceSliceIds': evidenceSliceIds,
    if (lowValue) 'lv': true,
    if (conclusions.isNotEmpty) 'conclusions': conclusions,
    if (audioSource.trim().isNotEmpty &&
        AudioSourceKind.normalize(audioSource) != AudioSourceKind.conversation)
      'as': AudioSourceKind.normalize(audioSource),
    if (audioSourceReason.trim().isNotEmpty) 'asr': audioSourceReason.trim(),
  };

  factory OrganizedSection.fromJson(Map<String, dynamic> json) {
    final copy = SectionCopy.fromModel(json);
    final rawAs = '${json['as'] ?? json['audioSource'] ?? ''}'.trim();
    return OrganizedSection(
      anchorId: '${json['anchorId'] ?? ''}',
      title: copy.title.isNotEmpty ? copy.title : '${json['title'] ?? ''}',
      brief: copy.brief,
      overview: copy.overview,
      startAtMs: (json['startAtMs'] as num?)?.toInt() ?? 0,
      endAtMs: (json['endAtMs'] as num?)?.toInt() ?? 0,
      tags: [for (final tag in (json['tags'] as List? ?? const [])) '$tag'],
      paragraphs: [
        for (final item in (json['paragraphs'] as List? ?? const []))
          if (item is Map<String, dynamic>)
            OrganizedParagraph.fromJson(item)
          else if (item is Map)
            OrganizedParagraph.fromJson(Map<String, dynamic>.from(item)),
      ],
      summary: copy.summary,
      evidenceSliceIds: SectionCopy.evidenceSliceIds(json),
      lowValue: json['lv'] == true || json['lowValue'] == true,
      conclusions: copy.conclusions,
      audioSource: rawAs.isEmpty ? '' : AudioSourceKind.normalize(rawAs),
      audioSourceReason:
          '${json['asr'] ?? json['audioSourceReason'] ?? ''}'.trim(),
    );
  }

  TopicSectionOverride toTopicSection() => TopicSectionOverride(
    title: title,
    brief: brief,
    overview: overview,
    summary: summary.isNotEmpty ? summary : brief,
    tags: tags,
    startTurnIndex: 0,
    endTurnIndex: paragraphs.isEmpty ? 0 : paragraphs.length - 1,
    paragraphs: [for (final p in paragraphs) p.toTopicParagraph()],
    cleanedByCloud: true,
    startAtMs: startAtMs,
    endAtMs: endAtMs,
    evidenceSliceIds: evidenceSliceIds,
    lowValue: lowValue,
    conclusions: conclusions,
    audioSource: audioSource,
    audioSourceReason: audioSourceReason,
  );
}

class OrganizedPayload {
  const OrganizedPayload({required this.stage, required this.sections});

  final String stage;
  final List<OrganizedSection> sections;

  bool get isEmpty => sections.isEmpty;

  Map<String, dynamic> toJson() => {
    'stage': stage,
    'sections': [for (final section in sections) section.toJson()],
  };

  static OrganizedPayload parse(
    Map<String, dynamic>? payload, {
    String fallbackStage = '',
  }) {
    if (payload == null) {
      return OrganizedPayload(stage: fallbackStage, sections: const []);
    }
    final raw = payload['sections'];
    return OrganizedPayload(
      stage: '${payload['stage'] ?? fallbackStage}',
      sections: [
        for (final item in (raw is List ? raw : const []))
          if (item is Map<String, dynamic>)
            OrganizedSection.fromJson(item)
          else if (item is Map)
            OrganizedSection.fromJson(Map<String, dynamic>.from(item)),
      ],
    );
  }

  static OrganizedPayload fromTopicState(
    TopicSegmentationState state, {
    required String stage,
    String? stageTaskId,
  }) {
    final staged = stageTaskId == null ? null : state.stageByTask[stageTaskId];
    final runs = (staged != null && staged.isNotEmpty)
        ? staged.values
        : state.rollingByAnchor.values;
    return OrganizedPayload(
      stage: stage,
      sections: [for (final run in runs) ..._sectionsOfRun(run)],
    );
  }

  static List<OrganizedSection> _sectionsOfRun(TopicRunSegmentation run) {
    return [
      for (final section in run.sections)
        OrganizedSection(
          anchorId: run.runKey,
          title: section.title,
          brief: section.brief.isNotEmpty ? section.brief : section.summary,
          overview: section.overview.isNotEmpty
              ? section.overview
              : (section.summary.isNotEmpty ? section.summary : section.brief),
          tags: section.tags,
          startAtMs: section.startAtMs > 0 ? section.startAtMs : run.startAtMs,
          endAtMs: section.endAtMs > 0 ? section.endAtMs : run.endAtMs,
          paragraphs: [
            for (final paragraph in section.paragraphs)
              OrganizedParagraph(
                speaker: paragraph.speaker,
                text: paragraph.text,
                startAtMs: paragraph.startAtMs,
                endAtMs: paragraph.endAtMs,
                srcUtteranceIds: paragraph.srcUtteranceIds,
              ),
          ],
          summary: section.summary.isNotEmpty ? section.summary : section.brief,
          evidenceSliceIds: section.evidenceSliceIds,
          lowValue: section.lowValue,
          conclusions: section.conclusions,
          audioSource: section.audioSource,
          audioSourceReason: section.audioSourceReason,
        ),
    ];
  }
}

class OrganizePassResult {
  const OrganizePassResult({
    required this.sections,
    this.modelCalls = 0,
    this.inputChars = 0,
    this.outputChars = 0,
    this.error,
  });

  final List<OrganizedSection> sections;
  final int modelCalls;
  final int inputChars;
  final int outputChars;
  final String? error;

  bool get ok => error == null;
}

class OrganizePassService {
  OrganizePassService({
    required ChatCompletion chat,
    required String Function() modelResolver,
    bool Function()? ready,
  }) : _chat = chat,
       _modelResolver = modelResolver,
       _ready = ready;

  final ChatCompletion _chat;
  final String Function() _modelResolver;
  final bool Function()? _ready;

  static const int _chunkSize = 8;

  Future<OrganizePassResult> merge({
    required List<OrganizedSection> sections,
    required String prompt,
    int overlapSections = 3,
    int overlapMinutes = 0,
    bool overlapByMinutes = false,
  }) async {
    if (sections.isEmpty) {
      return const OrganizePassResult(sections: []);
    }
    final model = _modelResolver().trim();
    if (model.isEmpty || _ready?.call() == false) {
      return const OrganizePassResult(
        sections: [],
        error: '云端模型未就绪，未改写上一轮整理结果',
      );
    }
    final grouped = <String, List<OrganizedSection>>{};
    for (final section in sections) {
      grouped.putIfAbsent(_dayKey(section.startAtMs), () => []).add(section);
    }
    final merged = <OrganizedSection>[];
    var calls = 0;
    var inputChars = 0;
    var outputChars = 0;
    for (final entry in grouped.entries) {
      final daySections = [...entry.value]
        ..sort((a, b) => a.startAtMs.compareTo(b.startAtMs));
      if (daySections.length < 2) {
        merged.addAll(daySections);
        continue;
      }
      final chunks = _chunks(
        daySections,
        overlapSections: overlapSections,
        overlapMinutes: overlapMinutes,
        overlapByMinutes: overlapByMinutes,
      );
      for (final chunk in chunks) {
        final fresh = chunk.fresh;
        if (fresh.length < 2 && chunk.context.isEmpty) {
          merged.addAll(fresh);
          continue;
        }
        final payload = <String, dynamic>{
          if (chunk.context.isNotEmpty)
            'overlapContext': [
              for (var i = 0; i < chunk.context.length; i++)
                _publicSection(i, chunk.context[i]),
            ],
          'sections': [
            for (var i = 0; i < fresh.length; i++) _publicSection(i, fresh[i]),
          ],
        };
        final user = jsonEncode(payload);
        final system = _systemPrompt(prompt);
        calls += 1;
        inputChars += system.length + user.length;
        final String raw;
        try {
          raw = await _chat.complete(
            [ChatMessage.system(system), ChatMessage.user(user)],
            model: model,
            temperature: 0.2,
            maxTokens: 3200,
          );
        } catch (e) {
          return OrganizePassResult(
            sections: const [],
            modelCalls: calls,
            inputChars: inputChars,
            outputChars: outputChars,
            error: '$e',
          );
        }
        outputChars += raw.length;
        final parsed = _parse(raw, fresh, fresh.first.anchorId);
        if (parsed == null) {
          return OrganizePassResult(
            sections: const [],
            modelCalls: calls,
            inputChars: inputChars,
            outputChars: outputChars,
            error: '模型没有返回可解析的整理结果，已保留上一轮',
          );
        }
        merged.addAll(parsed);
      }
    }
    return OrganizePassResult(
      sections: merged,
      modelCalls: calls,
      inputChars: inputChars,
      outputChars: outputChars,
    );
  }

  static String _dayKey(int epochMs) {
    final dt = DateTime.fromMillisecondsSinceEpoch(epochMs).toLocal();
    return '${dt.year}-${dt.month}-${dt.day}';
  }

  String _systemPrompt(String prompt) {
    final style = prompt.trim().isEmpty
        ? '把同一议题或连续沟通状态的相邻阶段归拢成连贯记录，同时保持不同独立话题与媒体外放隔离。'
        : prompt.trim();
    return '''
$style

你收到的是上一轮已经整理好的阶段，不是原始逐句转写。只依据这些阶段里的事实，不要编造新的事件、人名或结论。
overlapContext 只用来衔接，不要原样重复输出。
核心规则：
1. 严禁合并不同音频来源：`audioSource` 为 `"media"`（疑似短视频/抖音/视频号/播客外放）的阶段只能同类归拢，绝不能与 `"conversation"`（真实对话/口述）合并进同一张卡片。
2. 独立话题不强合：同一工作状态下的相邻片段若探讨同一项目/议题可归拢；一旦明显切换为另一个独立项目、另一通电话或另一件事，应保持拆开，不强行拼成一张大卡。
3. 标题与描述强一致：每次合并多个 `sourceIndexes` 时，必须基于全部被合并阶段的内容重新撰写概括全局的 `title`、`brief`、`summary`、`overview`，绝不能只拿第一段的标题或只描述某一半；`brief` 优先采用「核心主题 + 明确结论/决定/下一步」结构，让用户在首屏不用手动总结就能看懂结果；严禁生成单字标题或「嗯，好的」「好的」「可以」「行」「Yeah」「Okay」等纯口水应答标题。
4. 可选 `conclusions`：若被合并阶段中存在有原文依据的明确结论、决定或待办，可提取 1~3 条单句写入 `conclusions`；闲聊或无明确结论时返回 `[]`，严禁凑数或编造。脱离主活动且无实质价值的 1~2 句碎语标为 `"lowValue": true`。
只输出一个 JSON 对象，不要 Markdown：
{"sections":[{"title":"","brief":"","summary":"","overview":"","conclusions":[],"audioSource":"conversation","audioSourceReason":"","lowValue":false,"sourceIndexes":[0],"paragraphs":[{"speaker":"","text":""}]}]}
sourceIndexes 指向本次 sections 数组的下标。能合并的阶段放进同一个 sourceIndexes。
若只返回 summary，将同时用作 brief 与 overview。不要把情绪或其他工程标记写进标题、摘要或段落。
'''
        .trim();
  }

  Map<String, dynamic> _publicSection(int index, OrganizedSection section) => {
    'i': index,
    'title': section.title,
    'brief': section.brief,
    'overview': section.overview,
    if (section.summary.isNotEmpty) 'summary': section.summary,
    if (section.conclusions.isNotEmpty) 'conclusions': section.conclusions,
    if (section.audioSource.trim().isNotEmpty)
      'audioSource': AudioSourceKind.normalize(section.audioSource),
    if (section.audioSourceReason.trim().isNotEmpty)
      'audioSourceReason': section.audioSourceReason.trim(),
    'paragraphs': [
      for (final paragraph in section.paragraphs)
        {'speaker': paragraph.speaker, 'text': paragraph.text},
    ],
  };

  List<_Chunk> _chunks(
    List<OrganizedSection> sections, {
    required int overlapSections,
    required int overlapMinutes,
    required bool overlapByMinutes,
  }) {
    if (sections.length <= _chunkSize) {
      return [_Chunk(context: const [], fresh: sections)];
    }
    final chunks = <_Chunk>[];
    var start = 0;
    while (start < sections.length) {
      final end = (start + _chunkSize).clamp(0, sections.length);
      final fresh = sections.sublist(start, end);
      final context = <OrganizedSection>[];
      if (start > 0) {
        if (overlapByMinutes && overlapMinutes > 0) {
          final cutoff = fresh.first.startAtMs - overlapMinutes * 60 * 1000;
          for (var i = start - 1; i >= 0; i--) {
            if (sections[i].endAtMs < cutoff && context.isNotEmpty) break;
            context.insert(0, sections[i]);
            if (context.length >= 4) break;
          }
        } else if (overlapSections > 0) {
          final from = (start - overlapSections).clamp(0, start);
          context.addAll(sections.sublist(from, start));
        }
      }
      chunks.add(_Chunk(context: context, fresh: fresh));
      if (end >= sections.length) break;
      start = end;
    }
    return chunks;
  }

  List<OrganizedSection>? _parse(
    String raw,
    List<OrganizedSection> fresh,
    String anchorId,
  ) {
    final jsonText = _extractJsonObject(raw);
    if (jsonText == null) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } catch (_) {
      return null;
    }
    if (decoded is! Map) return null;
    final rawSections = decoded['sections'];
    if (rawSections is! List || rawSections.isEmpty) return null;
    final parsed = <OrganizedSection>[];
    for (final item in rawSections) {
      if (item is! Map) continue;
      final map = item is Map<String, dynamic>
          ? item
          : Map<String, dynamic>.from(item);
      final indexes = <int>[
        for (final n in (map['sourceIndexes'] as List? ?? const []))
          if (n is num) n.toInt(),
      ].where((i) => i >= 0 && i < fresh.length).toList();
      final rawSources = indexes.isEmpty
          ? fresh
          : [for (final i in indexes) fresh[i]];

      // 防跨音源污染：若模型误把 media 与 conversation 源段合并进同一个 section，拆回同音源组独立保留
      final hasMixedMedia =
          rawSources.any((s) => AudioSourceKind.isMedia(s.audioSource)) &&
          rawSources.any((s) => !AudioSourceKind.isMedia(s.audioSource));
      final sourceGroups = hasMixedMedia
          ? [for (final s in rawSources) [s]]
          : [rawSources];

      for (final sources in sourceGroups) {
        final splitMode = sourceGroups.length > 1;
        final startAt = sources
            .map((s) => s.startAtMs)
            .reduce((a, b) => a < b ? a : b);
        final endAt = sources
            .map((s) => s.endAtMs)
            .reduce((a, b) => a > b ? a : b);
        final sourceParagraphs = <OrganizedParagraph>[
          for (final source in sources)
            for (final paragraph in source.paragraphs)
              if (paragraph.text.trim().isNotEmpty) paragraph,
        ];
        final rawParagraphs = map['paragraphs'];
        final paragraphs = (!splitMode && rawParagraphs is List)
            ? _alignOutputParagraphs(
                rawParagraphs: rawParagraphs,
                sourceParagraphs: sourceParagraphs,
                fallbackStartAtMs: startAt,
                fallbackEndAtMs: endAt,
              )
            : const <OrganizedParagraph>[];
        final fallbackParagraphs = paragraphs.isEmpty
            ? sourceParagraphs
            : paragraphs;
        final copy = SectionCopy.fromModel(map);
        if (copy.title.isEmpty && fallbackParagraphs.isEmpty && sources.isEmpty) {
          continue;
        }
        final inheritedEvidence = <String>[
          for (final source in sources) ...source.evidenceSliceIds,
        ];
        final resolvedAnchor = sources.first.anchorId.trim().isNotEmpty
            ? sources.first.anchorId.trim()
            : anchorId;
        final isLowValue =
            (!splitMode && map['lowValue'] == true) ||
            (sources.every((s) => s.lowValue) &&
                (splitMode || map['lowValue'] == null));

        final sourceHasMedia = sources.any(
          (s) => AudioSourceKind.isMedia(s.audioSource),
        );
        final resolvedSourceKind = splitMode
            ? (sources.first.audioSource.isNotEmpty
                  ? sources.first.audioSource
                  : AudioSourceKind.conversation)
            : (copy.audioSource.isNotEmpty
                  ? copy.audioSource
                  : (sourceHasMedia
                        ? AudioSourceKind.media
                        : sources.first.audioSource));
        final resolvedSourceReason = splitMode
            ? sources.first.audioSourceReason
            : (copy.audioSourceReason.isNotEmpty
                  ? copy.audioSourceReason
                  : sources
                        .map((s) => s.audioSourceReason.trim())
                        .firstWhere((r) => r.isNotEmpty, orElse: () => ''));

        final mergedBodySeed = fallbackParagraphs
            .map((p) => p.text.trim())
            .where((t) => t.isNotEmpty)
            .join(' ');
        final mergedBriefSeed = {
          for (final s in sources)
            if (s.brief.trim().isNotEmpty) s.brief.trim(),
        }.join('；');
        final mergedOverviewSeed = {
          for (final s in sources)
            if (s.overview.trim().isNotEmpty) s.overview.trim(),
        }.join('；');

        final rawTitleInput = splitMode
            ? sources.first.title
            : (sources.length > 1 &&
                      copy.title.isEmpty &&
                      copy.brief.isNotEmpty
                  ? ''
                  : (copy.title.isNotEmpty
                        ? copy.title
                        : (sources.length == 1 ? sources.first.title : '')));
        final mergedConclusions = splitMode
            ? sources.first.conclusions
            : (copy.conclusions.isNotEmpty
                  ? copy.conclusions
                  : SectionCopy.sanitizeConclusions([
                      for (final s in sources) ...s.conclusions,
                    ]));
        final consistent = SectionCopy.resolveConsistent(
          title: rawTitleInput,
          brief: splitMode
              ? sources.first.brief
              : (copy.brief.isNotEmpty ? copy.brief : mergedBriefSeed),
          overview: splitMode
              ? sources.first.overview
              : (copy.overview.isNotEmpty
                    ? copy.overview
                    : mergedOverviewSeed),
          summary: splitMode
              ? sources.first.summary
              : (copy.summary.isNotEmpty ? copy.summary : mergedBriefSeed),
          bodySeedText: mergedBodySeed,
          fallbackTitle: '阶段整理',
          conclusions: mergedConclusions,
          audioSource: resolvedSourceKind,
          audioSourceReason: resolvedSourceReason,
        );

        parsed.add(
          OrganizedSection(
            anchorId: resolvedAnchor,
            title: consistent.title,
            brief: consistent.brief,
            overview: consistent.overview,
            tags: {for (final source in sources) ...source.tags}.toList(),
            startAtMs: startAt,
            endAtMs: endAt,
            paragraphs: fallbackParagraphs,
            summary: consistent.summary,
            evidenceSliceIds: splitMode
                ? inheritedEvidence
                : SectionCopy.evidenceSliceIds(
                    map,
                    fallback: inheritedEvidence,
                  ),
            lowValue: isLowValue,
            conclusions: consistent.conclusions,
            audioSource: consistent.audioSource,
            audioSourceReason: consistent.audioSourceReason,
          ),
        );
      }
    }
    return parsed.isEmpty ? null : parsed;
  }

  String? _extractJsonObject(String raw) {
    final trimmed = raw.trim();
    final fence = RegExp(r'```(?:json)?\s*([\s\S]*?)```').firstMatch(trimmed);
    final body = fence != null ? fence.group(1)!.trim() : trimmed;
    final start = body.indexOf('{');
    final end = body.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    return body.substring(start, end + 1);
  }

  /// 将模型合并后的输出段落单调对齐回 `sourceParagraphs`，精确保留每段的起止时间戳与 `srcUtteranceIds`。
  static List<OrganizedParagraph> _alignOutputParagraphs({
    required List<dynamic> rawParagraphs,
    required List<OrganizedParagraph> sourceParagraphs,
    required int fallbackStartAtMs,
    required int fallbackEndAtMs,
  }) {
    final drafts = <({String speaker, String text, List<int> explicitIdx})>[];
    for (final item in rawParagraphs) {
      if (item is! Map) continue;
      final text = '${item['text'] ?? ''}'.trim();
      if (text.isEmpty) continue;
      final spkRaw = '${item['speaker'] ?? ''}'.trim();
      final speaker = spkRaw.isEmpty ? '未区分' : spkRaw;
      final explicit = <int>[
        for (final n in (item['sourceParagraphIndexes'] as List? ?? const []))
          if (n is num) n.toInt(),
      ].where((i) => i >= 0 && i < sourceParagraphs.length).toList();
      drafts.add((speaker: speaker, text: text, explicitIdx: explicit));
    }
    if (drafts.isEmpty) return const [];

    final m = drafts.length;
    final k = sourceParagraphs.length;
    if (k == 0) {
      return _proportionalFallbackParagraphs(
        drafts,
        fallbackStartAtMs,
        fallbackEndAtMs,
      );
    }

    if (m == 1) {
      final d = drafts.single;
      final matched = d.explicitIdx.isNotEmpty
          ? [for (final i in d.explicitIdx) sourceParagraphs[i]]
          : sourceParagraphs;
      return [
        _buildAlignedParagraph(
          speaker: d.speaker,
          text: d.text,
          matchedSources: matched,
        ),
      ];
    }

    // 正常合并场景（k >= m）：用单调连续划分 DP 将 [0..k-1] 划分为 m 段，最大化文本与说话人相似度
    if (k >= m) {
      final outGrams = [for (final d in drafts) _charFeatures(d.text)];
      final srcGrams = [for (final s in sourceParagraphs) _charFeatures(s.text)];
      final outSpk = [for (final d in drafts) lifeSpeakerLabel(d.speaker)];
      final srcSpk = [
        for (final s in sourceParagraphs) lifeSpeakerLabel(s.speaker),
      ];

      double spanScore(int outIdx, int sStart, int sEnd) {
        if (drafts[outIdx].explicitIdx.isNotEmpty) {
          final expFirst = drafts[outIdx].explicitIdx.first;
          final expLast = drafts[outIdx].explicitIdx.last;
          if (sStart == expFirst && sEnd == expLast) return 100.0;
        }
        final unionSrc = <String>{};
        var spkMatches = 0;
        for (var r = sStart; r <= sEnd; r++) {
          unionSrc.addAll(srcGrams[r]);
          if (outSpk[outIdx].isNotEmpty && outSpk[outIdx] == srcSpk[r]) {
            spkMatches++;
          }
        }
        final og = outGrams[outIdx];
        var overlap = 0;
        for (final g in og) {
          if (unionSrc.contains(g)) overlap++;
        }
        final denom = og.length + unionSrc.length;
        final dice = denom == 0 ? 0.0 : (2.0 * overlap) / denom;
        final spkRatio = spkMatches / (sEnd - sStart + 1);
        return dice * 2.0 + spkRatio * 0.45;
      }

      // dp[i][j] = 前 i 个输出段覆盖前 j 个源段的最大得分（i in 1..m, j in i..k）
      const negInf = -1e12;
      final dp = List.generate(m + 1, (_) => List<double>.filled(k + 1, negInf));
      final split = List.generate(m + 1, (_) => List<int>.filled(k + 1, 0));
      dp[0][0] = 0.0;
      for (var i = 1; i <= m; i++) {
        final maxJ = k - (m - i);
        for (var j = i; j <= maxJ; j++) {
          var bestPrev = i - 1;
          var bestVal = negInf;
          for (var p = i - 1; p < j; p++) {
            final cand = dp[i - 1][p] + spanScore(i - 1, p, j - 1);
            if (cand > bestVal) {
              bestVal = cand;
              bestPrev = p;
            }
          }
          dp[i][j] = bestVal;
          split[i][j] = bestPrev;
        }
      }

      final ranges = List<(int, int)>.filled(m, (0, 0));
      var curEnd = k;
      for (var i = m; i >= 1; i--) {
        final prev = split[i][curEnd];
        ranges[i - 1] = (prev, curEnd - 1);
        curEnd = prev;
      }

      return [
        for (var i = 0; i < m; i++)
          _buildAlignedParagraph(
            speaker: drafts[i].speaker,
            text: drafts[i].text,
            matchedSources: sourceParagraphs.sublist(
              ranges[i].$1,
              ranges[i].$2 + 1,
            ),
          ),
      ];
    }

    // 罕见扩拆场景（m > k）：按顺序映射并在共享同一源段的多个输出段内部按字数比例切分时间
    final assignedSrc = List<int>.generate(
      m,
      (i) => ((i * k) ~/ m).clamp(0, k - 1),
    );
    final result = <OrganizedParagraph>[];
    var i = 0;
    while (i < m) {
      final srcIdx = assignedSrc[i];
      var j = i;
      while (j + 1 < m && assignedSrc[j + 1] == srcIdx) {
        j++;
      }
      final src = sourceParagraphs[srcIdx];
      if (i == j) {
        result.add(
          _buildAlignedParagraph(
            speaker: drafts[i].speaker,
            text: drafts[i].text,
            matchedSources: [src],
          ),
        );
      } else {
        final subDrafts = drafts.sublist(i, j + 1);
        final subParas = _proportionalFallbackParagraphs(
          subDrafts,
          src.startAtMs,
          src.endAtMs > src.startAtMs ? src.endAtMs : src.startAtMs + 1000,
          sharedUtteranceIds: src.srcUtteranceIds,
        );
        result.addAll(subParas);
      }
      i = j + 1;
    }
    return result;
  }

  static OrganizedParagraph _buildAlignedParagraph({
    required String speaker,
    required String text,
    required List<OrganizedParagraph> matchedSources,
  }) {
    final startMs = matchedSources
        .map((s) => s.startAtMs)
        .reduce((a, b) => a < b ? a : b);
    final rawEndMs = matchedSources
        .map((s) => s.endAtMs)
        .reduce((a, b) => a > b ? a : b);
    final endMs = rawEndMs > startMs ? rawEndMs : startMs + 200;
    final ids = <String>{
      for (final s in matchedSources) ...s.srcUtteranceIds,
    }.toList();
    return OrganizedParagraph(
      speaker: speaker,
      text: text,
      startAtMs: startMs,
      endAtMs: endMs,
      srcUtteranceIds: ids,
    );
  }

  static List<OrganizedParagraph> _proportionalFallbackParagraphs(
    List<({String speaker, String text, List<int> explicitIdx})> drafts,
    int startAtMs,
    int endAtMs, {
    List<String> sharedUtteranceIds = const [],
  }) {
    final weights = [
      for (final d in drafts) math.max(1, d.text.runes.length),
    ];
    final totalW = weights.fold<int>(0, (a, b) => a + b);
    final span = math.max(drafts.length * 200, endAtMs - startAtMs);
    var cursor = startAtMs;
    final out = <OrganizedParagraph>[];
    for (var i = 0; i < drafts.length; i++) {
      final isLast = i == drafts.length - 1;
      final dur = math.max(200, (span * weights[i] / totalW).round());
      final segEnd = isLast
          ? math.max(cursor + 1, startAtMs + span)
          : cursor + dur;
      out.add(
        OrganizedParagraph(
          speaker: drafts[i].speaker,
          text: drafts[i].text,
          startAtMs: cursor,
          endAtMs: segEnd,
          srcUtteranceIds: sharedUtteranceIds,
        ),
      );
      cursor = segEnd;
    }
    return out;
  }

  static Set<String> _charFeatures(String text) {
    final clean = text
        .replaceAll(RegExp(r'[^\p{L}\p{N}]', unicode: true), '')
        .toLowerCase();
    if (clean.isEmpty) return const {};
    final runes = clean.runes.toList();
    final set = <String>{};
    for (var i = 0; i < runes.length; i++) {
      set.add(String.fromCharCode(runes[i]));
      if (i + 1 < runes.length) {
        set.add(String.fromCharCodes([runes[i], runes[i + 1]]));
      }
    }
    return set;
  }
}

class _Chunk {
  const _Chunk({required this.context, required this.fresh});

  final List<OrganizedSection> context;
  final List<OrganizedSection> fresh;
}

Future<void> writeStageOverlay({
  required TopicSegmentationStore store,
  required String taskId,
  required List<OrganizedSection> sections,
  required int evaluatedAtMs,
}) async {
  final byAnchor = <String, List<OrganizedSection>>{};
  for (final section in sections) {
    byAnchor.putIfAbsent(section.anchorId, () => []).add(section);
  }
  await store.readModifyWrite((current) {
    var state = current;
    for (final entry in byAnchor.entries) {
      final startAt = entry.value
          .map((s) => s.startAtMs)
          .reduce((a, b) => a < b ? a : b);
      final endAt = entry.value
          .map((s) => s.endAtMs)
          .reduce((a, b) => a > b ? a : b);
      final covered = <String>{
        for (final section in entry.value)
          for (final paragraph in section.paragraphs)
            ...paragraph.srcUtteranceIds,
      };
      state = state.withStageRun(
        taskId,
        TopicRunSegmentation(
          runKey: entry.key,
          startAtMs: startAt,
          endAtMs: endAt,
          sections: [
            for (final section in entry.value) section.toTopicSection(),
          ],
          evaluatedAtMs: evaluatedAtMs,
          coveredUtteranceEndMs: endAt,
          coveredUtteranceIds: covered,
        ),
      );
    }
    return state;
  });
}
