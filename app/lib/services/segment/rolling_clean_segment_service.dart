/// 滚动全量语意+声纹联合清洗与话题分段引擎。
///
/// 在端侧完成 VAD + ASR + 声纹聚类后，按可配置的清洗周期（`cleanCycleMinutes`）
/// 或 `>= 1 分钟` 停顿 / 停录节点，携带上一轮尾部重叠上下文（最后 N 段或最后 M 分钟
/// 已整理结果）与脱敏声纹相似度矩阵上行云端整理，产出：
/// - 高可读性的阶段标题（禁止 `实时切片 #N`）、一句话摘要与多句「阶段概述」；
/// - 基于语义 + 声纹合并后的同说话人连贯自然段（不再按短切片时间戳碎片化展示）；
/// - 自动修正明显受短句干扰导致声纹漂移/低置信度误标的说话人。
///
/// 隐私边界：仅上行文字与说话人簇标签、置信度及簇间标量余弦相似度，绝不上传原始声纹向量。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import '../../core/models/recording.dart';
import '../../core/models/summary.dart';
import '../../core/store/agent_config_store.dart';
import '../../core/store/voiceprint_library_store.dart';
import '../analysis/chat_completion.dart';
import '../recordings/segment_projection.dart';
import '../recordings/speaker_profile_store.dart';
import '../transcribe/utterance_builder.dart';
import '../voiceprint/joint_speaker_resolver.dart';
import 'audio_source_classifier.dart';
import 'fast_topic_segment_agent.dart';
import 'section_copy.dart';

class RollingCleanResult {
  const RollingCleanResult({
    required this.state,
    this.evaluatedRuns = 0,
    this.evaluatedBatches = 0,
    this.skippedRuns = 0,
    this.error,
    this.resolvedSpeakerAliases = const {},
    this.suggestions = const [],
  });

  final TopicSegmentationState state;
  final int evaluatedRuns;
  final int evaluatedBatches;
  final int skippedRuns;
  final Object? error;
  final Map<String, Map<String, String>> resolvedSpeakerAliases;
  final List<SpeakerCandidateSuggestion> suggestions;
}

class _TimedUnit {
  const _TimedUnit({
    required this.utterance,
    required this.file,
    required this.compositeId,
    required this.absStartMs,
    required this.absEndMs,
    required this.speaker,
  });

  final RawUtterance utterance;
  final RecordingFile file;
  final String compositeId;
  final int absStartMs;
  final int absEndMs;
  final String speaker;
}

class _ParsedRollingSection {
  const _ParsedRollingSection({
    required this.continuesPrevious,
    required this.mergesPreviousParagraph,
    required this.title,
    required this.brief,
    required this.overview,
    required this.tags,
    required this.paragraphs,
    this.summary = '',
    this.evidenceSliceIds = const [],
    this.lowValue = false,
    this.conclusions = const [],
    this.audioSource = '',
    this.audioSourceReason = '',
  });

  final bool continuesPrevious;
  final bool mergesPreviousParagraph;
  final String title;
  final String brief;
  final String overview;
  final String summary;
  final List<String> tags;
  final List<_ParsedParagraph> paragraphs;
  final List<String> evidenceSliceIds;
  final bool lowValue;
  final List<String> conclusions;
  final String audioSource;
  final String audioSourceReason;
}

class _ParsedParagraph {
  const _ParsedParagraph({
    required this.uStart,
    required this.uEnd,
    required this.speaker,
    required this.text,
  });

  final int uStart;
  final int uEnd;
  final String speaker;
  final String text;
}

class RollingCleanSegmentService {
  RollingCleanSegmentService({
    required ChatCompletion chat,
    String model = '',
    String Function()? modelResolver,
    bool Function()? ready,
    required Future<Directory> Function() resolveRoot,
    VoiceprintLibraryStore? voiceprintStore,
    AgentConfigStore? agentConfig,
    DateTime Function()? now,
  }) : _chat = chat,
       _model = model,
       _modelResolver = modelResolver,
       _ready = ready,
       _resolveRoot = resolveRoot,
       _voiceprintStore = voiceprintStore,
       _agentConfig = agentConfig,
       _now = now ?? DateTime.now;

  final ChatCompletion _chat;
  final String _model;
  final String Function()? _modelResolver;
  final bool Function()? _ready;
  final Future<Directory> Function() _resolveRoot;
  final VoiceprintLibraryStore? _voiceprintStore;
  final AgentConfigStore? _agentConfig;
  final DateTime Function() _now;

  static const int _maxUtterancesPerBatch = 120;
  static const int _silenceTriggerMs = 15 * 60 * 1000;

  String get effectiveModel {
    final resolved = _modelResolver?.call().trim() ?? '';
    return resolved.isNotEmpty ? resolved : _model.trim();
  }

  bool get isReady => effectiveModel.isNotEmpty && (_ready?.call() ?? true);

  /// 与短轮定时任务的间隔对齐。上限 7 天，避免开发者把间隔改长后被 180 分钟静默截断。
  int get _cycleMinutes =>
      (_agentConfig?.cleanCycleMinutes ?? 30).clamp(1, 10080);
  bool get _cleanOnSilenceGap => _agentConfig?.cleanOnSilenceGap ?? true;
  String get _overlapMode =>
      _agentConfig?.cleanOverlapMode == 'minutes' ? 'minutes' : 'paragraphs';
  int get _overlapParagraphs =>
      (_agentConfig?.cleanOverlapParagraphs ?? 3).clamp(0, 10);
  int get _overlapMinutes =>
      (_agentConfig?.cleanOverlapMinutes ?? 3).clamp(1, 30);

  /// 快速检查是否存在已到达清洗周期或静音停顿门槛的未整理语料。
  bool hasReadyTrigger(
    List<RecordingFile> files,
    TopicSegmentationState state, {
    int? wallClockNowMs,
  }) {
    if (!isReady || files.isEmpty) return false;
    final rawGroups = SegmentProjection.collectActivityGroups(files);
    if (rawGroups.isEmpty) return false;
    final validGroups = <({ProjectedSpeechGroup group, List<_TimedUnit> units})>[
      for (final g in rawGroups)
        () {
          final u = _extractUnits(g);
          return (group: g, units: u);
        }(),
    ].where((e) => e.units.isNotEmpty).toList();
    if (validGroups.isEmpty) return false;
    final nowMs = wallClockNowMs ?? _now().millisecondsSinceEpoch;
    for (var i = 0; i < validGroups.length; i++) {
      final entry = validGroups[i];
      final units = entry.units;
      final existing = state.rollingByAnchor[entry.group.anchorSegmentId];
      final uncovered = _uncoveredUnits(units, existing);
      if (uncovered.isEmpty) continue;
      final isLastGroup = i == validGroups.length - 1;
      final hasLaterGroup =
          !isLastGroup &&
          (validGroups[i + 1].units.first.absStartMs - units.last.absEndMs) >=
              _silenceTriggerMs;
      if (_shouldProcessGroup(
        groupUnits: units,
        uncovered: uncovered,
        isLastGroup: isLastGroup,
        hasLaterGroup: hasLaterGroup,
        forceRecleanAll: false,
        sessionJustEnded: false,
        nowMs: nowMs,
      )) {
        return true;
      }
    }
    return false;
  }

  Future<RollingCleanResult> run(
    List<RecordingFile> files, {
    required TopicSegmentationStore topicStore,
    bool forceRecleanAll = false,
    DateTime? targetDay,
    bool sessionJustEnded = false,
    int? wallClockNowMs,
    void Function(String status)? onProgress,
  }) async {
    var state = forceRecleanAll
        ? await topicStore.readModifyWrite(
            (current) => current.withoutRollingRuns(),
          )
        : (targetDay != null
              ? await topicStore.readModifyWrite(
                  (current) => current.withoutRollingRunsForDay(targetDay),
                )
              : await topicStore.load());
    if (!isReady || files.isEmpty) {
      return RollingCleanResult(state: state);
    }

    final rawGroups = SegmentProjection.collectActivityGroups(files);
    if (rawGroups.isEmpty) {
      return RollingCleanResult(state: state);
    }
    final validGroups = <({ProjectedSpeechGroup group, List<_TimedUnit> units})>[
      for (final g in rawGroups)
        () {
          final u = _extractUnits(g);
          return (group: g, units: u);
        }(),
    ].where((e) => e.units.isNotEmpty).toList();
    if (validGroups.isEmpty) {
      return RollingCleanResult(state: state);
    }

    final nowMs = wallClockNowMs ?? _now().millisecondsSinceEpoch;
    var evaluatedRuns = 0;
    var evaluatedBatches = 0;
    var skippedRuns = 0;
    Object? lastError;
    final resolvedSpeakerAliasesBySession = <String, Map<String, String>>{};
    final emittedSuggestions = <SpeakerCandidateSuggestion>[];

    bool isGroupInTargetDay(ProjectedSpeechGroup g, List<_TimedUnit> u) {
      if (targetDay == null) return true;
      bool matchMs(int ms) {
        if (ms <= 0) return false;
        final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
        return dt.year == targetDay.year &&
            dt.month == targetDay.month &&
            dt.day == targetDay.day;
      }

      if (matchMs(g.startAtMs)) return true;
      return u.any((item) => matchMs(item.absStartMs));
    }

    for (var i = 0; i < validGroups.length; i++) {
      final group = validGroups[i].group;
      final units = validGroups[i].units;
      if (!isGroupInTargetDay(group, units)) {
        skippedRuns++;
        continue;
      }

      final forceGroup = forceRecleanAll || targetDay != null;
      final existingRun = forceGroup
          ? null
          : state.rollingByAnchor[group.anchorSegmentId];
      final uncovered = _uncoveredUnits(units, existingRun);
      if (uncovered.isEmpty) {
        skippedRuns++;
        continue;
      }

      final isLastGroup = i == validGroups.length - 1;
      final hasLaterGroup =
          !isLastGroup &&
          (validGroups[i + 1].units.first.absStartMs - units.last.absEndMs) >=
              _silenceTriggerMs;
      if (!_shouldProcessGroup(
        groupUnits: units,
        uncovered: uncovered,
        isLastGroup: isLastGroup,
        hasLaterGroup: hasLaterGroup,
        forceRecleanAll: forceGroup,
        sessionJustEnded: sessionJustEnded,
        nowMs: nowMs,
      )) {
        skippedRuns++;
        continue;
      }

      final sessionId = _primarySessionOf(group);
      final speakerContext = await _buildVoiceprintContext(sessionId, units);
      final accumulatedSections = <TopicSectionOverride>[
        ...?existingRun?.sections,
      ];
      final coveredIds = <String>{...?existingRun?.coveredUtteranceIds};
      var coveredEndMs = existingRun?.coveredUtteranceEndMs ?? 0;

      final batches = _splitIntoCycleBatches(uncovered);
      final groupCloudClues = <SemanticSpeakerClue>[];
      var groupEvaluatedBatches = 0;
      for (var bi = 0; bi < batches.length; bi++) {
        final batch = batches[bi];
        onProgress?.call(
          '正在结合语义与声纹清洗整理（第 ${evaluatedRuns + 1} 组 · ${bi + 1}/${batches.length}）',
        );
        try {
          final result = await _processBatch(
            batch: batch,
            accumulatedSections: accumulatedSections,
            speakerContext: speakerContext,
          );
          groupCloudClues.addAll(result.clues);
          _mergeBatchSections(accumulatedSections, result.sections, batch);
          for (final u in batch) {
            coveredIds.add(u.compositeId);
            if (u.absEndMs > coveredEndMs) coveredEndMs = u.absEndMs;
          }
          groupEvaluatedBatches++;
          evaluatedBatches++;
        } on Object catch (e) {
          lastError ??= e;
          break;
        }
      }

      if (groupEvaluatedBatches > 0) {
        final sectionsToSave = accumulatedSections.isNotEmpty
            ? accumulatedSections
            : [
                TopicSectionOverride(
                  title: '简短语音',
                  brief: '仅含语气词或零碎短语',
                  overview: '仅含语气词或零碎短语',
                  summary: '仅含语气词或零碎短语',
                  startTurnIndex: 0,
                  endTurnIndex: 0,
                  startAtMs: group.startAtMs,
                  endAtMs: group.endAtMs,
                  lowValue: true,
                  cleanedByCloud: true,
                ),
              ];
        final updatedRun = TopicRunSegmentation(
          runKey: group.anchorSegmentId,
          startAtMs: group.startAtMs,
          endAtMs: group.endAtMs,
          sections: sectionsToSave,
          evaluatedAtMs: nowMs,
          coveredUtteranceEndMs: coveredEndMs,
          coveredUtteranceIds: coveredIds,
        );
        state = await topicStore.readModifyWrite(
          (latest) => latest.withRollingRun(updatedRun).withOrganizerVersion(2),
        );
        evaluatedRuns++;
        if (accumulatedSections.isNotEmpty) {
          await _reconcileGroupVoiceprints(
            sessionId: sessionId,
            group: group,
            sections: accumulatedSections,
            cloudClues: groupCloudClues,
            resolvedAliasesOut: resolvedSpeakerAliasesBySession,
            suggestionsOut: emittedSuggestions,
          );
        }
      }
    }

    if (evaluatedRuns > 0 ||
        ((forceRecleanAll || targetDay != null) && lastError == null)) {
      if (state.organizerVersion < 2) {
        state = state.withOrganizerVersion(2);
        await topicStore.save(state);
      }
    }

    return RollingCleanResult(
      state: state,
      evaluatedRuns: evaluatedRuns,
      evaluatedBatches: evaluatedBatches,
      skippedRuns: skippedRuns,
      error: lastError,
      resolvedSpeakerAliases: resolvedSpeakerAliasesBySession,
      suggestions: emittedSuggestions,
    );
  }

  Future<void> _reconcileGroupVoiceprints({
    required String sessionId,
    required ProjectedSpeechGroup group,
    required List<TopicSectionOverride> sections,
    required List<SemanticSpeakerClue> cloudClues,
    required Map<String, Map<String, String>> resolvedAliasesOut,
    required List<SpeakerCandidateSuggestion> suggestionsOut,
  }) async {
    final vp = _voiceprintStore;
    if (vp == null) return;
    final cleanSes = sessionId.trim();
    if (cleanSes.isEmpty) return;

    final speakerCentroids = <String, List<double>>{};
    final speakerSpeechMs = <String, int>{};
    String? devLabel = group.views.isNotEmpty
        ? group.views.first.file.resolvedSourceDeviceLabel
        : null;
    final sourceLane = group.views.isNotEmpty
        ? group.views.first.file.resolvedSourceLane.code
        : null;

    try {
      final root = await _resolveRoot();
      final profileSet = await SpeakerProfileStore(root: root).load(cleanSes);
      if (profileSet.deviceLabel != null &&
          profileSet.deviceLabel!.trim().isNotEmpty) {
        devLabel = profileSet.deviceLabel;
      }
      for (final p in profileSet.profiles) {
        if (p.centroid.isEmpty) continue;
        final slot = '说话人 ${p.index + 1}';
        speakerCentroids[slot] = p.centroid;
        speakerSpeechMs[slot] = p.speechMs;
      }
    } on Object {
      // 无声纹文件时仅根据语义线索生成候选建议
    }

    final turnPairs = <({String speaker, String text})>[
      for (final sec in sections)
        for (final p in sec.paragraphs) (speaker: p.speaker, text: p.text),
    ];
    final knownNames = vp.preferredRosterNames(limit: 40).toSet();
    final localClues = SemanticSpeakerClueExtractor.extractFromTurnPairs(
      turnPairs,
      knownNames: knownNames,
    );

    final resolution = JointSpeakerResolver.resolveSession(
      session: cleanSes,
      speakerCentroids: speakerCentroids,
      speakerSpeechMs: speakerSpeechMs,
      semanticClues: [...cloudClues, ...localClues],
      voiceprintStore: vp,
      deviceLabel: devLabel,
      sourceLane: sourceLane,
      nowMs: _now().millisecondsSinceEpoch,
    );

    for (final outcome in resolution.autoConfirmed.values) {
      vp.clearSuggestion(
        session: cleanSes,
        speakerSlot: outcome.speakerSlot,
        notify: false,
      );
      (resolvedAliasesOut[cleanSes] ??= {})[outcome.speakerSlot] =
          outcome.personName;
      if (outcome.shouldEnrollChannelCentroid) {
        final centroid = speakerCentroids[outcome.speakerSlot];
        if (centroid != null && centroid.isNotEmpty) {
          vp.upsertPersonAndSample(
            name: outcome.personName,
            embedding: centroid,
            deviceLabel: outcome.deviceLabel,
            sourceLane: sourceLane,
            sceneLabel: '跨设备自适应',
          );
        }
      }
    }

    for (final sug in resolution.suggestions.values) {
      vp.recordCandidateSuggestion(sug, notify: false);
      suggestionsOut.add(sug);
    }
  }

  bool _shouldProcessGroup({
    required List<_TimedUnit> groupUnits,
    required List<_TimedUnit> uncovered,
    required bool isLastGroup,
    required bool hasLaterGroup,
    required bool forceRecleanAll,
    required bool sessionJustEnded,
    required int nowMs,
  }) {
    if (forceRecleanAll || sessionJustEnded) return true;
    final cycleMs = _cycleMinutes * 60 * 1000;
    final spanMs = uncovered.last.absEndMs - uncovered.first.absStartMs;
    if (spanMs >= cycleMs) return true;
    if (_cleanOnSilenceGap) {
      if (hasLaterGroup) return true;
      // 仅对最后一组在途语音检查距今静默时间；已闭合且后继停顿仅 30s..59s 的历史组
      // 严格维持纯声学分段，不误调云端模型。
      if (isLastGroup) {
        final elapsedSinceLastSpeech = nowMs - groupUnits.last.absEndMs;
        if (elapsedSinceLastSpeech >= _silenceTriggerMs) return true;
      }
    }
    return false;
  }

  List<_TimedUnit> _extractUnits(ProjectedSpeechGroup group) {
    final anchorStartMs = group.views.first.file.startAtMs;
    final units = <_TimedUnit>[];
    final seenComposite = <String>{};
    for (final view in group.views) {
      final file = view.file;
      for (final u in view.utterances) {
        if (!isMeaningfulSpeechText(u.text)) continue;
        final cid = '${file.id}::${u.id}';
        if (!seenComposite.add(cid)) continue;
        final absStart = file.startAtMs + u.startMs;
        final minEnd = u.startMs + 200;
        final absEnd = file.startAtMs + (u.endMs > minEnd ? u.endMs : minEnd);
        final spk = (u.speakerLabel ?? '').trim().isEmpty
            ? '未区分'
            : u.speakerLabel!.trim();
        units.add(
          _TimedUnit(
            utterance: u,
            file: file,
            compositeId: cid,
            absStartMs: absStart >= anchorStartMs ? absStart : anchorStartMs,
            absEndMs: absEnd,
            speaker: spk,
          ),
        );
      }
    }
    units.sort((a, b) => a.absStartMs.compareTo(b.absStartMs));
    return units;
  }

  List<_TimedUnit> _uncoveredUnits(
    List<_TimedUnit> allUnits,
    TopicRunSegmentation? existingRun,
  ) {
    if (existingRun == null || existingRun.sections.isEmpty) {
      return allUnits;
    }
    final coveredIds = existingRun.coveredUtteranceIds;
    final coveredEnd = existingRun.coveredUtteranceEndMs;
    return [
      for (final u in allUnits)
        if (!coveredIds.contains(u.compositeId) && u.absEndMs > coveredEnd) u,
    ];
  }

  List<List<_TimedUnit>> _splitIntoCycleBatches(List<_TimedUnit> units) {
    if (units.isEmpty) return const [];
    final cycleMs = _cycleMinutes * 60 * 1000;
    final batches = <List<_TimedUnit>>[];
    var current = <_TimedUnit>[];
    var batchStartMs = units.first.absStartMs;

    for (final u in units) {
      final exceedsTime =
          current.isNotEmpty &&
          ((u.absStartMs - batchStartMs) >= cycleMs ||
              (u.absEndMs - batchStartMs) >= cycleMs * 2);
      final exceedsCount = current.length >= _maxUtterancesPerBatch;
      if (exceedsTime || exceedsCount) {
        batches.add(current);
        current = <_TimedUnit>[];
        batchStartMs = u.absStartMs;
      }
      current.add(u);
    }
    if (current.isNotEmpty) batches.add(current);
    return batches;
  }

  String _primarySessionOf(ProjectedSpeechGroup group) {
    for (final v in group.views) {
      if (v.file.session.trim().isNotEmpty) return v.file.session.trim();
    }
    return group.views.first.file.id;
  }

  Future<Map<String, Object?>> _buildVoiceprintContext(
    String sessionId,
    List<_TimedUnit> units,
  ) async {
    final labels = <String>{for (final u in units) u.speaker}.toList()..sort();
    final pairwiseSimilarities = <Map<String, Object?>>[];
    final weakHints = <Map<String, String>>[];
    final clusterVectors = <String, List<double>>{};

    try {
      final root = await _resolveRoot();
      final profileSet = await SpeakerProfileStore(root: root).load(sessionId);
      final profiles = profileSet.profiles;
      for (final p in profiles) {
        if (p.centroid.isNotEmpty) {
          clusterVectors['说话人 ${p.index + 1}'] = p.centroid;
        }
      }
      for (var i = 0; i < profiles.length; i++) {
        for (var j = i + 1; j < profiles.length; j++) {
          final a = profiles[i];
          final b = profiles[j];
          final sim = VoiceprintLibraryStore.cosineSimilarity(
            a.centroid,
            b.centroid,
          );
          if (sim >= 0.40) {
            pairwiseSimilarities.add({
              'clusterA': '说话人 ${a.index + 1}',
              'clusterB': '说话人 ${b.index + 1}',
              'cosineSimilarity': double.parse(sim.toStringAsFixed(2)),
            });
          }
        }
      }
    } on Object {
      // 声纹表读取失败不阻塞滚动清洗，降级仅用文本说话人标签与置信度。
    }

    final vp = _voiceprintStore;
    var rosterNames = const <String>[];
    final selfSlots = <String>{};
    final knownSlots = <String>{};
    final selfNames = <String>{
      VoiceprintLibraryStore.selfDefaultName,
      if ((vp?.selfProfile?.name ?? '').trim().isNotEmpty)
        vp!.selfProfile!.name.trim(),
    };

    if (vp != null) {
      rosterNames = vp.preferredRosterNames(limit: 12);
      final knownSet = rosterNames.toSet();
      final selfSamples = vp.selfProfile?.samples ?? const <VoiceSampleRecord>[];
      for (final slot in labels) {
        final hint = vp.fuzzyHintFor(session: sessionId, speakerSlot: slot);
        if (hint != null && hint.trim().isNotEmpty) {
          final cleanHint = hint.trim();
          weakHints.add({'slot': slot, 'candidateName': cleanHint});
          knownSlots.add(slot);
          if (selfNames.contains(cleanHint)) selfSlots.add(slot);
        }
        if (selfNames.contains(slot)) {
          selfSlots.add(slot);
          knownSlots.add(slot);
        }
        if (knownSet.contains(slot)) {
          knownSlots.add(slot);
        }
        final vec = clusterVectors[slot];
        if (vec != null && vec.isNotEmpty && selfSamples.isNotEmpty) {
          for (final sample in selfSamples) {
            if (sample.embedding.isEmpty) continue;
            final sim = VoiceprintLibraryStore.cosineSimilarity(
              vec,
              sample.embedding,
            );
            if (sim >= 0.72) {
              selfSlots.add(slot);
              knownSlots.add(slot);
              break;
            }
          }
        }
      }
    }

    // 按说话人汇总纯标量统计（绝不上传任何原始浮点声纹向量）
    final speakerStats = <Map<String, Object?>>[];
    for (final label in labels) {
      final spkUnits = [
        for (final u in units)
          if (u.speaker == label) u,
      ];
      if (spkUnits.isEmpty) continue;
      var totalDurMs = 0;
      var totalChars = 0;
      for (final u in spkUnits) {
        final d = (u.absEndMs - u.absStartMs).clamp(200, 3600000);
        totalDurMs += d;
        totalChars += countMeaningfulChars(u.utterance.text);
      }
      final totalSec = totalDurMs / 1000.0;
      final avgSec = totalSec / spkUnits.length;
      final cps = totalSec > 0 ? totalChars / totalSec : 0.0;
      speakerStats.add({
        'speaker': label,
        'utteranceCount': spkUnits.length,
        'totalDurationSec': double.parse(totalSec.toStringAsFixed(1)),
        'avgDurationSec': double.parse(avgSec.toStringAsFixed(1)),
        'charsPerSec': double.parse(cps.toStringAsFixed(1)),
        'isUserSelf': selfSlots.contains(label),
        'isKnownRoster': knownSlots.contains(label),
      });
    }

    return {
      'observed_speakers': labels,
      if (speakerStats.isNotEmpty) 'speaker_stats': speakerStats,
      if (pairwiseSimilarities.isNotEmpty)
        'cluster_similarities': pairwiseSimilarities,
      if (weakHints.isNotEmpty) 'voiceprint_weak_hints': weakHints,
      if (rosterNames.isNotEmpty) 'known_speaker_roster': rosterNames,
    };
  }

  Map<String, Object?>? _buildSessionBoundaryContext(List<_TimedUnit> batch) {
    if (batch.isEmpty) return null;
    final sessionIds = <String>{
      for (final u in batch)
        if (u.file.session.trim().isNotEmpty) u.file.session.trim(),
    };
    final hasExplicitEnd = batch.any(
      (u) =>
          u.file.explicitSessionEnd ||
          u.file.segments.any((s) => s.explicitSessionEnd),
    );
    if (!hasExplicitEnd || sessionIds.length > 1) return null;
    final durMin = ((batch.last.absEndMs - batch.first.absStartMs) / 60000)
        .clamp(1, 1440)
        .round();
    return {
      'isExplicitBoundedSession': true,
      'sessionDurationMin': durMin,
      'note':
          '该批录音具有用户主动开启并停止的明确会话边界；若内容围绕同一场沟通/会议连贯展开，优先合并为一张完整事件卡；仅在明显跨出无关事件或媒体外放时拆分。',
    };
  }

  Future<({List<_ParsedRollingSection> sections, List<SemanticSpeakerClue> clues})>
  _processBatch({
    required List<_TimedUnit> batch,
    required List<TopicSectionOverride> accumulatedSections,
    required Map<String, Object?> speakerContext,
  }) async {
    final sessionBoundary = _buildSessionBoundaryContext(batch);
    final payload = <String, Object?>{
      'speaker_voiceprint_context': speakerContext,
      'session_boundary_context': ?sessionBoundary,
      'previous_organized_context': _buildOverlapContext(
        accumulatedSections,
        batchStartMs: batch.first.absStartMs,
      ),
      'utterances': [
        for (var i = 0; i < batch.length; i++)
          {
            'u': i,
            'id': batch[i].utterance.id,
            'sliceId': batch[i].utterance.sliceId,
            'offsetSec': ((batch[i].absStartMs - batch.first.absStartMs) / 1000)
                .round(),
            'gapSincePrevSec': i == 0
                ? 0
                : ((batch[i].absStartMs - batch[i - 1].absEndMs) / 1000)
                      .round()
                      .clamp(0, 86400),
            'durSec':
                ((batch[i].absEndMs - batch[i].absStartMs) / 1000)
                    .clamp(0.2, 3600)
                    .toStringAsFixed(1),
            'speaker': batch[i].speaker,
            'spkConf': double.parse(
              (batch[i].utterance.spkConfidence ?? 0.0).toStringAsFixed(2),
            ),
            'text': batch[i].utterance.text.trim(),
            if ((batch[i].utterance.emotion ?? '').trim().isNotEmpty)
              'emotion': batch[i].utterance.emotion!.trim(),
          },
      ],
    };

    final modelToUse = effectiveModel;
    final temperature = (_agentConfig?.temperature ?? 0.2).clamp(0.0, 1.0);
    final raw = await _chat.complete(
      [
        ChatMessage(role: 'system', content: _buildSystemPrompt()),
        ChatMessage(role: 'user', content: jsonEncode(payload)),
      ],
      model: modelToUse,
      temperature: temperature,
      maxTokens: 3200,
    );

    final parsed = _parseResponse(raw, batch);
    return (
      sections: _normalizeAndFillCoverage(parsed.sections, batch),
      clues: parsed.clues,
    );
  }

  Map<String, Object?> _buildOverlapContext(
    List<TopicSectionOverride> accumulated, {
    required int batchStartMs,
  }) {
    if (accumulated.isEmpty) {
      return const {'hasPrevious': false};
    }
    final lastSec = accumulated.last;
    final allParagraphs = <TopicParagraph>[
      for (final s in accumulated) ...s.paragraphs,
    ];
    final tailParagraphs = <TopicParagraph>[];
    if (_overlapMode == 'minutes') {
      final cutoff = batchStartMs - _overlapMinutes * 60 * 1000;
      for (final p in allParagraphs) {
        if (p.endAtMs >= cutoff) tailParagraphs.add(p);
      }
      if (tailParagraphs.isEmpty && allParagraphs.isNotEmpty) {
        tailParagraphs.add(allParagraphs.last);
      }
    } else if (_overlapParagraphs > 0 && allParagraphs.isNotEmpty) {
      final skip = math.max(0, allParagraphs.length - _overlapParagraphs);
      tailParagraphs.addAll(allParagraphs.skip(skip));
    }

    return {
      'hasPrevious': true,
      'previousSection': {
        'title': lastSec.title,
        'brief': lastSec.brief,
        'overview': lastSec.overview,
        'summary': lastSec.summary.isNotEmpty ? lastSec.summary : lastSec.brief,
        'audioSource': lastSec.audioSource.isEmpty
            ? AudioSourceKind.conversation
            : lastSec.audioSource,
      },
      'overlapMode': _overlapMode,
      'tailParagraphs': [
        for (final p in tailParagraphs)
          {'speaker': p.speaker, 'text': p.text},
      ],
    };
  }

  String _buildSystemPrompt() {
    final customStyle =
        _agentConfig?.effectivePromptFor('polish').trim() ?? '';
    final skills = _agentConfig?.enabledSkillRules ?? const <String>[];
    final buf = StringBuffer()
      ..writeln(
        '你是录音语义清洗、话题拆分与音源判别专家。输入是一段按时间顺序编号 [u=0..N-1] 的连续语音识别原文 utterances，'
        '以及上一轮已整理尾部上下文 previous_organized_context 和标量声纹辅助信息 speaker_voiceprint_context。',
      )
      ..writeln()
      ..writeln('核心任务：')
      ..writeln(
        '1. **彻底过滤噪音与无实质口水**：音频中常见的静音幻觉（如孤立的 `.` / `。` / `Yeah.` / `I.` / `The.` / `Okay.` / `그.` / `응.` / `아.`）'
        '以及去掉语气词后不足 5 字且无独立事实的纯应答碎语（如「嗯，好的」「好的」「可以」「行」「对对对」「拜拜」「喂你好」「我看看」），'
        '能顺滑并入相邻主话题时只保留必要语义、禁止单独成卡；无法并入则设 `lowValue: true` 或省略段落。'
        '【硬性红线】严禁将「嗯，好的」「好的」「可以」「行」「Yeah」「Okay」「喂」「未识别到语音」「实时切片 #1」或任何单字当作卡片标题！',
      )
      ..writeln(
        '2. **声纹 + 上下文联合分析（说话人与音源类型 `audioSource`）**：\n'
        '   - **说话人纠偏**：结合 `speaker`、`spkConf`、`cluster_similarities`、`speaker_stats` 及一问一答上下文纠偏低置信度或「未区分」标签；无法确定保持「未区分」，严禁捏造陌生人名。\n'
        '   - **音源类型判定 (`audioSource`: `"conversation"` | `"media"` | `"uncertain"`)**：结合 `speaker_voiceprint_context`（如 `isUserSelf` 是否本人、`isKnownRoster` 是否熟人、是否突然出现陌生连续单口高语速 `charsPerSec`）与上下文内容综合推理：\n'
        '     * 满足以下特征时判为 `"media"`，并用 8~16 字给出 `"audioSourceReason"`（如 `"短视频解说与关注引导"`）：① 出现短视频/抖音/视频号/播客常见开场钩子、频道自报或互动引导词（如「关注我」「点赞收藏」「一键三连」「评论区」「点击下方」「小黄车」「本期视频」「下期见」「据视频介绍」「这里是XX情报局」「给大家介绍这款」「家人们」「看完我的解读」「没想到有人直接把…」）；② 持续第三人称科普/资讯/带货/剧情旁白且无本人（`isUserSelf=true`）应答与现场问答交互；③ 短时间（15~60 秒）内无过渡连续跳跃多个毫不相干的科普/广告/剧情段（典型刷视频滑动）。\n'
        '     * 【反例保护】若内容明显是现场对话或口述指令（即使谈及「视频」二字，如“我想做一个视频演示”“开放订阅里有视频生成”“喂老板你好”“咱俩沟通脱节”），一律判为 `"conversation"`！无法判断时标 `"uncertain"`，绝不武断断言。',
      )
      ..writeln(
        '3. **精准话题拆分与沉浸式大时段活动归拢（严禁把短视频并入工作卡）**：\n'
        '   - **沉浸式大时段归拢（应当合并）**：同一议题/同一通电话/同一次持续开发或会议内部的短暂思考停顿、同人连续发言跨切片续说（跨批设 `continuesPrevious=true`），或在主议题中间穿插仅 1 句顺口生活插话后立刻回到原议题；若输入带 `session_boundary_context.isExplicitBoundedSession=true`（用户主动起停的随用随开会议/沟通），只要整体主题连贯就优先整场归拢为一卡，仅在明显跨出无关事件或出现媒体外放时再拆。\n'
        '   - **必须拆分为不同 section 的边界**：\n'
        '     a) **主题/项目切换**：即使说话人相同、停顿只有 10~40 秒，只要明显结束上一项需求并转入另一独立产品/任务（例如从“蓝牙断连本机兜底需求”转向“输入法胶囊窗口提示需求”，或从“网站版权修改”转向“接电话谈 RPA+Computer Use 架构”），必须拆为独立卡片；\n'
        '     b) **通话/会议起止**：接听来电、挂断告别转入独白总结、宣布开会等状态转换点必须拆分；\n'
        '     c) **音源切换（真实对话 ↔ 短视频/媒体外放）**：**绝对禁止**将刷抖音/视频号听到的声音吸纳合并进相邻的真实对话或工作卡！必须单独拆分成 `audioSource: "media"` 卡片（连续刷多条短视频且中间没有真实对话，可归为一张媒体播放记录）。\n'
        '   - **互斥分段约束**：各 section 必须按时间顺序互斥分段，禁止多个 section 的 `uStart..uEnd` 交错或互相嵌套。',
      )
      ..writeln(
        '4. **按说话人与语义润色自然段，且保证标题与描述严格一致**：\n'
        '   - `paragraphs`: `{"uStart":起始u,"uEnd":结束u,"speaker":"说话人标签","text":"合并去口水后的自然段"}`（同人连续完整意思合并，不按分片切碎）；\n'
        '   - `title`: 6-18字高度凝练且信息完整的具体标题，必须准确概括本段 `paragraphs` 的核心议题（媒体外放可如 `短视频：Rust重写轻量3D建模`）；严禁单字或口水应答标题；\n'
        '   - `summary` / `brief` / `overview`: 必须与 `title` 及 `paragraphs` 描述同一对象和范围。`brief`（1~2 句，35~90 字）优先采用「核心主题 + 明确结论/决定/下一步」结构，让用户不点总结就能在首屏看懂讲了什么、定了什么；无明确结论时客观简述主题，严禁编造。`summary` 可与 `brief` 一致，`overview` 为 2-4 句阶段概述；\n'
        '   - `conclusions`: 可选数组，仅当原文有明确共识、决定或待办时输出 1~3 条单句（例如 `["周五前完成接口联调", "周四对齐客户试用名单"]`）；闲聊或无明确结论时必须返回 `[]`，严禁凑数或编造；\n'
        '   - `continuesPrevious`: 若紧接 `previousSection` 且属于同一对话/同一主题且 `audioSource` 一致则为 `true`，并**必须重新生成涵盖「前文 + 本批新增」全貌的 `title` / `summary` / `brief` / `overview`**（绝不可只写一半）；若新切换话题或 `audioSource` 变化（如从对话切到刷视频），必须为 `false`；\n'
        '   - `mergesPreviousParagraph`: 仅当 `continuesPrevious=true` 且首段确系上批末句打断续说时为 `true`（只输出新增续接部分）；\n'
        '   - `lowValue`: 仅当独立片段纯属试麦、单字、寒暄口水（如“嗯，好的”“喂喂试一下”）且无法并入相邻话题时设为 `true`。',
      )
      ..writeln(
        '5. **情绪仅供理解**：输入中的 `emotion` 与声纹元信息只辅助理解语气和说话人，禁止把 `emotion`、切片编号、「已合并 N 段」、「（推测）」等工程标记写进文本输出。',
      )
      ..writeln(
        '6. **忠实不编造**：严格忠于输入事实，只输出合法 JSON：'
        '{"sections":[{"continuesPrevious":false,"mergesPreviousParagraph":false,"lowValue":false,"audioSource":"conversation","audioSourceReason":"","title":"...","summary":"...","brief":"...","overview":"...","conclusions":[],"tags":["关键词"],"paragraphs":[{"uStart":0,"uEnd":2,"speaker":"说话人 1","text":"..."}]}],"speakerClues":[{"slot":"说话人 1","name":"真实姓名","confidence":0.86,"kind":"vocative","evidence":"原文依据"}]}。'
        '其中 `speakerClues` 为可选字段：仅当对话中出现自报家门或直接呼语-应答对时填写；不确定请省略或返回 `[]`。'
        '不要输出 Markdown 代码块之外的多余说明。',
      );
    if (customStyle.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('用户风格偏好：$customStyle');
    }
    if (skills.isNotEmpty) {
      buf
        ..writeln()
        ..writeln('启用规则：${skills.join('；')}');
    }
    return buf.toString();
  }

  ({List<_ParsedRollingSection>? sections, List<SemanticSpeakerClue> clues})
  _parseResponse(
    String raw,
    List<_TimedUnit> batch,
  ) {
    final jsonText = _extractJsonObject(raw);
    if (jsonText == null) return (sections: null, clues: const []);
    final Object? decoded;
    try {
      decoded = jsonDecode(jsonText);
    } on Object {
      return (sections: null, clues: const []);
    }
    if (decoded is! Map<String, dynamic>) {
      return (sections: null, clues: const []);
    }
    final rawSections = decoded['sections'];
    if (rawSections is! List) return (sections: null, clues: const []);
    final clues = SemanticSpeakerClueExtractor.parseCloudClues(
      decoded['speakerClues'],
      knownNames: _voiceprintStore?.preferredRosterNames(limit: 40).toSet() ??
          const {},
    );

    final count = batch.length;
    final parsed = <_ParsedRollingSection>[];
    for (final s in rawSections) {
      if (s is! Map<String, dynamic>) continue;
      final copy = SectionCopy.fromModel(s);
      final title = copy.title;
      final brief = copy.brief;
      final overview = copy.overview;
      final summary = copy.summary;
      final continuesPrev = s['continuesPrevious'] == true;
      final mergesPrevPara = continuesPrev && s['mergesPreviousParagraph'] == true;
      final tags = <String>[
        for (final t in (s['tags'] as List? ?? const []))
          if ('$t'.trim().isNotEmpty) '$t'.trim(),
      ];
      final rawParas = s['paragraphs'] as List? ?? const [];
      final paras = <_ParsedParagraph>[];
      for (final p in rawParas) {
        if (p is! Map<String, dynamic>) continue;
        final text = '${p['text'] ?? ''}'.trim();
        if (!isMeaningfulSpeechText(text)) continue;
        final uStart = ((p['uStart'] as num?)?.toInt() ?? 0).clamp(0, count - 1);
        final uEnd = ((p['uEnd'] as num?)?.toInt() ?? uStart).clamp(
          uStart,
          count - 1,
        );
        final rawLen = batch
            .sublist(uStart, uEnd + 1)
            .map((u) => u.utterance.text.trim().length)
            .fold<int>(0, (a, b) => a + b);
        if (text.length > (rawLen * 2.5 + 80)) {
          // 防模型幻觉大幅扩写：退回确定性口语整理拼接，不丢原句也不扩写
          final safeText = _joinUnitsClean(batch.sublist(uStart, uEnd + 1));
          if (!isMeaningfulSpeechText(safeText)) continue;
          paras.add(
            _ParsedParagraph(
              uStart: uStart,
              uEnd: uEnd,
              speaker: _resolveSpeaker(
                '${p['speaker'] ?? ''}',
                batch.sublist(uStart, uEnd + 1),
              ),
              text: safeText,
            ),
          );
          continue;
        }
        paras.add(
          _ParsedParagraph(
            uStart: uStart,
            uEnd: uEnd,
            speaker: _resolveSpeaker(
              '${p['speaker'] ?? ''}',
              batch.sublist(uStart, uEnd + 1),
            ),
            text: text,
          ),
        );
      }
      if (paras.isEmpty) continue;
      final evIds = SectionCopy.evidenceSliceIds(
        s,
        fallback: [
          for (final p in paras)
            for (var k = p.uStart; k <= p.uEnd && k < batch.length; k++)
              if (batch[k].utterance.sliceId.trim().isNotEmpty)
                batch[k].utterance.sliceId,
        ],
      );
      parsed.add(
        _ParsedRollingSection(
          continuesPrevious: continuesPrev,
          mergesPreviousParagraph: mergesPrevPara,
          title: title,
          brief: brief,
          overview: overview,
          summary: summary,
          tags: tags,
          paragraphs: paras,
          evidenceSliceIds: evIds,
          lowValue: s['lowValue'] == true,
          conclusions: copy.conclusions,
          audioSource: copy.audioSource,
          audioSourceReason: copy.audioSourceReason,
        ),
      );
    }
    return (sections: parsed, clues: clues);
  }

  /// 确保 `[0 .. batch.length - 1]` 全部有效语音都有落脚点，噪音/纯口水不污染有效卡片。
  List<_ParsedRollingSection> _normalizeAndFillCoverage(
    List<_ParsedRollingSection>? parsed,
    List<_TimedUnit> batch,
  ) {
    if (parsed == null) {
      return [_localFallbackSection(batch, 0, batch.length - 1)];
    }
    if (parsed.isEmpty) {
      final meaningfulChars = [
        for (final u in batch)
          if (!isNoiseOrFillerText(u.utterance.text))
            countMeaningfulChars(u.utterance.text),
      ].fold<int>(0, (a, b) => a + b);
      // 模型按规则 1 明确返回 {"sections": []} 跳过纯碎片/口水批时，不强造「录音整理」卡片
      if (meaningfulChars <= 8) return const [];
      return [_localFallbackSection(batch, 0, batch.length - 1)];
    }

    // 1. 先保证每个 section 内段落按 uStart 升序排列
    final orderedParsed = <_ParsedRollingSection>[
      for (final sec in parsed)
        () {
          final sortedParas = [...sec.paragraphs]
            ..sort((a, b) {
              final cmp = a.uStart.compareTo(b.uStart);
              return cmp != 0 ? cmp : a.uEnd.compareTo(b.uEnd);
            });
          return _ParsedRollingSection(
            continuesPrevious: sec.continuesPrevious,
            mergesPreviousParagraph: sec.mergesPreviousParagraph,
            title: sec.title,
            brief: sec.brief,
            overview: sec.overview,
            summary: sec.summary,
            tags: sec.tags,
            paragraphs: sortedParas,
            evidenceSliceIds: sec.evidenceSliceIds,
            lowValue: sec.lowValue,
            conclusions: sec.conclusions,
            audioSource: sec.audioSource,
            audioSourceReason: sec.audioSourceReason,
          );
        }(),
    ];

    // 2. 记录各索引归属的 section 下标与覆盖标记
    final ownerByIndex = List<int?>.filled(batch.length, null);
    final covered = List<bool>.filled(batch.length, false);
    for (var sIdx = 0; sIdx < orderedParsed.length; sIdx++) {
      for (final p in orderedParsed[sIdx].paragraphs) {
        for (var i = p.uStart; i <= p.uEnd; i++) {
          covered[i] = true;
          ownerByIndex[i] ??= sIdx;
        }
      }
    }

    // 3. 吸收同一 section 内部跳过的小间隙，避免同一段话中间几句被拆成嵌套碎片卡
    final absorbed = <_ParsedRollingSection>[];
    for (var sIdx = 0; sIdx < orderedParsed.length; sIdx++) {
      final sec = orderedParsed[sIdx];
      final paras = [...sec.paragraphs];
      for (var pi = 0; pi + 1 < paras.length; pi++) {
        final prev = paras[pi];
        final next = paras[pi + 1];
        if (next.uStart <= prev.uEnd + 1) continue;
        final gapStart = prev.uEnd + 1;
        final gapEnd = next.uStart - 1;
        var hasForeignOwner = false;
        for (var k = gapStart; k <= gapEnd; k++) {
          if (ownerByIndex[k] != null || covered[k]) {
            hasForeignOwner = true;
            break;
          }
        }
        if (hasForeignOwner) continue;
        final timeGapMs =
            batch[next.uStart].absStartMs - batch[prev.uEnd].absEndMs;
        if (timeGapMs >= 30 * 1000) continue;

        final gapDurationMs =
            batch[gapEnd].absEndMs - batch[gapStart].absStartMs;
        final gapMeaningfulChars = [
          for (var k = gapStart; k <= gapEnd; k++)
            if (!isNoiseOrFillerText(batch[k].utterance.text))
              countMeaningfulChars(batch[k].utterance.text),
        ].fold<int>(0, (a, b) => a + b);
        final gapKey = _compactKeyText(
          [
            for (var k = gapStart; k <= gapEnd; k++)
              if (!isNoiseOrFillerText(batch[k].utterance.text))
                batch[k].utterance.text,
          ].join(),
        );
        final adjacentKey =
            _compactKeyText(prev.text) + _compactKeyText(next.text);
        final coveredBySurroundingCopy =
            gapKey.isNotEmpty && adjacentKey.contains(gapKey);

        if (prev.speaker == next.speaker ||
            gapDurationMs <= 10 * 1000 ||
            gapMeaningfulChars <= 25 ||
            coveredBySurroundingCopy) {
          paras[pi] = _ParsedParagraph(
            uStart: prev.uStart,
            uEnd: gapEnd,
            speaker: prev.speaker,
            text: prev.text,
          );
          for (var k = gapStart; k <= gapEnd; k++) {
            covered[k] = true;
            ownerByIndex[k] = sIdx;
          }
        }
      }
      absorbed.add(
        _ParsedRollingSection(
          continuesPrevious: sec.continuesPrevious,
          mergesPreviousParagraph: sec.mergesPreviousParagraph,
          title: sec.title,
          brief: sec.brief,
          overview: sec.overview,
          summary: sec.summary,
          tags: sec.tags,
          paragraphs: paras,
          evidenceSliceIds: sec.evidenceSliceIds,
          lowValue: sec.lowValue,
          conclusions: sec.conclusions,
          audioSource: sec.audioSource,
          audioSourceReason: sec.audioSourceReason,
        ),
      );
    }

    final normalized = <({int ownerIdx, _ParsedRollingSection sec})>[
      for (var sIdx = 0; sIdx < absorbed.length; sIdx++)
        (ownerIdx: sIdx, sec: absorbed[sIdx]),
    ];

    // 4. 检查剩余遗漏区间：纯噪音/<=8字零碎漏句不强造孤立碎片卡
    var nextOwnerIdx = absorbed.length;
    var i = 0;
    while (i < batch.length) {
      if (covered[i]) {
        i++;
        continue;
      }
      var j = i;
      while (j + 1 < batch.length && !covered[j + 1]) {
        j++;
      }
      final hasSubstantiveSpeech = [
        for (var k = i; k <= j; k++) batch[k].utterance.text,
      ].any((t) => isMeaningfulSpeechText(t) && !isNoiseOrFillerText(t));
      final spanMeaningfulChars = [
        for (var k = i; k <= j; k++)
          if (!isNoiseOrFillerText(batch[k].utterance.text))
            countMeaningfulChars(batch[k].utterance.text),
      ].fold<int>(0, (a, b) => a + b);
      if (hasSubstantiveSpeech && spanMeaningfulChars > 8) {
        final fallbackSec = _localFallbackSection(batch, i, j);
        if (fallbackSec.paragraphs.isNotEmpty) {
          final assignedOwner = nextOwnerIdx++;
          for (var k = i; k <= j; k++) {
            ownerByIndex[k] ??= assignedOwner;
          }
          normalized.add((ownerIdx: assignedOwner, sec: fallbackSec));
        }
      }
      i = j + 1;
    }

    normalized.sort((a, b) {
      final aStart = a.sec.paragraphs.isEmpty ? 0 : a.sec.paragraphs.first.uStart;
      final bStart = b.sec.paragraphs.isEmpty ? 0 : b.sec.paragraphs.first.uStart;
      return aStart.compareTo(bStart);
    });

    // 二次合并同一 section 内连续相同说话人的相邻段落，并做标题/描述一致性收口
    return [
      for (var sIdx = 0; sIdx < normalized.length; sIdx++)
        _compactSection(
          normalized[sIdx].sec,
          batch,
          isFirstBatchSection: sIdx == 0,
          ownerByIndex: ownerByIndex,
          secOwnerIdx: normalized[sIdx].ownerIdx,
        ),
    ];
  }

  static String _compactKeyText(String raw) {
    return raw.replaceAll(RegExp(r'[\s\p{P}\p{S}]', unicode: true), '');
  }

  _ParsedRollingSection _compactSection(
    _ParsedRollingSection sec,
    List<_TimedUnit> batch, {
    required bool isFirstBatchSection,
    List<int?>? ownerByIndex,
    int? secOwnerIdx,
  }) {
    final merged = <_ParsedParagraph>[];
    for (final p in sec.paragraphs) {
      if (merged.isNotEmpty && merged.last.speaker == p.speaker) {
        final prev = merged.last;
        final gapMs = batch[p.uStart].absStartMs - batch[prev.uEnd].absEndMs;
        var crossesOtherSection = false;
        if (ownerByIndex != null && secOwnerIdx != null) {
          final spanEnd = math.min(p.uStart, ownerByIndex.length);
          for (var k = math.max(0, prev.uEnd + 1); k < spanEnd; k++) {
            final owner = ownerByIndex[k];
            if (owner != null && owner != secOwnerIdx) {
              crossesOtherSection = true;
              break;
            }
          }
        }
        if (!crossesOtherSection && gapMs < 30 * 1000) {
          merged[merged.length - 1] = _ParsedParagraph(
            uStart: math.min(prev.uStart, p.uStart),
            uEnd: math.max(prev.uEnd, p.uEnd),
            speaker: prev.speaker,
            text: joinPolishedUtterances(prev.text, p.text),
          );
          continue;
        }
      }
      merged.add(p);
    }
    final seedText = merged.map((p) => p.text).join(' ');
    final consistent = SectionCopy.resolveConsistent(
      title: sec.title,
      brief: sec.brief,
      overview: sec.overview,
      summary: sec.summary,
      bodySeedText: seedText,
      fallbackTitle: '阶段整理',
      conclusions: sec.conclusions,
      audioSource: sec.audioSource,
      audioSourceReason: sec.audioSourceReason,
    );
    return _ParsedRollingSection(
      continuesPrevious: isFirstBatchSection && sec.continuesPrevious,
      mergesPreviousParagraph: isFirstBatchSection && sec.mergesPreviousParagraph,
      title: consistent.title,
      brief: consistent.brief,
      overview: consistent.overview,
      summary: consistent.summary,
      tags: sec.tags,
      paragraphs: merged,
      evidenceSliceIds: sec.evidenceSliceIds,
      lowValue: sec.lowValue,
      conclusions: consistent.conclusions,
      audioSource: consistent.audioSource,
      audioSourceReason: consistent.audioSourceReason,
    );
  }

  void _mergeBatchSections(
    List<TopicSectionOverride> accumulated,
    List<_ParsedRollingSection> incoming,
    List<_TimedUnit> batch,
  ) {
    for (final sec in incoming) {
      final topicParagraphs = <TopicParagraph>[
        for (final p in sec.paragraphs)
          TopicParagraph(
            speaker: p.speaker,
            text: p.text,
            startAtMs: batch[p.uStart].absStartMs,
            endAtMs: batch[p.uEnd].absEndMs,
            srcUtteranceIds: [
              for (var k = p.uStart; k <= p.uEnd; k++) batch[k].compositeId,
            ],
          ),
      ];
      if (topicParagraphs.isEmpty) continue;

      final secStart = topicParagraphs.first.startAtMs;
      final secEnd = topicParagraphs.last.endAtMs;
      final incomingMedia = AudioSourceKind.isMedia(sec.audioSource);
      final prevMedia =
          accumulated.isNotEmpty &&
          AudioSourceKind.isMedia(accumulated.last.audioSource);
      final canContinuePrevious =
          accumulated.isNotEmpty &&
          sec.continuesPrevious &&
          incomingMedia == prevMedia;

      if (canContinuePrevious) {
        final prev = accumulated.last;
        final mergedParas = [...prev.paragraphs];
        var startIdx = 0;
        final canJoinTail = mergedParas.isNotEmpty &&
            (sec.mergesPreviousParagraph ||
                (mergedParas.last.speaker == topicParagraphs.first.speaker &&
                    (topicParagraphs.first.startAtMs - mergedParas.last.endAtMs) <
                        30 * 1000));
        if (canJoinTail) {
          final tail = mergedParas.last;
          final head = topicParagraphs.first;
          mergedParas[mergedParas.length - 1] = TopicParagraph(
            speaker: tail.speaker == '未区分' ? head.speaker : tail.speaker,
            text: _dedupAndJoin(tail.text, head.text),
            startAtMs: tail.startAtMs,
            endAtMs: math.max(tail.endAtMs, head.endAtMs),
            srcUtteranceIds: {
              ...tail.srcUtteranceIds,
              ...head.srcUtteranceIds,
            }.toList(),
          );
          startIdx = 1;
        }
        mergedParas.addAll(topicParagraphs.skip(startIdx));

        final incomingTitleValid = !isMeaninglessTitle(sec.title);
        final nextBrief = sec.brief.trim().isNotEmpty ? sec.brief : prev.brief;
        final nextSummary = sec.summary.trim().isNotEmpty
            ? sec.summary
            : (sec.brief.trim().isNotEmpty ? sec.brief : prev.summary);
        final nextOverview = sec.overview.trim().isNotEmpty
            ? sec.overview
            : prev.overview;
        final mergedSeed = mergedParas.map((p) => p.text).join(' ');
        final mergedConclusions = sec.conclusions.isNotEmpty
            ? sec.conclusions
            : prev.conclusions;
        final consistent = SectionCopy.resolveConsistent(
          title: incomingTitleValid ? sec.title : prev.title,
          brief: nextBrief,
          overview: nextOverview,
          summary: nextSummary,
          bodySeedText: mergedSeed,
          fallbackTitle: '阶段整理',
          conclusions: mergedConclusions,
          audioSource: sec.audioSource.isNotEmpty
              ? sec.audioSource
              : prev.audioSource,
          audioSourceReason: sec.audioSourceReason.isNotEmpty
              ? sec.audioSourceReason
              : prev.audioSourceReason,
        );

        accumulated[accumulated.length - 1] = prev.copyWith(
          title: consistent.title,
          brief: consistent.brief,
          overview: consistent.overview,
          summary: consistent.summary,
          tags: {...prev.tags, ...sec.tags}.toList(),
          paragraphs: mergedParas,
          cleanedByCloud: true,
          endAtMs: math.max(prev.endAtMs, secEnd),
          endTurnIndex: mergedParas.length - 1,
          evidenceSliceIds: {
            ...prev.evidenceSliceIds,
            ...sec.evidenceSliceIds,
          }.toList(),
          lowValue: prev.lowValue && sec.lowValue,
          conclusions: consistent.conclusions,
          audioSource: consistent.audioSource,
          audioSourceReason: consistent.audioSourceReason,
        );
      } else {
        accumulated.add(
          TopicSectionOverride(
            title: sec.title,
            brief: sec.brief,
            overview: sec.overview,
            summary: sec.summary.isNotEmpty ? sec.summary : sec.brief,
            startTurnIndex: 0,
            endTurnIndex: topicParagraphs.length - 1,
            tags: sec.tags,
            paragraphs: topicParagraphs,
            cleanedByCloud: true,
            startAtMs: secStart,
            endAtMs: secEnd,
            evidenceSliceIds: sec.evidenceSliceIds,
            lowValue: sec.lowValue,
            conclusions: sec.conclusions,
            audioSource: sec.audioSource,
            audioSourceReason: sec.audioSourceReason,
          ),
        );
      }
    }
  }

  static String _dedupAndJoin(String prev, String next) {
    final p = prev.trim();
    final n = next.trim();
    if (p.isEmpty) return n;
    if (n.isEmpty) return p;
    if (p.endsWith(n) || p.contains(n)) return p;
    if (n.startsWith(p)) return n;
    return joinPolishedUtterances(p, n);
  }

  String _resolveSpeaker(String candidate, List<_TimedUnit> span) {
    final trimmed = candidate.trim();
    if (trimmed.isNotEmpty && trimmed != 'null') return trimmed;
    for (final u in span) {
      if (u.speaker != '未区分' && u.speaker.isNotEmpty) return u.speaker;
    }
    return '未区分';
  }

  String _joinUnitsClean(List<_TimedUnit> span) {
    var acc = '';
    for (final u in span) {
      final clean = cleanSpokenFillers(u.utterance.text);
      if (clean.isEmpty || !isMeaningfulSpeechText(clean)) continue;
      acc = acc.isEmpty ? clean : joinPolishedUtterances(acc, clean);
    }
    return acc;
  }

  _ParsedRollingSection _localFallbackSection(
    List<_TimedUnit> batch,
    int startIdx,
    int endIdx,
  ) {
    final paras = _buildLocalParagraphs(batch, startIdx, endIdx);
    final seed = paras.map((p) => p.text).join(' ');
    final detected = AudioSourceClassifier.classify(
      text: seed,
      speakers: [for (final p in paras) p.speaker],
      turnCount: paras.length,
    );
    final consistent = SectionCopy.resolveConsistent(
      title: '',
      brief: '',
      overview: '',
      summary: '',
      bodySeedText: seed,
      fallbackTitle: '录音整理',
      audioSource: detected.audioSource,
      audioSourceReason: detected.reason,
    );
    final isLowVal =
        isNoiseOrFillerText(seed) || countMeaningfulChars(seed) <= 6;
    return _ParsedRollingSection(
      continuesPrevious: false,
      mergesPreviousParagraph: false,
      title: consistent.title,
      brief: consistent.brief,
      overview: consistent.overview,
      summary: consistent.summary,
      tags: const [],
      paragraphs: paras,
      evidenceSliceIds: {
        for (var k = startIdx; k <= endIdx && k < batch.length; k++)
          if (batch[k].utterance.sliceId.trim().isNotEmpty)
            batch[k].utterance.sliceId,
      }.toList(),
      lowValue: isLowVal,
      audioSource: consistent.audioSource,
      audioSourceReason: consistent.audioSourceReason,
    );
  }

  List<_ParsedParagraph> _buildLocalParagraphs(
    List<_TimedUnit> batch,
    int startIdx,
    int endIdx,
  ) {
    final paras = <_ParsedParagraph>[];
    for (var i = startIdx; i <= endIdx; i++) {
      final u = batch[i];
      final clean = cleanSpokenFillers(u.utterance.text);
      if (clean.isEmpty || !isMeaningfulSpeechText(clean)) continue;
      if (paras.isNotEmpty &&
          paras.last.speaker == u.speaker &&
          (u.absStartMs - batch[paras.last.uEnd].absEndMs) < 30 * 1000) {
        final prev = paras.last;
        paras[paras.length - 1] = _ParsedParagraph(
          uStart: prev.uStart,
          uEnd: i,
          speaker: prev.speaker,
          text: joinPolishedUtterances(prev.text, clean),
        );
      } else {
        paras.add(
          _ParsedParagraph(
            uStart: i,
            uEnd: i,
            speaker: u.speaker,
            text: clean,
          ),
        );
      }
    }
    return paras;
  }

  static String? _extractJsonObject(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final start = trimmed.indexOf('{');
    final end = trimmed.lastIndexOf('}');
    if (start < 0 || end <= start) return null;
    return trimmed.substring(start, end + 1);
  }
}
