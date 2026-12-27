/// 应用核心状态机 —— 时间轴数据、勾选式总结、生成进度、路由栈、会话持久化。
///
/// 与原型（prototype/index.html）保持一致的交互语义：卡片两行折叠、勾选模式锁 Tab、
/// 走"记录 → 勾选 → 生成 → 结果页"的主线，路由栈扁平化。
///
/// 与原型**不同**的地方（正式版）：生成不再是 6 秒假进度，而是真实的
/// 转写 + 大模型调用（[SummaryGenerator]）；录音数据来自真实设备同步
/// （[RecordingSyncService]）；导航栈与总结卡落 shared_preferences，冷启动恢复。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../data/seed.dart';
import '../../services/ai/day_input.dart';
import '../../services/ai/gemini_day_organizer.dart';
import '../../services/ai/local_llm_models.dart';
import '../../services/ai/summary_checkpoint_store.dart';
import '../../services/ai/summary_generator.dart';
import '../../services/audio/live_audio_recorder.dart';
import '../../services/audio/recording_status.dart';
import '../../services/feedback/app_diagnostics_log.dart';
import '../../services/media/media_backup_service.dart';
import '../../services/photos/dyj_photo_orientation.dart';
import '../../services/photos/photo_library_service.dart';
import '../../services/recordings/multi_track_reconciler.dart';
import '../../services/recordings/recording_pipeline.dart';
import '../../services/recordings/recording_store.dart';
import '../../services/recordings/recording_take.dart';
import '../../services/recordings/recordings_manifest.dart';
import '../../services/recordings/recording_sync_service.dart';
import '../../services/recordings/segment_projection.dart';
import '../../services/recordings/speaker_profile_store.dart';
import '../../services/schedule/cleaning_replay.dart';
import '../../services/schedule/cleaning_task_ids.dart';
import '../../services/schedule/task_scheduler.dart';
import '../../services/segment/fast_topic_segment_agent.dart';
import '../../services/segment/record_value_classifier.dart';
import '../../services/voiceprint/joint_speaker_resolver.dart';
import '../device/card_gateway.dart';
import '../models/day_organization.dart';
import '../models/record.dart';
import '../models/recording.dart';
import '../models/segment_view.dart';
import '../models/summary.dart';
import '../storage/storage.dart';
import 'voiceprint_library_store.dart';

part 'day_organization_store.dart';

enum RootTab { timeline, setting }

enum FeedFilter { all, event, summary }

class RouteEntry {
  final String type; // 'sum' | 'detail'
  final String id;
  const RouteEntry(this.type, this.id);

  @override
  bool operator ==(Object other) =>
      other is RouteEntry && other.type == type && other.id == id;
  @override
  int get hashCode => Object.hash(type, id);
}

class FeedGroup {
  final String dayLabel;
  final List<Object> items; // SummaryCard | RecordEvent（按渲染顺序混排）
  const FeedGroup(this.dayLabel, this.items);
}

sealed class FeedListEntry {
  const FeedListEntry();
}

class FeedDayHeaderEntry extends FeedListEntry {
  const FeedDayHeaderEntry({
    required this.dayOffset,
    required this.dayLabel,
  });
  final int dayOffset;
  final String dayLabel;
}

class FeedItemEntry extends FeedListEntry {
  const FeedItemEntry({
    required this.item,
    required this.first,
    required this.last,
  });
  final Object item;
  final bool first;
  final bool last;
}

class _ObservablePhotoMap extends MapBase<String, List<EventPhoto>> {
  _ObservablePhotoMap(this._inner, this._onMutate);

  final Map<String, List<EventPhoto>> _inner;
  final VoidCallback _onMutate;

  @override
  List<EventPhoto>? operator [](Object? key) => _inner[key];

  @override
  void operator []=(String key, List<EventPhoto> value) {
    _inner[key] = value;
    _onMutate();
  }

  @override
  void clear() {
    if (_inner.isEmpty) return;
    _inner.clear();
    _onMutate();
  }

  @override
  Iterable<String> get keys => _inner.keys;

  @override
  List<EventPhoto>? remove(Object? key) {
    final hadKey = _inner.containsKey(key);
    final removed = _inner.remove(key);
    if (hadKey) _onMutate();
    return removed;
  }
}

/// 生成过程的展示常量：仅用于文案与估算，不驱动真实工作。
abstract final class GenConst {
  /// 粗略估算：每条记录的转写+整理按 8 秒算，用于"预计还需"的提示。
  static const secondsPerSource = 8;
  static const minEstimateSeconds = 8;
}

class _SpeakerNamingUndoSnapshot {
  const _SpeakerNamingUndoSnapshot({
    required this.previousAliases,
    required this.previousTurnOverrides,
    required this.previousVoiceprintJson,
    required this.retroSyncedEventCount,
  });

  final Map<String, String> previousAliases;
  final Map<String, String> previousTurnOverrides;
  final Map<String, dynamic> previousVoiceprintJson;
  final int retroSyncedEventCount;
}

class AppStore extends ChangeNotifier {
  AppStore({
    List<RecordEvent>? events,
    RecordingSyncService? recordings,
    SummaryGenerator? generator,
    RecordingStatusController? status,
    JsonStore? jsonStore,
    SummaryCheckpointStore? summaryCheckpoints,
    bool loadPersistedState = true,
  }) : _events = events ?? const [],
       _seedOverride = events,
       _recordings = recordings,
       _generator = generator,
       _status = status,
       _json = jsonStore,
       _summaryCheckpoints = summaryCheckpoints,
       _loadPersisted = loadPersistedState {
    _eventPhotos = _ObservablePhotoMap({}, _onPhotoMapMutated);
    voiceprintStore.addListener(_onVoiceprintChanged);
  }

  static const int _isolateProjectionThreshold = 24;

  int _dataVersion = 0;
  int _photoVersion = 0;
  int _aliasVersion = 0;
  int _feedVersion = 0;

  _SpeakerNamingUndoSnapshot? _lastNamingUndo;
  final Set<String> _observedChannelKeys = {};
  final Set<String> _autoEnrolledSessionSlots = {};
  final Set<String> _deletedEventIds = {};

  int get lastRetroSyncedEventCount =>
      _lastNamingUndo?.retroSyncedEventCount ?? 0;

  bool get canUndoLastSpeakerNaming => _lastNamingUndo != null;

  int get dataRevision => _dataVersion + _photoVersion + _aliasVersion;

  Map<String, RecordEvent>? _eventByIdCache;
  final Map<String, List<EventPhoto>> _activePhotosCache = {};
  final Map<String, int> _summaryPhotoCountCache = {};
  (int, int, int, FeedFilter, int, int)? _cachedFeedKey;
  List<FeedGroup>? _cachedFeedGroups;
  List<FeedListEntry>? _cachedFeedEntries;

  void _invalidateFeedCache() {
    _feedVersion++;
    _cachedFeedKey = null;
    _cachedFeedGroups = null;
    _cachedFeedEntries = null;
  }

  void _onEventsChanged() {
    _dataVersion++;
    _eventByIdCache = null;
    _activePhotosCache.clear();
    _summaryPhotoCountCache.clear();
    _invalidateFeedCache();
  }

  void _onSegmentViewsChanged() {
    _dataVersion++;
    _eventByIdCache = null;
    _activePhotosCache.clear();
    _summaryPhotoCountCache.clear();
    _invalidateFeedCache();
  }

  void _onSummariesChanged() {
    _dataVersion++;
    _summaryPhotoCountCache.clear();
    _invalidateFeedCache();
  }

  void _onPhotoMapMutated() {
    _photoVersion++;
    _activePhotosCache.clear();
    _summaryPhotoCountCache.clear();
    _invalidateFeedCache();
  }

  void _onAliasesMutated() {
    _aliasVersion++;
  }

  void _onVoiceprintChanged() {
    if (_disposed || _restoringState) return;
    _onAliasesMutated();
    _persist();
    notifyListeners();
  }

  /// 录音数据（真实设备同步进来的记录）。
  List<RecordEvent> _events;
  List<RecordEvent> get events => _events;
  set events(List<RecordEvent> value) {
    _events = value;
    _onEventsChanged();
  }

  /// 测试注入的固定数据集（非 null 时不做网络/设备加载）。
  final List<RecordEvent>? _seedOverride;

  RecordingSyncService? _recordings;
  RecordingPipeline? _pipeline;
  RecordingStore? _recordingStore;
  TopicSegmentationStore? _topicStore;
  RecordingStatusController? _status;
  SummaryGenerator? _generator;
  JsonStore? _json;
  SummaryCheckpointStore? _summaryCheckpoints;
  final bool _loadPersisted;
  // 设备重连、模型就绪和鉴权回调都可能早于 init 完成。
  bool _historyLoaded = false;
  static const _invalidHistoryKey = 'route_unreadable';

  /// 本地录音文件（含未完成/失败的，供空态与处理状态使用）。
  List<RecordingFile> recordingFiles = const [];

  List<RecordingTake> get recordingTakes => RecordingTake.group(
    recordingFiles,
    excluded: {..._deletedEventIds, ..._reconciliation.hiddenSegmentIds},
  );

  /// 滚动语义清洗是否正在手动全量重洗。
  bool isRecleaning = false;
  String recleanStatus = '';
  bool _rollingCleanInFlight = false;
  TaskScheduler? taskScheduler;

  void attachTaskScheduler(TaskScheduler scheduler) {
    taskScheduler = scheduler;
    notifyListeners();
  }

  bool isReplaying = false;
  String replayStatus = '';

  /// 分段详情视图：Timeline 与详情页共用同一份 turns/utterances。
  Map<String, SegmentView> _segmentViews = const {};
  Map<String, SegmentView> get segmentViews => _segmentViews;
  set segmentViews(Map<String, SegmentView> value) {
    _segmentViews = value;
    _onSegmentViewsChanged();
  }

  /// 连续无语音切片合并后，被折叠子分段 ID → 锚点分段 ID 映射。
  Map<String, String> _mergedIdRedirectsStore = const {};
  Map<String, String> get _mergedIdRedirects => _mergedIdRedirectsStore;
  set _mergedIdRedirects(Map<String, String> value) {
    _mergedIdRedirectsStore = value;
    _onSegmentViewsChanged();
  }

  /// 多路冗余录音比对合并与分叉决策状态。
  MultiTrackReconciliationState _reconciliation =
      const MultiTrackReconciliationState();

  MultiTrackReconciliationState get multiTrackReconciliation => _reconciliation;

  static bool _canPairAsFork(RecordEvent a, RecordEvent b) {
    if (a.id == b.id) return false;
    final laneA = (a.sourceLane ?? '').trim().toLowerCase();
    final laneB = (b.sourceLane ?? '').trim().toLowerCase();
    // 仅允许不同采集通路（ble / watch / phone）且非同一设备的记录配对为双路并发卡
    if (laneA.isEmpty || laneB.isEmpty || laneA == laneB) return false;
    final devA = (a.sourceDeviceLabel ?? '').trim();
    final devB = (b.sourceDeviceLabel ?? '').trim();
    if (devA.isNotEmpty && devB.isNotEmpty && devA == devB) return false;
    return true;
  }

  /// 若某条记录处于双路并行语义分叉对中，返回其对侧兄弟事件；否则为 null。
  RecordEvent? siblingForkEventFor(String eventId) {
    final ev = eventByIdOrNull(eventId);
    final fk = ev?.forkGroupId;
    if (ev == null || fk == null || fk.isEmpty) return null;
    for (final other in events) {
      if (other.id != eventId &&
          other.forkGroupId == fk &&
          _canPairAsFork(ev, other)) {
        return other;
      }
    }
    return null;
  }

  /// 蓝牙设备重连恢复后触发：先冲刷当前手表/手机兜底切片并等转写落盘，
  /// 再从蓝牙设备拉回离线文件（若当前未在实时流录音），最后执行多路文本比对合并与分叉刷新。
  Future<void> syncAfterBleReconnect({
    Future<bool> Function()? flushWatch,
    Future<bool> Function()? flushPhone,
    bool pullBleFiles = true,
  }) async {
    if (_disposed) return;
    final pipeline = _pipeline;
    if (pipeline == null) return;
    var touchedSyncBanner = false;
    String? retryError;
    try {
      if (flushWatch != null) {
        await flushWatch();
      }
      if (flushPhone != null) {
        await flushPhone();
      }
      await Future<void>.value();
      await Future<void>.value();
      await _liveIngestTail;
      if (pullBleFiles && !pipeline.isBusy && _deviceReady) {
        touchedSyncBanner = true;
        syncError = null;
        if (!_isActivelyRecording) {
          _status?.startSync(detail: '正在读取录音卡文件列表…');
        }
        if (!_disposed) notifyListeners();
        final localReport = await pipeline.transcribeLocalPendingOnly(
          onProgress: _onPipelineProgress,
        );
        final report = await pipeline.sync(
          onProgress: _onPipelineProgress,
          onFileReady: (_) async {
            if (!_disposed) await refreshFromStore();
          },
        );
        retryError = _recordingSyncError(localReport, report);
      }
      await pipeline.reconcileMultiTrack();
      await refreshFromStore();
      unawaited(evaluateTopicSegmentationAndRefresh());
    } on Object catch (e) {
      retryError = '同步失败：$e';
      debugPrint('[store] syncAfterBleReconnect failed: $e');
    } finally {
      if (touchedSyncBanner) {
        syncError = retryError;
        syncStage = null;
        syncProgress = 0;
        syncText = '';
      }
      if (!_isActivelyRecording) {
        if (touchedSyncBanner && retryError != null) {
          _status?.onError(retryError);
        } else {
          _status?.updateQueue(remaining: 0, active: false);
        }
      }
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  /// 按记录 ID 存储的关联照片（含点一机 V1 硬件抓拍与系统相册对齐导入，及排除状态）。
  late _ObservablePhotoMap _eventPhotos;
  Map<String, List<EventPhoto>> get eventPhotos => _eventPhotos;
  set eventPhotos(Map<String, List<EventPhoto>> value) {
    _eventPhotos = _ObservablePhotoMap(
      Map<String, List<EventPhoto>>.of(value),
      _onPhotoMapMutated,
    );
    _onPhotoMapMutated();
  }

  /// 用户确认后的说话人姓名/称呼映射（key 为 `session:<session>:<slot>` 或 `event:<id>:<slot>`）。
  Map<String, String> _speakerAliases = {};

  /// 按具体发言 turn 覆盖的说话人称呼（key 为 `turn:<eventId>:<turnIdx>`）。
  Map<String, String> _turnSpeakerOverrides = {};

  /// 声纹人物库与 5 常用自动识别槽位（第 1 槽位固定为「我的声音」）。
  final VoiceprintLibraryStore voiceprintStore = VoiceprintLibraryStore();
  bool _restoringState = false;

  /// 系统相册访问服务（可在测试中注入假实现）。
  PhotoLibraryService photoLibrary = const PhotoLibraryService();

  /// 媒体备份协调器（系统相册写入 + 本机「文件」转录文本导出 + iCloud 云盘同步）。
  MediaBackupService? mediaBackup;

  /// 是否允许自动关联照片（由 AgentConfigStore.photoLinkEnabled 注入；未注入时默认开启）。
  bool Function()? photoSyncEnabled;

  /// 是否允许硬件相机媒体备份（存入系统相册或 iCloud）。
  bool Function()? hardwareMediaBackupEnabled;

  /// 当前设备网关（用于自动拉取点一机 V1 硬件抓拍照片/视频）。
  CardGateway? Function()? deviceGateway;

  bool get _isPhotoSyncEnabled => photoSyncEnabled?.call() ?? true;
  bool get _isHardwareMediaBackupEnabled =>
      hardwareMediaBackupEnabled?.call() ?? (mediaBackup != null);
  Future<void> _recordingBackupChain = Future<void>.value();
  bool _disposed = false;
  bool _photoSyncRunning = false;
  bool _photoSyncQueued = false;
  bool _photoSyncQueuedFull = false;
  bool _hardwareCameraSyncRunning = false;
  bool _hardwareCameraSyncPending = false;

  /// 是否正在同步点一机 V1 硬件相机照片/视频（供蓝牙看门狗顺延心跳，避免占队误判掉线）。
  bool get isHardwareCameraSyncBusy => _hardwareCameraSyncRunning;

  bool loading = false;
  String? loadError;
  SyncStage? syncStage;
  double syncProgress = 0;
  String syncText = '';
  String? syncError;
  void Function(String error)? onSyncFailureDiagnostic;

  RootTab rootTab = RootTab.timeline;
  FeedFilter filter = FeedFilter.all;
  bool tabsLocked = false; // 勾选模式：仅「记录」可用

  bool selMode = false;
  final Set<String> selIds = {};
  String? selAnchorId;
  final List<String> _selAnchorHistory = [];
  String? activeQuickRange; // 'today' | 'week' | 'month' | null
  SummaryCard? pend; // 勾选模式挂起的 Action Card
  List<SummaryCard> _summaries = [];
  List<SummaryCard> get summaries => _summaries;
  set summaries(List<SummaryCard> value) {
    _summaries = value;
    _onSummariesChanged();
  }
  String? openCardId; // 展开态卡片（互斥）

  /// 正式版默认开启延迟批量转写：录音期间切片静默存盘，到达周期或查看/下拉/停录时统一转写并归拢。
  bool deferredBatchTranscription = false;

  /// 录音过程中只录不转（仅保存本地音频与波形；语音输入法按时间戳单独触发，普通录音停录后再转写）。
  bool pauseTranscriptionWhileRecording = true;
  int transcribeCycleMinutes = 15;
  bool _showTrivialClusters = false;

  /// 是否在时间轴展示「无意义碎碎念」折叠胶囊（默认关闭，即默认隐藏）。
  bool get showTrivialClusters => _showTrivialClusters;

  void setShowTrivialClusters(bool value) {
    if (_showTrivialClusters == value) return;
    // 这个偏好由 AgentConfigStore 持久化。冷启动时它比历史先加载，
    // 此时写 route 会用空快照覆盖总结、照片、声纹与删除标记。
    _showTrivialClusters = value;
    _invalidateFeedCache();
    notifyListeners();
  }

  /// 当前被识别为「无意义碎碎念」且未被删除的片段数量。
  int get hiddenTrivialCount => trivialCountForDay();

  int trivialCountForDay({int? dayOffset}) {
    var count = 0;
    for (final e in _events) {
      if (_deletedEventIds.contains(e.id)) continue;
      if (dayOffset != null && e.dayOffset != dayOffset) continue;
      if (RecordValueClassifier.isLowValueForTimeline(
        e,
        hasActivePhotos: activePhotosForEvent(e).isNotEmpty,
      )) {
        count++;
      }
    }
    return count;
  }
  bool _forceImmediateLiveIngest = false;
  bool _isAppBackgrounded = false;
  bool _batchTranscribeInFlight = false;
  DateTime? _lastAutoResumeTranscribeAt;

  bool get isAppBackgrounded => _isAppBackgrounded;

  void setAppBackgrounded(bool value) {
    _isAppBackgrounded = value;
  }

  /// 后台/内存紧张时释放可重建的派生缓存（Timeline 分组视图与照片统计缓存）。
  void trimMemoryCache() {
    _eventByIdCache = null;
    _activePhotosCache.clear();
    _summaryPhotoCountCache.clear();
    _cachedFeedKey = null;
    _cachedFeedGroups = null;
    _cachedFeedEntries = null;
  }

  List<RouteEntry> subStack = []; // 路由栈：总结↔记录互跳统一历史栈
  String? activeAgentAppId; // 时间轴顶部独立挂载的 Agent-App Tab ID
  bool _manualDaySelection = false;
  ({String id, String tab})? _dayTab;
  DayEvidence? _pendingEvidence;
  DayInput? _activeDayInput;
  _DayPreview? _dayPreview;
  ({String digest, String? error})? _dayAttempt;
  void _notifyDayChanged() => notifyListeners();
  String? _pendingDetailSeekEventId;
  int? _pendingDetailSeekSec;

  /// 生成计时（真实墙钟，用于"已生成 N 秒"；同时结合 500ms ticker 兼容测试 FakeAsync）
  Stopwatch? _genWatch;
  Timer? _genTicker;
  int _genTickHalfSeconds = 0;
  double _genProgress = 0;
  String _genStep = '';
  int _genEpoch = 0;
  final Set<String> _cancelledSummaryIds = {};
  final Set<String> _pausedSummaryIds = {};
  LocalLlmRoutingOverride summaryRoutingOverride = LocalLlmRoutingOverride.auto;

  SummaryCheckpointStore? _checkpointStoreFor() {
    if (_summaryCheckpoints != null) return _summaryCheckpoints;
    if (_json != null) {
      return _summaryCheckpoints = SummaryCheckpointStore(jsonStore: _json);
    }
    if (_loadPersisted) {
      return _summaryCheckpoints = SummaryCheckpointStore();
    }
    return null;
  }

  /// 详情页合并气泡上下文：当用户对多句合并后的单气泡取消勾选「同改其余」时，整段气泡的所有句下标同步改名，不拆裂气泡。
  ({String eventId, int firstTurnIndex, List<int> turnIndices})?
  _pendingMergedBubbleTurns;

  /// 串行化异步会话持久化，防止高频连续调用乱序落盘覆盖最新状态。
  Future<void> _persistChain = Future<void>.value();
  Future<void> get pendingPersist => _persistChain;

  static const pageLabels = {
    'sum': '总结',
    'detail': '记录',
    'take': '录音',
    'unc': '未归类图片',
    'setsub': 'Setting',
  };

  static String settingSubBackLabel(String subId) => switch (subId) {
    'advanced' => '高级设置',
    'membership' => '会员与订阅',
    'proapps' => '专业应用管理',
    'extapi' || 'extnotes' || 'extrecorders' => '第三方 API 接入',
    'exthw' => '第三方硬件 SDK',
    'icloud' => 'iCloud 同步与本机文件',
    _ => 'Setting',
  };

  void attachServices({
    required RecordingSyncService recordings,
    required SummaryGenerator generator,
  }) {
    _recordings = recordings;
    _generator = generator;
  }

  /// 正式版装配：本地转写/润色/分段流水线 + v2 存储。
  ///
  /// 与 [attachServices] 二选一：旧链路（云端整文件 ASR）保留给旧测试；
  /// 有 pipeline 时优先走新链路。
  void attachPipeline({
    required RecordingPipeline pipeline,
    required RecordingStore store,
    required SummaryGenerator generator,
    RecordingStatusController? status,
  }) {
    _pipeline = pipeline;
    _recordingStore = store;
    _topicStore = pipeline.topicStore;
    _generator = generator;
    _status = status;
  }

  @visibleForTesting
  void bindRecordingStoreForTest(RecordingStore store) {
    _recordingStore = store;
  }

  TopicSegmentationStore? _topicStoreFor() {
    if (_topicStore != null) return _topicStore;
    final p = _pipeline;
    if (p != null) return _topicStore = p.topicStore;
    final rs = _recordingStore;
    if (rs != null) {
      return _topicStore = TopicSegmentationStore(resolveRoot: rs.root);
    }
    return null;
  }

  SegmentView? segmentViewFor(String segmentId) => segmentViews[segmentId];

  bool get hasPipeline => _pipeline != null;

  int _liveSlicesInFlight = 0;
  int _liveSlicesSavedThisRun = 0;
  String? _lastLiveFile;
  // 只有尾片入库成功后才展示“已保存”，首片写完时录音可能仍在继续。
  String? _lastCompletedFile;
  String? get lastCompletedFile => _lastCompletedFile;
  String? liveSaveError;
  int _liveRun = 0;
  ({bool polish, bool summary})? _liveOutput;
  Future<void> _liveIngestTail = Future<void>.value();
  ({String? sessionId, RecordingSourceLane? lane})? _pendingExplicitSessionStop;

  /// 本机已落盘但尚未完成转写的待处理录音文件。
  List<RecordingFile> get pendingLocalAudioFiles => [
    for (final f in recordingFiles)
      if (f.stage != RecordingStage.ready &&
          f.stage != RecordingStage.failed &&
          ((f.wavPath != null &&
                  f.wavPath!.isNotEmpty &&
                  File(f.wavPath!).existsSync()) ||
              (f.apmPath.isNotEmpty && File(f.apmPath).existsSync())))
        f,
  ];

  int get pendingLocalAudioCount => pendingLocalAudioFiles.length;

  /// 是否存在上次中断/失败但本地音频仍在磁盘上的录音，可供用户手动触发重转。
  bool get hasRetryableFailedLocalAudio => recordingFiles.any(
    (f) =>
        f.stage == RecordingStage.failed &&
        ((f.wavPath != null &&
                f.wavPath!.isNotEmpty &&
                File(f.wavPath!).existsSync()) ||
            (f.apmPath.isNotEmpty && File(f.apmPath).existsSync())),
  );

  int get pendingLocalAudioDurationMs => pendingLocalAudioFiles.fold<int>(
    0,
    (sum, f) => sum + (f.durationMs > 0 ? f.durationMs : 60 * 1000),
  );

  /// 新一轮实时录音开始时重置本轮切片计数。
  void onLiveRecordingStarted() {
    _liveRun++;
    _lastLiveFile = null;
    _lastCompletedFile = null;
    liveSaveError = null;
    _liveOutput = _pipeline?.outputPreferences;
    _liveSlicesSavedThisRun = 0;
    _pendingExplicitSessionStop = null;
  }

  /// 记录用户明确发出停录命令的会话边界，待尾部切片落盘后写入 `explicitSessionEnd`。
  Future<void> noteExplicitRecordingStopped({
    String? sessionId,
    RecordingSourceLane? lane,
  }) async {
    _pendingExplicitSessionStop = (sessionId: sessionId, lane: lane);
    final pipeline = _pipeline;
    if (pipeline == null || _disposed) return;
    await _liveIngestTail;
    if (_disposed) return;
    if (_liveSlicesInFlight == 0) {
      final marked = await pipeline.markSessionExplicitlyEnded(
        sessionId: sessionId,
        lane: lane,
      );
      if (marked && !_disposed) {
        await refreshFromStore();
      }
    }
  }

  /// 录音进行中（或刚停录尾片）收到一份实时流切片：
  /// - 延迟批量模式（正式版）：静默存盘不立刻跑 ASR，积满周期或查看/停录时统一批量转写并归拢；
  /// - 即刻模式（手动下拉冲刷或旧测试）：立即本地 ASR 落库并刷新 Timeline。
  Future<RecordingFile?> ingestLiveSlice(LiveAudioSlice slice) {
    final pipeline = _pipeline;
    if (pipeline == null) return Future<RecordingFile?>.value(null);

    final atStart = _liveOutput;
    final run = _liveRun;
    void savedFile(RecordingFile file) {
      if (run != _liveRun) return;
      _lastLiveFile = file.deviceName;
      _liveSlicesSavedThisRun++;
    }

    final deferNow =
        _isAppBackgrounded ||
        (pauseTranscriptionWhileRecording &&
            _isActivelyRecording &&
            !_forceImmediateLiveIngest) ||
        (deferredBatchTranscription && !_forceImmediateLiveIngest);
    _liveSlicesInFlight++;
    if (!deferNow) {
      if (_status?.isRecording == true) {
        _status?.setRecordingDetail('第 ${slice.sliceIndex + 1} 片正在本地转写…');
      } else {
        _status?.startSync(detail: '正在本地转写最后一段…');
      }
    }

    final completer = Completer<RecordingFile?>();
    _liveIngestTail = _liveIngestTail.then((_) async {
      try {
        if (deferNow) {
          final saved = await pipeline.storeLiveSlicePending(
            slice,
            atStart: atStart,
          );
          if (_recordingStore != null) {
            recordingFiles = await _recordingStore!.loadAll(refresh: true);
          }
          savedFile(saved);
          notifyListeners();
          final cachedMins = math.max(
            1,
            (pendingLocalAudioDurationMs / 60000).round(),
          );
          if (_status?.isRecording == true) {
            _status?.setRecordingDetail(
              '已存 $pendingLocalAudioCount 段（约 $cachedMins 分钟）',
            );
          }
          if (!_isAppBackgrounded &&
              !(pauseTranscriptionWhileRecording && _isActivelyRecording) &&
              pendingLocalAudioDurationMs >=
                  transcribeCycleMinutes * 60 * 1000) {
            unawaited(transcribeAndOrganizePending(reason: 'cycle'));
          }
          completer.complete(saved);
        } else {
          final saved = await pipeline.ingestLiveSlice(slice, atStart: atStart);
          await pipeline.reconcileMultiTrack();
          await refreshFromStore();
          await syncPhotosAutomatically(recentOnly: true, targetFile: saved);
          savedFile(saved);
          notifyListeners();
          unawaited(_maybeTriggerScheduledRollingClean());
          completer.complete(saved);
        }
      } on Object catch (e, st) {
        if (run == _liveRun) {
          liveSaveError = '本次录音未能完整处理，请检查手机剩余空间后重试。';
          if (!_disposed) notifyListeners();
        }
        debugPrint('[store] 实时切片处理失败：$e');
        if (!completer.isCompleted) completer.completeError(e, st);
      } finally {
        _liveSlicesInFlight = (_liveSlicesInFlight - 1).clamp(0, 1 << 20);
        if (_status?.isRecording == true) {
          if (deferNow && pendingLocalAudioCount > 0) {
            final cachedMins = math.max(
              1,
              (pendingLocalAudioDurationMs / 60000).round(),
            );
            _status?.setRecordingDetail(
              '已存 $pendingLocalAudioCount 段（约 $cachedMins 分钟）',
            );
          } else if (!deferNow) {
            _status?.setRecordingDetail(
              _liveSlicesInFlight > 0
                  ? '剩余 $_liveSlicesInFlight 片待转写'
                  : '已存 $_liveSlicesSavedThisRun 片',
            );
          }
        } else if (_liveSlicesInFlight == 0 && !_batchTranscribeInFlight) {
          _status?.stopRecording();
        }
      }
    });
    return completer.future;
  }

  /// 批量转写本机所有已缓存的未转写音频，并执行语义归拢整理。
  Future<({int transcribed, int failed, String? error})>
  transcribeAndOrganizePending({
    String reason = 'manual',
    bool sessionJustEnded = false,
  }) async {
    final pipeline = _pipeline;
    if (_disposed || pipeline == null) {
      return (transcribed: 0, failed: 0, error: null);
    }
    if (_isAppBackgrounded && reason != 'manual') {
      return (transcribed: 0, failed: 0, error: null);
    }
    if (pauseTranscriptionWhileRecording &&
        _isActivelyRecording &&
        reason != 'manual' &&
        reason != 'pull-refresh' &&
        reason != 'session-ended') {
      return (transcribed: 0, failed: 0, error: null);
    }
    if (reason == 'view-resume' || reason == 'tab-view') {
      final last = _lastAutoResumeTranscribeAt;
      if (last != null &&
          DateTime.now().difference(last) < const Duration(seconds: 4)) {
        return (transcribed: 0, failed: 0, error: null);
      }
      _lastAutoResumeTranscribeAt = DateTime.now();
    }
    if (_batchTranscribeInFlight) {
      return (transcribed: 0, failed: 0, error: null);
    }
    if (_recordingStore != null) {
      recordingFiles = await _recordingStore!.loadAll(refresh: true);
    }
    final allowRetryFailed = reason == 'manual' || reason == 'pull-refresh';
    if (pendingLocalAudioCount == 0 &&
        !(allowRetryFailed && hasRetryableFailedLocalAudio) &&
        !sessionJustEnded) {
      return (transcribed: 0, failed: 0, error: null);
    }

    _batchTranscribeInFlight = true;
    syncError = null;
    syncStage = SyncStage.listing;
    syncProgress = 0.05;
    syncText = '正在批量转写本地录音…';
    if (!_isActivelyRecording) {
      _status?.startSync(detail: syncText, progress: syncProgress);
    } else {
      _status?.setRecordingDetail('正在批量转写已缓存录音…');
    }
    notifyListeners();

    try {
      final report = await pipeline.transcribeLocalPendingOnly(
        onProgress: _onPipelineProgress,
      );
      await pipeline.reconcileMultiTrack();
      await refreshFromStore();
      unawaited(syncPhotosAutomatically(recentOnly: false));

      final scheduler = taskScheduler;
      if (scheduler != null) {
        await scheduler.runNow(
          CleaningTaskIds.short,
          reason: sessionJustEnded ? 'session-ended' : reason,
        );
      } else {
        await evaluateTopicSegmentationAndRefresh(
          sessionJustEnded: sessionJustEnded,
        );
      }
      await refreshFromStore();
      if (report.failed > 0) {
        syncError = '${report.failed} 条本机语音转写失败：${report.failures.first}';
      }
      return (transcribed: report.ready, failed: report.failed, error: syncError);
    } on Object catch (e) {
      syncError = '批量转写失败：$e';
      return (transcribed: 0, failed: 1, error: syncError);
    } finally {
      _batchTranscribeInFlight = false;
      syncStage = null;
      syncProgress = 0;
      syncText = '';
      if (!_isActivelyRecording) {
        final err = syncError;
        if (err != null) {
          _status?.onError(err);
        } else {
          _status?.updateQueue(remaining: 0, active: false);
        }
      } else if (pendingLocalAudioCount > 0) {
        final cachedMins = math.max(
          1,
          (pendingLocalAudioDurationMs / 60000).round(),
        );
        _status?.setRecordingDetail(
          '已存 $pendingLocalAudioCount 段（约 $cachedMins 分钟）',
        );
      } else {
        _status?.setRecordingDetail(null);
      }
      notifyListeners();
    }
  }

  /// 停止录音后等待本轮尾部实时切片落库，并立即批量转写与归拢整理。
  Future<int> finishLiveRecording() async {
    final run = _liveRun;
    await Future<void>.value();
    await Future<void>.value();
    await _liveIngestTail;
    if (_disposed || run != _liveRun) return 0;
    if (!_isActivelyRecording) _liveOutput = null;
    if (_lastLiveFile != null && liveSaveError == null) {
      _lastCompletedFile = _lastLiveFile;
      notifyListeners();
    }
    final pendingStop = _pendingExplicitSessionStop;
    _pendingExplicitSessionStop = null;
    if (pendingStop != null && _pipeline != null && !_disposed) {
      await _pipeline!.markSessionExplicitlyEnded(
        sessionId: pendingStop.sessionId,
        lane: pendingStop.lane,
      );
    }
    await syncPhotosAutomatically(recentOnly: false);
    if ((deferredBatchTranscription || pauseTranscriptionWhileRecording) &&
        pendingLocalAudioCount > 0) {
      await transcribeAndOrganizePending(
        reason: 'session-ended',
        sessionJustEnded: true,
      );
    } else {
      if (_status?.isRecording != true && _liveSlicesInFlight == 0) {
        _status?.stopRecording();
      }
      final scheduler = taskScheduler;
      if (scheduler != null) {
        unawaited(
          scheduler.runNow(CleaningTaskIds.short, reason: 'session-ended'),
        );
      } else {
        unawaited(evaluateTopicSegmentationAndRefresh(sessionJustEnded: true));
      }
    }
    return _liveSlicesSavedThisRun;
  }

  Future<void> _maybeTriggerScheduledRollingClean() async {
    if (_disposed || _rollingCleanInFlight || isReplaying) return;
    final p = _pipeline;
    if (p == null) return;
    final scheduler = taskScheduler;
    try {
      final ready = await p.hasReadyRollingCleanTrigger();
      if (!ready || _disposed) return;
      if (scheduler != null) {
        await scheduler.runNow(CleaningTaskIds.short, reason: 'audio-ready');
        return;
      }
      await evaluateTopicSegmentationAndRefresh();
    } on Object catch (e) {
      debugPrint('[store] 周期清洗门槛检查失败：$e');
    }
  }

  /// 检查是否有连续说话簇到达清洗周期、`>= 1 分钟` 空白或刚结束录音，异步执行滚动语意+声纹联合清洗分段并刷新时间轴。
  Future<({int batches, int runs, Object? error, bool changed})>
  evaluateTopicSegmentationAndRefresh({
    bool sessionJustEnded = false,
    int? wallClockNowMs,
  }) async {
    const idle = (batches: 0, runs: 0, error: null, changed: false);
    if (_disposed || _rollingCleanInFlight) return idle;
    final p = _pipeline;
    if (p == null || !p.autoSummary) return idle;
    _rollingCleanInFlight = true;
    try {
      if (p.combinedCleaning && p.rollingCleaner != null) {
        final rolling = await p.runRollingClean(
          sessionJustEnded: sessionJustEnded,
          wallClockNowMs: wallClockNowMs,
        );
        final batches = rolling?.evaluatedBatches ?? 0;
        final runs = rolling?.evaluatedRuns ?? 0;
        if (!_disposed && rolling != null && (runs > 0 || batches > 0)) {
          await refreshFromStore();
          return (
            batches: batches,
            runs: runs,
            error: rolling.error,
            changed: true,
          );
        }
      }
      final res = await p.evaluateTopicSegmentation(
        sessionJustEnded: sessionJustEnded,
        wallClockNowMs: wallClockNowMs,
      );
      final changed = res != null && res.evaluatedCount > 0;
      if (!_disposed && changed) {
        await refreshFromStore();
      }
      return (
        batches: 0,
        runs: res?.evaluatedCount ?? 0,
        error: res?.error,
        changed: changed,
      );
    } on Object catch (e) {
      debugPrint('[store] 滚动语义分段检查失败：$e');
      return (batches: 0, runs: 0, error: e, changed: false);
    } finally {
      _rollingCleanInFlight = false;
    }
  }

  /// 清掉 AI 整理后，按模拟窗口重跑清洗与分段。不删原始音频和本地转写。
  Future<CleaningReplayResult?> replayCleaning({
    required int windowMinutes,
  }) async {
    final pipeline = _pipeline;
    final recordings = _recordingStore;
    if (pipeline == null || recordings == null) {
      replayStatus = '当前没有本地录音库，无法回放';
      notifyListeners();
      return null;
    }
    if (isReplaying) return null;
    isReplaying = true;
    _rollingCleanInFlight = true;
    replayStatus = '正在清掉上一轮 AI 整理…';
    notifyListeners();
    try {
      await taskScheduler?.discardOutputs(CleaningTaskIds.all);
      final result = await CleaningReplayService().run(
        store: recordings,
        topicStore: pipeline.topicStore,
        windowMinutes: windowMinutes,
        onProgress: (message) {
          replayStatus = message;
          notifyListeners();
        },
        cleanWindow: (visible, simNow, sessionEnded) async {
          var batches = 0;
          var cleaned = false;
          final cleaner = pipeline.rollingCleaner;
          if (cleaner != null && cleaner.isReady) {
            final rolling = await cleaner.run(
              visible,
              topicStore: pipeline.topicStore,
              wallClockNowMs: simNow,
              sessionJustEnded: sessionEnded,
            );
            batches += rolling.evaluatedBatches;
            cleaned = rolling.evaluatedRuns > 0 || rolling.evaluatedBatches > 0;
          }
          final agent = pipeline.topicAgent;
          if (!cleaned && agent != null && agent.isReady) {
            await agent.evaluateRuns(
              visible,
              store: pipeline.topicStore,
              wallClockNowMs: simNow,
              sessionJustEnded: sessionEnded,
            );
          }
          return batches;
        },
      );
      _rollingCleanInFlight = false;
      final scheduler = taskScheduler;
      if (scheduler != null) {
        replayStatus = '窗口回放完成，正在跑已启用的后续轮次…';
        notifyListeners();
        await scheduler.runNow(
          CleaningTaskIds.medium,
          reason: 'replay',
          onlyIfEnabled: true,
        );
        await scheduler.runNow(
          CleaningTaskIds.long,
          reason: 'replay',
          onlyIfEnabled: true,
        );
      }
      await refreshFromStore();
      replayStatus = result.summary;
      return result;
    } on Object catch (e) {
      replayStatus = '回放失败：$e';
      return null;
    } finally {
      _rollingCleanInFlight = false;
      isReplaying = false;
      notifyListeners();
    }
  }

  /// 列出本地录音库覆盖的自然日（倒序去重，过滤明显异常的未来 RTC 时间戳）。
  List<DateTime> availableLocalRecordingDays({int limit = 14}) {
    final now = DateTime.now();
    final maxYear = now.year + 1;
    final days = <String, DateTime>{};
    void addDate(DateTime dt) {
      if (dt.year < 2020 || dt.year > maxYear) return;
      final norm = DateTime(dt.year, dt.month, dt.day);
      final key =
          '${norm.year}-${norm.month.toString().padLeft(2, '0')}-${norm.day.toString().padLeft(2, '0')}';
      days.putIfAbsent(key, () => norm);
    }

    for (final v in segmentViews.values) {
      if (v.file.isExternalImported) continue;
      if (v.segment.startAtMs <= 0) continue;
      addDate(DateTime.fromMillisecondsSinceEpoch(v.segment.startAtMs).toLocal());
    }
    if (days.isEmpty) {
      final today = DateTime(now.year, now.month, now.day);
      for (final e in _events) {
        if (e.id.startsWith('getnote-') || e.id.startsWith('ext-')) continue;
        addDate(today.subtract(Duration(days: e.dayOffset)));
      }
    }
    final list = days.values.toList()..sort((a, b) => b.compareTo(a));
    if (list.length > limit) return list.sublist(0, limit);
    return list;
  }

  /// 仅重洗指定自然日的录音分段（不动其他日期的既有整理结果）。
  Future<int> recleanDay(
    DateTime day, {
    void Function(String status)? onProgress,
  }) async {
    final p = _pipeline;
    if (p == null) return 0;
    if (_rollingCleanInFlight) return 0;
    final dayLabel = '${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}';
    _rollingCleanInFlight = true;
    isRecleaning = true;
    recleanStatus = '正在清理 $dayLabel 的历史异常切片…';
    notifyListeners();
    try {
      void forward(String msg) {
        recleanStatus = msg;
        onProgress?.call(msg);
        notifyListeners();
      }

      final sanitized = await p.sanitizeLegacyDirtyRecordings();
      final res = await p.runRollingClean(
        targetDay: day,
        onProgress: forward,
      );
      await refreshFromStore();
      final runs = res?.evaluatedRuns ?? 0;
      if (res != null && res.error != null && runs == 0) {
        recleanStatus = '$dayLabel 清洗未完成（请检查登录与云端模型配置）：${res.error}';
      } else if (p.rollingCleaner?.isReady != true) {
        recleanStatus = '$dayLabel 已清理 $sanitized 条异常（云端模型未就绪，暂未执行语义重排）';
      } else if (runs == 0) {
        recleanStatus = '$dayLabel 未找到需要重洗的本地语音组';
      } else {
        recleanStatus = '已完成 $dayLabel 共 $runs 组录音清洗整理（其余日期保持不变）';
      }
      return runs;
    } on Object catch (e) {
      recleanStatus = '按日重洗失败：$e';
      return 0;
    } finally {
      _rollingCleanInFlight = false;
      isRecleaning = false;
      notifyListeners();
    }
  }

  /// 开发者设置手动触发：清理旧版垃圾标点/占位并按当前周期与重叠配置重洗本地全部有声记录。
  Future<int> recleanAllRecordings({
    void Function(String status)? onProgress,
  }) async {
    final p = _pipeline;
    if (p == null) return 0;
    if (_rollingCleanInFlight) return 0;
    _rollingCleanInFlight = true;
    isRecleaning = true;
    recleanStatus = '正在清理孤立标点与旧版占位…';
    notifyListeners();
    try {
      void forward(String msg) {
        recleanStatus = msg;
        onProgress?.call(msg);
        notifyListeners();
      }

      final sanitized = await p.sanitizeLegacyDirtyRecordings();
      final res = await p.runRollingClean(
        forceRecleanAll: true,
        onProgress: forward,
      );
      await refreshFromStore();
      final runs = res?.evaluatedRuns ?? 0;
      if (res != null && res.error != null && runs == 0) {
        recleanStatus = '部分清洗未完成（请检查登录与云端模型配置）：${res.error}';
      } else if (p.rollingCleaner?.isReady != true) {
        recleanStatus = '已清理 $sanitized 条本地记录（云端模型未就绪，暂未执行语义重排）';
      } else {
        recleanStatus = '已完成 $runs 组连续对话清洗整理（清理本地异常 $sanitized 条）';
      }
      return runs;
    } on Object catch (e) {
      recleanStatus = '重新清洗失败：$e';
      return 0;
    } finally {
      _rollingCleanInFlight = false;
      isRecleaning = false;
      notifyListeners();
    }
  }

  // ── 启动装载 ────────────────────────────────────────────
  /// 冷启动：恢复导航栈与历史总结卡，再拉本地录音清单。
  Future<void> init() async {
    if (_loadPersisted) {
      final store = await _jsonStore();
      final data = await store.read('route', invalidBackup: _invalidHistoryKey);
      String? supportPath;
      final photos = data?['photos'];
      if (photos is Map &&
          photos.values
              .whereType<List>()
              .expand((rows) => rows)
              .any(
                (photo) =>
                    photo is Map &&
                    photo['p'] is String &&
                    (photo['p'] as String).contains(
                      '/Library/Application Support/',
                    ),
              )) {
        try {
          supportPath = (await photoLibrary.photosDirectory()).parent.path;
        } on Object {
          // 照片目录暂不可用时仍需恢复其它历史，保留旧路径以便下次重试。
          debugPrint('[store] 暂无法定位本地照片目录');
        }
      }
      restoreState(data, appSupportPath: supportPath);
      _historyLoaded = true;
    }
    if (_pipeline != null) {
      try {
        await _recordingStore!.migrateFromV1(RecordingsManifest());
      } on Object catch (e) {
        debugPrint('[store] v1 迁移失败（不阻塞启动）：$e');
      }
      try {
        await _pipeline!.sanitizeLegacyDirtyRecordings();
      } on Object catch (e) {
        debugPrint('[store] 存量标点清洗失败（不阻塞启动）：$e');
      }
      await refreshFromStore();
      await _restorePendingSummaryCheckpoints();
      unawaited(syncPhotosAutomatically(recentOnly: false));
      return;
    }
    await refreshEvents();
    await _restorePendingSummaryCheckpoints();
    unawaited(syncPhotosAutomatically(recentOnly: false));
  }

  Future<void> _restorePendingSummaryCheckpoints() async {
    final cpStore = _checkpointStoreFor();
    if (cpStore == null) return;
    try {
      final all = await cpStore.loadAll();
      if (all.isEmpty) return;
      var changed = false;
      for (final cp in all.values) {
        final existing = summaryById(cp.summaryId);
        if (existing != null && existing.state == SummaryState.done) {
          await cpStore.remove(cp.summaryId);
          continue;
        }
        final resolvedSources = [
          for (final id in cp.srcIds)
            if (eventByIdOrNull(id) != null) eventByIdOrNull(id)!,
        ];
        if (resolvedSources.isEmpty) {
          await cpStore.remove(cp.summaryId);
          continue;
        }
        if (existing != null) {
          existing
            ..state = SummaryState.generating
            ..pausedForBackground = true
            ..streamPreview = cp.streamedText
            ..progress = (cp.progress * 100).clamp(0, 99)
            ..activeEngineLabel = cp.engineRoute;
          changed = true;
        } else {
          final card = SummaryCard(
            id: cp.summaryId,
            time: nowHM(),
            state: SummaryState.generating,
          )
            ..srcIds = cp.srcIds
            ..endAtMs = resolvedSources
                .map((e) => _windowForEvent(e).endMs)
                .reduce(math.max)
            ..rangeLabel = _formatSummaryRangeLabel(resolvedSources)
            ..progress = (cp.progress * 100).clamp(0, 99)
            ..streamPreview = cp.streamedText
            ..pausedForBackground = true
            ..activeEngineLabel = cp.engineRoute;
          summaries = [card, ...summaries];
          pend ??= card;
          changed = true;
        }
      }
      if (changed) {
        _invalidateFeedCache();
        notifyListeners();
      }
    } on Object catch (e) {
      debugPrint('[store] 恢复总结检查点失败：$e');
    }
  }

  Future<JsonStore> _jsonStore() async {
    final existing = _json;
    if (existing != null) return existing;
    final created = JsonStore(store: await PrefsStore.open());
    _json = created;
    return created;
  }

  /// 从 v2 存储读取录音并投影成分段（正式版路径）。
  Future<void> refreshFromStore() async {
    final store = _recordingStore;
    if (store == null) return;
    final showLoading = _events.isEmpty;
    if (showLoading) {
      loading = true;
      loadError = null;
      notifyListeners();
    } else {
      loadError = null;
    }
    try {
      final files = await store.loadAll(refresh: true);
      final topicState = await _topicStoreFor()?.load();
      var reconciliation = await _pipeline?.reconciliationStore.load();
      if (_pipeline != null &&
          reconciliation != null &&
          reconciliation.needsReconcile) {
        try {
          reconciliation = await _pipeline!.reconcileMultiTrack(files: files);
        } on Object {
          reconciliation = const MultiTrackReconciliationState();
        }
      }
      final projection = files.length >= _isolateProjectionThreshold
          ? await Isolate.run(
              () => SegmentProjection.build(
                files,
                topicState: topicState,
                reconciliation: reconciliation,
              ),
            )
          : SegmentProjection.build(
              files,
              topicState: topicState,
              reconciliation: reconciliation,
            );
      recordingFiles = files;
      _mergedIdRedirects = projection.mergedIdRedirects;
      if (_deletedEventIds.isEmpty) {
        events = projection.events;
        segmentViews = projection.views;
      } else {
        events = [
          for (final e in projection.events)
            if (!_deletedEventIds.contains(e.id)) e,
        ];
        segmentViews = {
          for (final entry in projection.views.entries)
            if (!_deletedEventIds.contains(entry.key)) entry.key: entry.value,
        };
      }
      _reconciliation = reconciliation ?? const MultiTrackReconciliationState();
      await reconcileVoiceprintsAndCluesForEvents(events, notify: false);
      _scheduleRecordingBackups(files);
    } on Object catch (e) {
      loadError = '读取本地录音失败：$e';
    }
    loading = false;
    notifyListeners();
  }

  void _scheduleRecordingBackups(List<RecordingFile> files) {
    final backup = mediaBackup;
    if (_disposed || backup == null || files.isEmpty) return;
    final snapshot = List<RecordingFile>.of(files);
    _recordingBackupChain = _recordingBackupChain.then((_) async {
      for (final file in snapshot) {
        if (_disposed) break;
        await backup.backupRecording(file);
      }
    });
  }

  static String _externalDeviceNameFromEventId(String id) {
    final rest = id.substring(4);
    final sep = rest.indexOf('-');
    if (sep <= 0) return '${RecordingFile.externalDevicePrefix}$rest';
    final provider = rest.substring(0, sep).toUpperCase();
    final itemId = rest.substring(sep + 1);
    return '${RecordingFile.externalDevicePrefix}${provider}_$itemId';
  }

  /// 已导入的外部平台（得到大脑、Notion、Plaud 等）记录去重键集合（形如 `GETNOTE_<id>` / `EXT_<PROVIDER>_<id>`）。
  ///
  /// 传入 [prefix] 时仅返回对应前缀的去重键，避免多源共存时混淆各源计数。
  Future<Set<String>> existingExternalDeviceNames({String? prefix}) async {
    bool matches(String name) => prefix == null || name.startsWith(prefix);
    final names = <String>{};
    for (final f in recordingFiles) {
      if (f.isExternalImported && matches(f.deviceName)) {
        names.add(f.deviceName);
      }
    }
    for (final e in events) {
      String? devName;
      if (e.id.startsWith('getnote-')) {
        devName = '${RecordingFile.getNoteDevicePrefix}${e.id.substring(8)}';
      } else if (e.id.startsWith('ext-')) {
        devName = _externalDeviceNameFromEventId(e.id);
      }
      if (devName != null && matches(devName)) {
        names.add(devName);
      }
    }
    final store = _recordingStore;
    if (store != null) {
      try {
        final files = await store.loadAll(refresh: true);
        for (final f in files) {
          if (f.isExternalImported && matches(f.deviceName)) {
            names.add(f.deviceName);
          }
        }
      } on Object catch (e) {
        debugPrint('[store] 读取外部导入去重清单失败：$e');
      }
    }
    return names;
  }

  /// 写入并投影外部平台导入记录，按 `deviceName` 幂等去重；返回本次新加入（或更新）并落盘的条目数。
  Future<int> ingestExternalRecordings(List<RecordingFile> files) async {
    if (_disposed || files.isEmpty) return 0;
    final store = _recordingStore;
    if (store != null) {
      for (final file in files) {
        await store.save(file);
      }
      await refreshFromStore();
      return files.length;
    }

    final mergedByDevice = <String, RecordingFile>{
      for (final existing in recordingFiles) existing.deviceName: existing,
      for (final incoming in files) incoming.deviceName: incoming,
    };
    recordingFiles = mergedByDevice.values.toList()
      ..sort((a, b) => b.startAtMs.compareTo(a.startAtMs));

    final projection = SegmentProjection.build(files);
    final nextViews = <String, SegmentView>{
      ...segmentViews,
      ...projection.views,
    };
    final eventsById = <String, RecordEvent>{
      for (final e in events) e.id: e,
      for (final e in projection.events) e.id: e,
    };
    final sortedEvents = eventsById.values.toList()
      ..sort((a, b) {
        if (a.dayOffset != b.dayOffset) {
          return a.dayOffset.compareTo(b.dayOffset);
        }
        final cmpMin = _minutesOfDay(b.time).compareTo(_minutesOfDay(a.time));
        if (cmpMin != 0) return cmpMin;
        final aMs = nextViews[a.id]?.segment.startAtMs ?? 0;
        final bMs = nextViews[b.id]?.segment.startAtMs ?? 0;
        return bMs.compareTo(aMs);
      });
    events = sortedEvents;
    segmentViews = nextViews;
    notifyListeners();
    return files.length;
  }

  /// 跨自然日恢复前台时刷新日期归组（防止昨天的记录在午夜后仍显示为「今天」）。
  Future<void> onCalendarDayRollover({int daysElapsed = 1}) async {
    if (_disposed || daysElapsed <= 0) return;
    if (_recordingStore != null) {
      await refreshFromStore();
      return;
    }
    if (events.isEmpty) return;
    events = [
      for (final e in events)
        RecordEvent(
          id: e.id,
          dayOffset: e.dayOffset + daysElapsed,
          title: e.title,
          brief: e.brief,
          longText: e.longText,
          time: e.time,
          dur: e.dur,
          speakers: e.speakers,
          mark: e.mark,
          srcMap: e.srcMap,
          dialog: e.dialog,
          raw: e.raw,
          live: e.live,
          note: e.note,
          photos: e.photos,
          mergedSliceCount: e.mergedSliceCount,
          sourceLane: e.sourceLane,
          sourceDeviceLabel: e.sourceDeviceLabel,
          forkGroupId: e.forkGroupId,
        ),
    ];
    notifyListeners();
  }

  /// 原始音频被用户确认清理后，同步清空同源 `RecordingFile` 的 `wavPath`，防止共享同一录音文件的兄弟话题分段残留陈旧可播状态。
  Future<void> markRawAudioDeleted({
    String? fileId,
    String? deviceName,
    String? wavPath,
  }) async {
    var updated = false;
    final matchedFiles = <RecordingFile>[];
    for (final f in recordingFiles) {
      final hit =
          (fileId != null && fileId.isNotEmpty && f.id == fileId) ||
          (deviceName != null &&
              deviceName.isNotEmpty &&
              f.deviceName == deviceName) ||
          (wavPath != null && wavPath.isNotEmpty && f.wavPath == wavPath);
      if (hit && f.wavPath != null) {
        f.wavPath = null;
        matchedFiles.add(f);
        updated = true;
      }
    }
    for (final view in segmentViews.values) {
      final f = view.file;
      final hit =
          (fileId != null && fileId.isNotEmpty && f.id == fileId) ||
          (deviceName != null &&
              deviceName.isNotEmpty &&
              f.deviceName == deviceName) ||
          (wavPath != null && wavPath.isNotEmpty && f.wavPath == wavPath);
      if (hit && f.wavPath != null) {
        f.wavPath = null;
        if (!matchedFiles.any((m) => m.deviceName == f.deviceName)) {
          matchedFiles.add(f);
        }
        updated = true;
      }
      for (final child in view.mergedChildren) {
        final cf = child.file;
        final cHit =
            (fileId != null && fileId.isNotEmpty && cf.id == fileId) ||
            (deviceName != null &&
                deviceName.isNotEmpty &&
                cf.deviceName == deviceName) ||
            (wavPath != null && wavPath.isNotEmpty && cf.wavPath == wavPath);
        if (cHit && cf.wavPath != null) {
          cf.wavPath = null;
          if (!matchedFiles.any((m) => m.deviceName == cf.deviceName)) {
            matchedFiles.add(cf);
          }
          updated = true;
        }
      }
    }
    if (_recordingStore != null && matchedFiles.isNotEmpty) {
      for (final f in matchedFiles) {
        try {
          await _recordingStore!.save(f);
        } on Object catch (e) {
          debugPrint('[store] 更新已清理音频元数据失败：$e');
        }
      }
    }
    if (updated && !_disposed) {
      notifyListeners();
    }
  }

  /// 重新读取本地录音清单（同步设备后调用）。
  Future<void> refreshEvents() async {
    if (_pipeline != null) {
      await refreshFromStore();
      return;
    }
    final override = _seedOverride;
    if (override != null) {
      events = [...override];
      notifyListeners();
      return;
    }
    final service = _recordings;
    if (service == null) {
      events = seedEvents; // 未装配服务（旧调用方/测试）时退回设计样例
      notifyListeners();
      return;
    }
    loading = true;
    loadError = null;
    notifyListeners();
    try {
      events = await service.loadEvents();
    } on Object catch (e) {
      loadError = '读取本地录音失败：$e';
    }
    loading = false;
    notifyListeners();
  }

  /// 从录音卡同步新录音（下载 + 转码 + 转写），完成后再刷新列表。
  /// 是否已连着录音卡（由外壳把 DeviceStore 接进来；未接则视为可同步，由流水线自己报错）。
  bool Function()? deviceConnected;

  /// 设备是否正在录音（硬件实时流或本机麦克风）。
  bool Function()? deviceRecording;

  /// 下拉刷新时不停录冲刷当前正在累积的实时切片（满 0.5 秒则封口投递本地转写）。
  Future<bool> Function()? flushActiveRecordingSlice;

  /// 当前已连接设备是否具备硬件拍照媒体能力（如点一机 V1）。
  bool Function()? deviceHasCameraMedia;

  /// 总结 Tab 下拉刷新：只刷新本机已保存总结，不发起蓝牙设备文件同步。
  Future<void> refreshSummariesOnly() async {
    if (_loadPersisted) {
      final store = await _jsonStore();
      final data = await store.read('route', invalidBackup: _invalidHistoryKey);
      if (data != null && data['sums'] is List) {
        final persisted = _decodeSummaries(data['sums']);
        final activeIds = summaries
            .where((s) => s.state != SummaryState.done)
            .map((s) => s.id)
            .toSet();
        final inFlight = summaries
            .where((s) => activeIds.contains(s.id))
            .toList();
        summaries = [
          ...inFlight,
          for (final s in persisted)
            if (!activeIds.contains(s.id)) s,
        ];
      }
    }
    notifyListeners();
  }

  /// 设备是否可用：取回录音、读取文件列表都要求先连上卡。
  bool get _deviceReady => deviceConnected?.call() ?? true;

  bool get _isActivelyRecording =>
      (deviceRecording?.call() ?? false) || (_status?.sessionActive ?? false);

  Future<String?>? _syncInFlight;
  Timer? _pullRefreshTimer;

  bool get isSyncInFlight => _syncInFlight != null;

  /// 若当前正在执行长耗时离线蓝牙拉取，通知管线在当前文件落盘后礼让暂停。
  bool pauseOfflineSyncForLiveRecording() =>
      _pipeline?.requestSyncPauseForLiveRecording() ?? false;

  /// 下拉刷新入口：复用在途同步并限定界面转圈最长等待 [maxWait]，
  /// 避免多段蓝牙拉取把 RefreshIndicator 长期卡住；在途同步转入后台增量刷新时间轴。
  Future<String?> pullToRefresh({
    Duration maxWait = const Duration(milliseconds: 600),
  }) async {
    final task = _syncInFlight ??= syncRecordings().whenComplete(() {
      _syncInFlight = null;
    });
    final completer = Completer<String?>();
    _pullRefreshTimer?.cancel();
    _pullRefreshTimer = Timer(maxWait, () {
      _pullRefreshTimer = null;
      if (!completer.isCompleted) completer.complete(null);
    });
    unawaited(
      task.then(
        (msg) {
          _pullRefreshTimer?.cancel();
          _pullRefreshTimer = null;
          if (!completer.isCompleted) completer.complete(msg);
        },
        onError: (Object err, StackTrace st) {
          _pullRefreshTimer?.cancel();
          _pullRefreshTimer = null;
          if (!completer.isCompleted) completer.complete('同步失败：$err');
        },
      ),
    );
    return completer.future;
  }

  Future<String?> syncRecordings() async {
    AppDiagnosticsLog.instance.logAction(
      'sync',
      'syncRecordings triggered (live=$_isActivelyRecording)',
    );
    // 场景 A · 录音进行中（硬件实时流 / 本机麦克风）：
    // 不停录、不请求蓝牙 FILE_LIST；若之前在拉取离线切片则先礼让暂停，
    // 防止实时刷新在 pipeline._waitUntilIdle() 上无限等待。
    if (_isActivelyRecording) {
      if (_pipeline?.isBusy == true) {
        _pipeline!.requestSyncPauseForLiveRecording();
      }
      syncError = null;
      syncStage = null;
      syncProgress = 0;
      syncText = '';
      _status?.ensureRecording();
      final hadInFlightBefore = _liveSlicesInFlight > 0;
      final savedBefore = _liveSlicesSavedThisRun;
      if (flushActiveRecordingSlice != null) {
        _status?.setRecordingDetail('正在切分并本地转写当前语音…');
      }
      var flushed = false;
      _forceImmediateLiveIngest = true;
      try {
        flushed =
            await (flushActiveRecordingSlice?.call() ??
                Future<bool>.value(false));
        if (flushed) {
          // 让 broadcast Stream 微任务订阅回调先执行并把新切片挂上 _liveIngestTail（不建 Timer 兼容 FakeAsync）。
          await Future<void>.value();
          await Future<void>.value();
        }
        await _liveIngestTail;
      } finally {
        _forceImmediateLiveIngest = false;
      }
      var batchTranscribed = 0;
      if (pendingLocalAudioCount > 0) {
        final batch = await transcribeAndOrganizePending(reason: 'pull-refresh');
        batchTranscribed = batch.transcribed;
      }
      await refreshEvents();
      unawaited(syncPhotosAutomatically(recentOnly: true));
      if (_status?.isRecording == true) {
        _status?.setRecordingDetail(
          _liveSlicesInFlight > 0
              ? '剩余 $_liveSlicesInFlight 片待转写'
              : (_liveSlicesSavedThisRun > 0
                    ? '已存 $_liveSlicesSavedThisRun 片'
                    : null),
        );
      }
      if (flushed ||
          batchTranscribed > 0 ||
          hadInFlightBefore ||
          _liveSlicesSavedThisRun > savedBefore) {
        return null;
      }
      return '当前语音刚同步，继续说话后可随时下拉转写';
    }

    await _liveIngestTail;

    // 场景 C · 未在录音且未连接录音卡：
    // 先把本机磁盘上待转写的本地音频（LIVE_* / 已下载文件）完成本地转写并归拢；
    // 无新增待办时如实提示本机语音已是最新，不把「未连接」打成错误态。
    if (!_deviceReady) {
      syncError = null;
      syncStage = null;
      syncProgress = 0;
      syncText = '';
      _status?.stopRecording();
      final pipeline = _pipeline;
      if (pipeline != null && !pipeline.isBusy) {
        try {
          final recovered = await pipeline.reprocessSilentLiveSlices(
            onProgress: _onPipelineProgress,
          );
          final localReport = await pipeline.transcribeLocalPendingOnly(
            onProgress: _onPipelineProgress,
          );
          await refreshFromStore();
          unawaited(syncPhotosAutomatically(recentOnly: false));
          if (localReport.ready > 0 || recovered > 0) {
            await evaluateTopicSegmentationAndRefresh();
            await refreshFromStore();
          } else {
            unawaited(evaluateTopicSegmentationAndRefresh());
          }
          if (localReport.failed > 0) {
            syncError =
                '${localReport.failed} 条本机语音转写失败：${localReport.failures.first}';
            notifyListeners();
            return syncError;
          }
          if (localReport.ready > 0 || recovered > 0) {
            notifyListeners();
            return null;
          }
        } on Object catch (e) {
          syncError = '本机语音处理失败：$e';
          notifyListeners();
          return syncError;
        } finally {
          syncStage = null;
          syncProgress = 0;
          syncText = '';
          if (!_isActivelyRecording) {
            _status?.updateQueue(remaining: 0, active: false);
          }
          notifyListeners();
        }
      } else if (pipeline != null) {
        await refreshFromStore();
      }
      notifyListeners();
      return '本地语音已是最新；当前未连接录音卡，连接后可同步卡内录音';
    }

    // 场景 B · 未在录音且已连接录音卡：先补跑本机待转写切片，再执行卡文件同步。
    final pipeline = _pipeline;
    if (pipeline != null) return _syncWithPipeline(pipeline);
    final service = _recordings;
    if (service == null) {
      syncError = '录音同步未就绪，请稍后重试';
      notifyListeners();
      return syncError;
    }
    syncError = null;
    syncStage = SyncStage.listing;
    syncProgress = 0;
    syncText = '正在读取录音卡文件列表…';
    notifyListeners();
    try {
      final report = await service.syncFromDevice(
        onProgress: (stage, progress, text) {
          syncStage = stage;
          syncProgress = progress.clamp(0, 1);
          syncText = text;
          notifyListeners();
        },
      );
      events = report.events;
      unawaited(syncPhotosAutomatically(recentOnly: false));
      if (report.error != null) {
        syncError = report.error;
        return report.error;
      }
      final failed = report.items
          .where((i) => i.outcome == SyncFileOutcome.failed)
          .toList();
      if (failed.isNotEmpty) {
        syncError = '${failed.length} 条录音同步失败：${failed.first.message ?? ''}';
      }
      // 顺手清理孤儿文件，避免本地目录无限增长
      unawaited(service.pruneOrphans());
      return syncError;
    } on Object catch (e) {
      syncError = '同步失败：$e';
      return syncError;
    } finally {
      syncStage = null;
      syncProgress = 0;
      syncText = '';
      notifyListeners();
    }
  }

  /// v2 流水线同步：真实进度来自下载/切片/转写/润色/分段。
  /// 经卡端 SoftAP 热点一键极速取回离线录音并走完整校准/转写管线。
  Future<String?> syncRecordingsViaAp() async {
    final pipeline = _pipeline;
    if (pipeline == null) {
      syncError = '录音同步未就绪，请稍后重试';
      notifyListeners();
      return syncError;
    }
    return _syncWithPipeline(pipeline, useApFast: true);
  }

  String? _recordingSyncError(
    PipelineSyncResult localReport,
    PipelineSyncResult report,
  ) {
    final failed = localReport.failed + report.failed;
    if (failed > 0) {
      final first = localReport.failures.isNotEmpty
          ? localReport.failures.first
          : report.failures.first;
      return '$failed 条录音处理失败：$first';
    }
    return localReport.error ?? report.error ?? report.pendingReason;
  }

  Future<String?> _syncWithPipeline(
    RecordingPipeline pipeline, {
    bool useApFast = false,
  }) async {
    if (pipeline.isBusy) {
      syncError = '处理已在进行中';
      notifyListeners();
      return syncError;
    }
    syncError = null;
    syncStage = SyncStage.listing;
    syncProgress = 0;
    syncText = useApFast ? '正在开启卡片热点极速同步…' : '正在读取录音卡文件列表…';
    _status?.startSync(detail: syncText, progress: 0);
    notifyListeners();
    try {
      final localReport = await pipeline.transcribeLocalPendingOnly(
        onProgress: _onPipelineProgress,
      );
      final report = await pipeline.sync(
        onProgress: _onPipelineProgress,
        useApFast: useApFast,
        onFileReady: (_) async {
          if (!_disposed) await refreshFromStore();
        },
      );
      await pipeline.reconcileMultiTrack();
      await refreshFromStore();
      unawaited(evaluateTopicSegmentationAndRefresh());
      unawaited(
        syncPhotosAutomatically(
          recentOnly: false,
          gatewayOverride: pipeline.gateway,
        ),
      );
      syncError = _recordingSyncError(localReport, report);
      return syncError;
    } on Object catch (e) {
      syncError = '同步失败：$e';
      return syncError;
    } finally {
      syncStage = null;
      syncProgress = 0;
      syncText = '';
      final error = syncError;
      if (error != null) {
        // 失败不静默：顶部状态块停在错误态，等下一次同步重试
        _status?.onError(error);
        if (error != '处理已在进行中') {
          onSyncFailureDiagnostic?.call(error);
        }
      } else {
        _status?.updateQueue(remaining: 0, active: false);
      }
      notifyListeners();
    }
  }

  /// 启动、切前台或模型就绪时处理待办；断卡时只处理已在本机的音频。
  Future<void> processPendingRecordings() async {
    final pipeline = _pipeline;
    if (pipeline == null || pipeline.isBusy || _isActivelyRecording) return;
    if (_pendingRunning) return;
    _pendingRunning = true;
    var touchedSyncBanner = false;
    try {
      // 1) 纯本机一次性重检此前因直流偏置误判为「未识别到人声」的实时切片（无需连接录音卡）
      try {
        final recovered = await pipeline.reprocessSilentLiveSlices();
        final sanitized = await pipeline.sanitizeLegacyDirtyRecordings();
        if (recovered > 0 || sanitized > 0) {
          await refreshFromStore();
          unawaited(syncPhotosAutomatically(recentOnly: false));
        }
        // 覆盖升级时只补齐尚未整理的原文。全量重洗会先清空历史话题，
        // 云端中断时历史结果将无法恢复，因此只由用户在高级设置手动触发。
        unawaited(evaluateTopicSegmentationAndRefresh());
      } on Object catch (e) {
        debugPrint('[store] 本地实时切片重检失败：$e');
      }

      // 2) 没连卡时不要自动跑设备关联续跑：它需要读设备文件列表核对，
      // 跑起来只会把"暂缺音频"的条目全标成失败，白白刷出一堆红字。
      if (_isActivelyRecording) return;
      _status?.startSync(detail: '正在整理本地录音…');
      // 不设整批短时硬超时：底层下载带 75s 无进度看门狗，转码/VAD/切片均已按步拆块超时，
      // 避免长语音在 90s 时被假超时并把 pipeline.isBusy 长期锁死。
      touchedSyncBanner = true;
      if (_deviceReady) {
        await pipeline.processPending(onProgress: _onPipelineProgress);
      } else {
        await pipeline.transcribeLocalPendingOnly(onProgress: _onPipelineProgress);
      }
      await pipeline.reconcileMultiTrack();
      await refreshFromStore();
      await syncPhotosAutomatically(recentOnly: false);
    } on Object catch (e) {
      debugPrint('[store] 续跑失败：$e');
    } finally {
      _pendingRunning = false;
      if (touchedSyncBanner) {
        syncStage = null;
        syncProgress = 0;
        syncText = '';
      }
      if (!_isActivelyRecording) {
        _status?.updateQueue(remaining: 0, active: false);
      }
      if (!_disposed) {
        notifyListeners();
      }
    }
  }

  bool _pendingRunning = false;

  void _onPipelineProgress(PipelineProgress p) {
    syncStage = SyncStage.listing;
    syncProgress = p.progress;
    syncText = p.text;
    final total = p.sliceTotal ?? 0;
    final index = p.sliceIndex ?? 0;
    final remaining = total > 0 ? (total - index).clamp(0, total) : 0;
    final fileTotal = p.fileTotal;
    final fileDone = p.stage == PipelineStage.done
        ? (p.fileIndex + 1).clamp(0, fileTotal)
        : p.fileIndex.clamp(0, fileTotal);
    final allFilesDone =
        p.stage == PipelineStage.done &&
        (fileTotal <= 0 || p.fileIndex + 1 >= fileTotal);
    _status?.updateSync(
      p.text,
      remaining: allFilesDone ? 0 : remaining,
      done: fileTotal > 0 ? fileDone : null,
      total: fileTotal > 0 ? fileTotal : null,
      progress: p.progress,
    );
    notifyListeners();
  }

  // ── 根导航 ──────────────────────────────────────────────
  void go(RootTab tab) {
    AppDiagnosticsLog.instance.logAction('nav', 'tab -> ${tab.name}');
    rootTab = tab;
    subStack = [];
    _persist();
    notifyListeners();
  }

  // ── 路由栈（历史扁平化） ────────────────────────────────
  void navSub(RouteEntry e, {bool fresh = false}) {
    if (fresh) {
      subStack = [e];
    } else {
      final i = subStack.indexWhere((x) => x == e);
      subStack = i >= 0 ? subStack.sublist(0, i + 1) : [...subStack, e];
    }
    _persist();
    notifyListeners();
  }

  void openDetail(
    String id, {
    bool fresh = false,
    int? initialSeekSec,
    DayEvidence? evidence,
  }) {
    _pendingEvidence = evidence;
    if (initialSeekSec != null && initialSeekSec > 0) {
      _pendingDetailSeekEventId = id;
      _pendingDetailSeekSec = initialSeekSec;
    } else {
      _pendingDetailSeekEventId = null;
      _pendingDetailSeekSec = null;
    }
    navSub(RouteEntry('detail', id), fresh: fresh);
  }

  /// 由 [DetailPage] 在初始化或切换录音时消费一次跨端回听锚点秒数。
  int? consumePendingDetailSeekSec(String eventId) {
    if (_pendingDetailSeekEventId != eventId) return null;
    final sec = _pendingDetailSeekSec;
    _pendingDetailSeekEventId = null;
    _pendingDetailSeekSec = null;
    return sec;
  }

  void openSum(String id, {bool fresh = false}) {
    if (fresh) _dayTab = null;
    final s = summaryById(id);
    if (s == null || s.state != SummaryState.done) return;
    navSub(RouteEntry('sum', id), fresh: fresh);
  }

  void openSettingSub(String id, {bool fresh = true}) {
    AppDiagnosticsLog.instance.logAction('nav', 'setting_sub -> $id');
    navSub(RouteEntry('setsub', id), fresh: fresh);
  }

  void openUnclassified(int dayOffset, {bool fresh = true}) {
    if (selMode) return;
    navSub(RouteEntry('unc', '$dayOffset'), fresh: fresh);
  }

  void goBack() {
    if (subStack.length > 1) {
      subStack = subStack.sublist(0, subStack.length - 1);
      _persist();
      notifyListeners();
    } else if (stackTop?.type == 'setsub') {
      go(RootTab.setting);
    } else {
      go(RootTab.timeline);
    }
  }

  /// 系统返回手势（Navigator 页面被弹出）回调：仅同步栈状态，不反向触发导航。
  void onSubPopped() {
    if (subStack.isEmpty) return;
    subStack = subStack.sublist(0, subStack.length - 1);
    if (subStack.isEmpty) openCardId = null;
    _persist();
    notifyListeners();
  }

  /// Android 物理返回键 / iOS 边缘手势入口：栈里有页就退一页，否则交给系统。
  bool handleSystemBack() {
    if (subStack.isEmpty) return false;
    goBack();
    return true;
  }

  RouteEntry? get stackTop => subStack.isEmpty ? null : subStack.last;
  RouteEntry? get stackPrev =>
      subStack.length > 1 ? subStack[subStack.length - 2] : null;
  String get crumbDest {
    if (stackPrev != null) {
      if (stackPrev!.type == 'setsub') {
        return settingSubBackLabel(stackPrev!.id);
      }
      return pageLabels[stackPrev!.type] ?? 'Timeline';
    }
    if (stackTop?.type == 'setsub') return 'Setting';
    if (stackTop?.type == 'take') return '录音';
    return 'Timeline';
  }

  bool get showPaneBackDetail =>
      subStack.length > 1 && stackTop!.type == 'detail';
  bool get showPaneBackSum => subStack.length > 1 && stackTop!.type == 'sum';
  bool get showPaneBackUnc => subStack.length > 1 && stackTop!.type == 'unc';
  bool get showPaneBackSetSub =>
      subStack.length > 1 && stackTop!.type == 'setsub';

  SummaryCard? summaryById(String id) =>
      summaries.where((s) => s.id == id).firstOrNull;

  Map<String, RecordEvent> _ensureEventIndex() {
    final cached = _eventByIdCache;
    if (cached != null) return cached;
    final built = <String, RecordEvent>{
      for (final e in _events) e.id: e,
    };
    _eventByIdCache = built;
    return built;
  }

  /// 按 id 找记录；若为被折叠进连续无语音合并块的子切片 id，自动重定向至锚点记录。
  RecordEvent? eventByIdOrNull(String id) {
    final targetId = _mergedIdRedirects[id] ?? id;
    return _ensureEventIndex()[targetId];
  }

  RecordEvent? eventByIdOrNullOrFallback(String id) =>
      eventByIdOrNull(id) ?? (events.isEmpty ? null : events.first);

  List<SummaryCard> doneSummariesReferencing(String eventId) {
    final view = segmentViews[eventId];
    final ids = view != null && view.isMerged
        ? view.constituentSegmentIds.toSet()
        : <String>{eventId};
    return summaries
        .where(
          (s) => s.state == SummaryState.done && s.srcIds.any(ids.contains),
        )
        .toList();
  }

  // ── 照片关联（点一机 V1 硬件抓拍 + 系统相册录音时段对齐）────

  /// 合并事件自带照片与持久化关联照片（若为合并块，聚合全部子切片下的照片并去重）。
  List<EventPhoto> photosForEvent(RecordEvent e) {
    final view = segmentViews[e.id];
    final ids = view != null && view.isMerged
        ? view.constituentSegmentIds
        : <String>[e.id];
    final byId = <String, EventPhoto>{for (final p in e.photos) p.id: p};
    for (final id in ids) {
      final list = eventPhotos[id];
      if (list == null) continue;
      for (final p in list) {
        byId[p.id] = p;
      }
    }
    return byId.values.toList();
  }

  Map<String, List<EventPhoto>> _writePhotosForEventId(
    String eventId,
    List<EventPhoto> merged, {
    Map<String, List<EventPhoto>>? base,
  }) {
    final nextMap = Map<String, List<EventPhoto>>.of(base ?? eventPhotos);
    final canonicalId = _mergedIdRedirects[eventId] ?? eventId;
    nextMap[canonicalId] = merged;
    final view = segmentViews[canonicalId];
    if (view != null && view.isMerged) {
      for (final childId in view.constituentSegmentIds) {
        if (childId != canonicalId) {
          nextMap.remove(childId);
        }
      }
    }
    return nextMap;
  }

  /// 未被标记「不属于本段」的有效照片（按时间升序）。
  List<EventPhoto> activePhotosForEvent(RecordEvent e) {
    final indexed = _ensureEventIndex()[e.id];
    if (!identical(indexed, e)) {
      return photosForEvent(e).where((p) => !p.excluded).toList(growable: false);
    }
    return _activePhotosCache.putIfAbsent(
      e.id,
      () => List<EventPhoto>.unmodifiable(
        photosForEvent(e).where((p) => !p.excluded),
      ),
    );
  }

  /// 总结卡来源记录中未排除的图片总数（右侧箭头下展示「含 X 张图片」）。
  int activePhotoCountForSummary(SummaryCard s) {
    if (s.day != null) return 0;
    final key = '${s.id}:${s.srcIds.length}';
    final cached = _summaryPhotoCountCache[key];
    if (cached != null) return cached;
    var total = 0;
    for (final id in s.srcIds) {
      final e = eventByIdOrNull(id);
      if (e != null) {
        total += activePhotosForEvent(e).length;
      }
    }
    _summaryPhotoCountCache[key] = total;
    return total;
  }

  /// 标记某张照片「不属于本段」：外侧缩略图同步减少，并归入当天分组顶部「未归类图片」。
  void excludePhoto(String eventId, String photoId) {
    final event = eventByIdOrNull(eventId);
    final merged = event != null
        ? List<EventPhoto>.of(photosForEvent(event))
        : List<EventPhoto>.of(eventPhotos[eventId] ?? const []);
    var updated = false;
    for (var i = 0; i < merged.length; i++) {
      if (merged[i].id == photoId && !merged[i].excluded) {
        merged[i] = merged[i].copyWith(excluded: true, dismissed: false);
        updated = true;
      }
    }
    if (!updated) return;
    eventPhotos = _writePhotosForEventId(eventId, merged);
    _persist();
    notifyListeners();
  }

  bool _isHiddenSilentEvent(RecordEvent event) =>
      !event.live && isSilentPlaceholderEvent(event);

  bool _needsPhotoClassification(RecordEvent event, EventPhoto photo) =>
      !photo.dismissed && (photo.excluded || _isHiddenSilentEvent(event));

  /// 获取某一天待分拣的图片，包括已从对话流排除或附在隐藏静音片段上的照片。
  List<({RecordEvent event, EventPhoto photo})> unclassifiedPhotosForDay(
    int dayOffset,
  ) {
    final out = <({RecordEvent event, EventPhoto photo})>[];
    for (final e in events) {
      if (e.dayOffset != dayOffset) continue;
      for (final p in photosForEvent(e)) {
        if (_needsPhotoClassification(e, p)) {
          out.add((event: e, photo: p));
        }
      }
    }
    return out;
  }

  /// 预过滤当日可用于图片归位的候选记录，避免相册网格渲染每个格子重复扫描全量记录。
  List<RecordEvent> candidateDayEvents(int dayOffset) => events
      .where((e) => e.dayOffset == dayOffset && _canSelectForSummary(e))
      .toList(growable: false);

  /// 按拍照时刻与当日记录时间距离从近到远排序候选记录。
  List<RecordEvent> candidateEventsForPhoto(
    int dayOffset,
    EventPhoto photo, {
    List<RecordEvent>? prefilteredDayEvents,
  }) {
    final cands = prefilteredDayEvents != null
        ? List<RecordEvent>.of(prefilteredDayEvents)
        : events
              .where((e) => e.dayOffset == dayOffset && _canSelectForSummary(e))
              .toList();
    final photoMin = _minutesOfClock(photo.time);
    int dist(RecordEvent e) {
      final start = _minutesOfDay(e.time);
      final end =
          start + math.max<int>(1, (_parseDurationSeconds(e.dur) / 60).round());
      if (photoMin < start) return start - photoMin;
      if (photoMin > end) return photoMin - end;
      return 0;
    }

    cands.sort((a, b) => dist(a).compareTo(dist(b)));
    return cands;
  }

  static int _minutesOfClock(String raw) {
    final m = RegExp(r'(\d{1,2}):(\d{2})').firstMatch(raw);
    if (m == null) return 0;
    return (int.tryParse(m.group(1)!) ?? 0) * 60 +
        (int.tryParse(m.group(2)!) ?? 0);
  }

  /// 将单张未归类图片标记为「不归类」：保留排除态但不再在未归类卡片中展示。
  void dismissPhoto(String eventId, String photoId) {
    final event = eventByIdOrNull(eventId);
    final merged = event != null
        ? List<EventPhoto>.of(photosForEvent(event))
        : List<EventPhoto>.of(eventPhotos[eventId] ?? const []);
    var updated = false;
    for (var i = 0; i < merged.length; i++) {
      if (merged[i].id == photoId && !merged[i].dismissed) {
        merged[i] = merged[i].copyWith(excluded: true, dismissed: true);
        updated = true;
      }
    }
    if (!updated) return;
    eventPhotos = _writePhotosForEventId(eventId, merged);
    final dayOffset = event?.dayOffset;
    if (dayOffset != null &&
        stackTop?.type == 'unc' &&
        stackTop?.id == '$dayOffset' &&
        unclassifiedPhotosForDay(dayOffset).isEmpty) {
      goBack();
      return;
    }
    _persist();
    notifyListeners();
  }

  /// 将某一天全部未归类图片一键标记为「不归类」。
  void dismissUnclassifiedDay(int dayOffset) {
    var nextMap = Map<String, List<EventPhoto>>.of(eventPhotos);
    var updated = false;
    for (final e in events) {
      if (e.dayOffset != dayOffset) continue;
      final merged = List<EventPhoto>.of(photosForEvent(e));
      var changed = false;
      for (var i = 0; i < merged.length; i++) {
        if (_needsPhotoClassification(e, merged[i])) {
          merged[i] = merged[i].copyWith(excluded: true, dismissed: true);
          changed = true;
        }
      }
      if (changed) {
        nextMap = _writePhotosForEventId(e.id, merged, base: nextMap);
        updated = true;
      }
    }
    if (!updated) return;
    eventPhotos = nextMap;
    if (stackTop?.type == 'unc' && stackTop?.id == '$dayOffset') {
      goBack();
      return;
    }
    _persist();
    notifyListeners();
  }

  /// 将未归类图片重新归入指定记录（支持归回原记录或归入同日其他记录）。
  void reassignExcludedPhoto({
    required String fromEventId,
    required String photoId,
    required String toEventId,
  }) {
    final fromEvent = eventByIdOrNull(fromEventId);
    final toEvent = eventByIdOrNull(toEventId);
    if (toEvent == null || _isHiddenSilentEvent(toEvent)) return;
    final fromMerged = fromEvent != null
        ? List<EventPhoto>.of(photosForEvent(fromEvent))
        : List<EventPhoto>.of(eventPhotos[fromEventId] ?? const []);
    final idx = fromMerged.indexWhere((p) => p.id == photoId);
    if (idx < 0) return;
    final restored = fromMerged[idx].copyWith(
      excluded: false,
      dismissed: false,
    );
    final fromCanonical = fromEvent?.id ?? fromEventId;
    final toCanonical = toEvent.id;
    var nextMap = Map<String, List<EventPhoto>>.of(eventPhotos);
    if (fromCanonical == toCanonical) {
      fromMerged[idx] = restored;
      nextMap = _writePhotosForEventId(
        fromCanonical,
        fromMerged,
        base: nextMap,
      );
    } else {
      fromMerged.removeAt(idx);
      nextMap = _writePhotosForEventId(
        fromCanonical,
        fromMerged,
        base: nextMap,
      );
      final toMerged = List<EventPhoto>.of(photosForEvent(toEvent));
      final existIdx = toMerged.indexWhere((p) => p.id == photoId);
      if (existIdx >= 0) {
        toMerged[existIdx] = restored;
      } else {
        toMerged.add(restored);
      }
      nextMap = _writePhotosForEventId(toCanonical, toMerged, base: nextMap);
    }
    eventPhotos = nextMap;
    final dayOffset = fromEvent?.dayOffset ?? toEvent.dayOffset;
    if (stackTop?.type == 'unc' &&
        stackTop?.id == '$dayOffset' &&
        unclassifiedPhotosForDay(dayOffset).isEmpty) {
      goBack();
      return;
    }
    _persist();
    notifyListeners();
  }

  /// 向指定记录附加或更新照片（若此前已被排除则保留排除状态）。
  bool attachPhotoToEvent(
    String eventId,
    EventPhoto photo, {
    bool deferNotify = false,
  }) {
    final event = eventByIdOrNull(eventId);
    final merged = event != null
        ? List<EventPhoto>.of(photosForEvent(event))
        : List<EventPhoto>.of(eventPhotos[eventId] ?? const []);
    final idx = merged.indexWhere((p) => p.id == photo.id);
    if (idx >= 0) {
      final prev = merged[idx];
      if (prev.path == photo.path && prev.time == photo.time) return false;
      merged[idx] = EventPhoto(
        id: photo.id,
        time: photo.time,
        path: photo.path.isNotEmpty ? photo.path : prev.path,
        capturedAtMs: photo.capturedAtMs ?? prev.capturedAtMs,
        source: photo.source,
        excluded: prev.excluded,
        dismissed: prev.dismissed,
      );
    } else {
      merged.add(photo);
    }
    eventPhotos = _writePhotosForEventId(eventId, merged);
    if (!deferNotify) {
      _persist();
      notifyListeners();
    }
    return idx < 0;
  }

  ({int startMs, int endMs}) _windowForEvent(RecordEvent e) {
    final view = segmentViews[e.id];
    if (view != null) {
      if (view.isMerged && !view.segment.id.contains('#t')) {
        final firstChild = view.mergedChildren.first;
        final lastChild = view.mergedChildren.last;
        final start = firstChild.segment.startAtMs;
        final end =
            lastChild.segment.endAtMs ??
            (lastChild.file.startAtMs + lastChild.file.durationMs);
        if (end >= start && start > 0) {
          return (startMs: start, endMs: end);
        }
      }
      final start = view.segment.startAtMs;
      final end =
          view.segment.endAtMs ?? (view.file.startAtMs + view.file.durationMs);
      if (end >= start && start > 0) {
        return (startMs: start, endMs: end);
      }
    }
    final now = DateTime.now();
    final dayBase = DateTime(
      now.year,
      now.month,
      now.day,
    ).subtract(Duration(days: e.dayOffset));
    final mins = _minutesOfDay(e.time);
    final start = dayBase.add(Duration(minutes: mins)).millisecondsSinceEpoch;
    final durSec = _parseDurationSeconds(e.dur);
    return (startMs: start, endMs: start + math.max(60, durSec) * 1000);
  }

  static int _parseDurationSeconds(String dur) {
    final sec = RecordValueClassifier.parseDurationSeconds(dur);
    return sec > 0 ? sec : 300;
  }

  static String _formatClockHms(int epochMs) {
    final d = DateTime.fromMillisecondsSinceEpoch(epochMs);
    return '${d.hour.toString().padLeft(2, '0')}:'
        '${d.minute.toString().padLeft(2, '0')}:'
        '${d.second.toString().padLeft(2, '0')}';
  }

  Map<String, String> _collectExcludedPhotoOwners() {
    final owners = <String, String>{};
    for (final e in _events) {
      for (final p in photosForEvent(e)) {
        if (p.excluded) owners.putIfAbsent(p.id, () => e.id);
      }
    }
    for (final entry in _eventPhotos.entries) {
      final canonical = _mergedIdRedirects[entry.key] ?? entry.key;
      for (final p in entry.value) {
        if (p.excluded) owners.putIfAbsent(p.id, () => canonical);
      }
    }
    return owners;
  }

  /// 跨切片精确归位 + 去重：若某照片此前因 ±5 秒快门容差暂挂在相邻切片，
  /// 当更匹配的切片入库后自动迁移过来（但尊重用户已手动排除的决定）。
  bool _attachPhotoDeduplicated(
    String targetEventId,
    EventPhoto photo, {
    bool deferNotify = false,
    Map<String, String>? excludedOwnerByPhoto,
  }) {
    if (_disposed) return false;
    final canonicalTarget = _mergedIdRedirects[targetEventId] ?? targetEventId;
    if (excludedOwnerByPhoto != null) {
      final owner = excludedOwnerByPhoto[photo.id];
      if (owner != null && owner != canonicalTarget) return false;
    } else {
      for (final e in events) {
        if (e.id == canonicalTarget) continue;
        if (photosForEvent(e).any((p) => p.id == photo.id && p.excluded)) {
          return false;
        }
      }
      for (final entry in eventPhotos.entries) {
        if ((_mergedIdRedirects[entry.key] ?? entry.key) == canonicalTarget) {
          continue;
        }
        if (entry.value.any((p) => p.id == photo.id && p.excluded)) {
          return false;
        }
      }
    }
    final nextMap = Map<String, List<EventPhoto>>.of(eventPhotos);
    var removedOther = false;
    for (final entry in eventPhotos.entries) {
      if (entry.key == targetEventId) continue;
      if (entry.value.any((p) => p.id == photo.id)) {
        nextMap[entry.key] = entry.value
            .where((p) => p.id != photo.id)
            .toList();
        removedOther = true;
      }
    }
    if (removedOther) {
      eventPhotos = nextMap;
    }
    final created = attachPhotoToEvent(
      targetEventId,
      photo,
      deferNotify: deferNotify,
    );
    if (!deferNotify && removedOther && !created) {
      _persist();
      notifyListeners();
    }
    return created;
  }

  /// 按拍摄时间戳选出最匹配的一段录音（优先严格落在起止窗口内，其次 ±5 秒快门容差最小距离）。
  String? _bestEventIdForCapture(int capturedAtMs, {String? fallbackEventId}) {
    RecordEvent? strictBest;
    var strictPrefersInner = false;
    int? strictCenterDist;

    RecordEvent? tolBest;
    int? tolDist;

    for (final e in events) {
      if (e.live) continue;
      final w = _windowForEvent(e);
      if (capturedAtMs >= w.startMs && capturedAtMs <= w.endMs) {
        final prefersInner = capturedAtMs < w.endMs;
        final center = (w.startMs + w.endMs) ~/ 2;
        final cDist = (capturedAtMs - center).abs();
        if (strictBest == null ||
            (prefersInner && !strictPrefersInner) ||
            (prefersInner == strictPrefersInner && cDist < strictCenterDist!)) {
          strictBest = e;
          strictPrefersInner = prefersInner;
          strictCenterDist = cDist;
        }
        continue;
      }
      if (capturedAtMs >= w.startMs - 5000 && capturedAtMs <= w.endMs + 5000) {
        final dist = capturedAtMs < w.startMs
            ? w.startMs - capturedAtMs
            : capturedAtMs - w.endMs;
        if (tolBest == null || dist < tolDist!) {
          tolBest = e;
          tolDist = dist;
        }
      }
    }
    if (strictBest != null) return strictBest.id;
    if (tolBest != null) return tolBest.id;
    if (fallbackEventId != null && events.any((e) => e.id == fallbackEventId)) {
      return fallbackEventId;
    }
    return null;
  }

  Set<String> _recentPhotoEventIds({RecordingFile? targetFile}) {
    final ids = <String>{
      if (targetFile != null)
        for (final seg in targetFile.segments) seg.id,
    };
    final cutoffMs = DateTime.now()
        .subtract(const Duration(minutes: 10))
        .millisecondsSinceEpoch;
    for (final e in events) {
      if (e.live) continue;
      final w = _windowForEvent(e);
      if (w.endMs >= cutoffMs) {
        ids.add(e.id);
      }
    }
    if (ids.isEmpty) {
      for (final e in events.where((e) => !e.live).take(2)) {
        ids.add(e.id);
      }
    }
    return ids;
  }

  /// 后台自动同步拍照数据（系统相册 PhotoKit + 点一机 V1 硬件抓拍），支持并发请求串行合并。
  Future<int> syncPhotosAutomatically({
    bool recentOnly = false,
    RecordingFile? targetFile,
    CardGateway? gatewayOverride,
    String? outputDirOverride,
  }) async {
    if (_disposed) return 0;
    final wantSystemAlbum = _isPhotoSyncEnabled && events.isNotEmpty;
    final wantHardwareCamera =
        (deviceConnected?.call() ?? false) &&
        (deviceHasCameraMedia?.call() ?? false) &&
        (_isPhotoSyncEnabled || _isHardwareMediaBackupEnabled);
    if (!wantSystemAlbum && !wantHardwareCamera) return 0;
    if (_photoSyncRunning) {
      _photoSyncQueued = true;
      if (!recentOnly) _photoSyncQueuedFull = true;
      return 0;
    }

    _photoSyncRunning = true;
    var totalAdded = 0;
    var runRecentOnly = recentOnly;
    RecordingFile? runTargetFile = targetFile;
    CardGateway? runGateway = gatewayOverride;

    try {
      while (!_disposed) {
        final onlyIds = runRecentOnly
            ? _recentPhotoEventIds(targetFile: runTargetFile)
            : null;

        if (_isPhotoSyncEnabled && events.isNotEmpty) {
          try {
            totalAdded += await importSystemAlbumPhotos(
              onlyEventIds: onlyIds,
              outputDirOverride: outputDirOverride,
              promptIfNeeded: false,
            );
          } on Object catch (e) {
            debugPrint('[store] 自动同步系统相册照片失败：$e');
          }
        }

        if (!_disposed &&
            (deviceConnected?.call() ?? false) &&
            (deviceHasCameraMedia?.call() ?? false) &&
            (_isPhotoSyncEnabled || _isHardwareMediaBackupEnabled)) {
          final gw = runGateway ?? deviceGateway?.call() ?? _pipeline?.gateway;
          if (gw != null && !_hardwareCameraSyncRunning) {
            try {
              totalAdded += await syncHardwareCameraPhotos(
                gw,
                photoService: photoLibrary,
                outputDirOverride: outputDirOverride,
              ).timeout(const Duration(seconds: 25));
            } on Object catch (e) {
              debugPrint('[store] 自动同步硬件媒体失败：$e');
            }
          }
        }

        if (_disposed || !_photoSyncQueued) break;
        runRecentOnly = !_photoSyncQueuedFull;
        runTargetFile = null;
        runGateway = gatewayOverride;
        _photoSyncQueued = false;
        _photoSyncQueuedFull = false;
      }
    } finally {
      _photoSyncRunning = false;
      _photoSyncQueued = false;
      _photoSyncQueuedFull = false;
    }
    return totalAdded;
  }

  /// 导入录音窗口内的系统相册照片（iOS PhotoKit）。
  Future<int> importSystemAlbumPhotos({
    PhotoLibraryService? service,
    String? outputDirOverride,
    Set<String>? onlyEventIds,
    bool promptIfNeeded = false,
  }) async {
    if (_disposed) return 0;
    final windows = <PhotoWindow>[
      for (final e in events)
        if (!e.live && (onlyEventIds == null || onlyEventIds.contains(e.id)))
          () {
            final w = _windowForEvent(e);
            return PhotoWindow(
              eventId: e.id,
              startMs: w.startMs,
              endMs: w.endMs,
            );
          }(),
    ];
    if (windows.isEmpty) return 0;
    final report = await (service ?? photoLibrary).importInWindows(
      windows,
      outputDirOverride: outputDirOverride,
      promptIfNeeded: promptIfNeeded,
    );
    if (_disposed) return 0;
    var added = 0;
    final photoVerBefore = _photoVersion;
    final excludedOwners = _collectExcludedPhotoOwners();
    for (final p in report.photos) {
      if (mediaBackup?.isOwnExportedAlbumPhotoId(p.id) ?? false) {
        continue;
      }
      final targetEventId =
          _bestEventIdForCapture(p.capturedAtMs, fallbackEventId: p.eventId) ??
          p.eventId;
      final created = _attachPhotoDeduplicated(
        targetEventId,
        EventPhoto(
          id: p.id,
          time: _formatClockHms(p.capturedAtMs),
          path: p.path,
          capturedAtMs: p.capturedAtMs,
          source: p.source,
        ),
        deferNotify: true,
        excludedOwnerByPhoto: excludedOwners,
      );
      if (created) added++;
    }
    if (_photoVersion != photoVerBefore) {
      _persist();
      notifyListeners();
    }
    return added;
  }

  /// 同步点一机 V1 硬件按键抓拍照片与视频（带并发防重入合并，避免连拍多次堵死 BLE 串行队列）：
  /// 1. 照片/视频均立即交由 [mediaBackup] 写入系统相册（默认开）与 iCloud（开启时）；
  /// 2. 抓拍照片同时按拍摄时间戳对齐到最近一段录音记录。
  Future<int> syncHardwareCameraPhotos(
    CardGateway gateway, {
    PhotoLibraryService? photoService,
    String? outputDirOverride,
    String? serverOrigin,
  }) async {
    if (_disposed) return 0;
    if (_hardwareCameraSyncRunning) {
      _hardwareCameraSyncPending = true;
      return 0;
    }
    _hardwareCameraSyncRunning = true;
    var totalAdded = 0;
    try {
      while (!_disposed) {
        _hardwareCameraSyncPending = false;
        totalAdded += await _runHardwareCameraSyncOnce(
          gateway,
          photoService: photoService,
          outputDirOverride: outputDirOverride,
          serverOrigin: serverOrigin,
        );
        if (_disposed || !_hardwareCameraSyncPending) break;
      }
    } finally {
      _hardwareCameraSyncRunning = false;
      _hardwareCameraSyncPending = false;
    }
    return totalAdded;
  }

  Future<int> _runHardwareCameraSyncOnce(
    CardGateway gateway, {
    PhotoLibraryService? photoService,
    String? outputDirOverride,
    String? serverOrigin,
  }) async {
    if (_disposed) return 0;
    final outDir =
        outputDirOverride ??
        (await (photoService ?? photoLibrary).photosDirectory()).path;
    final items = await gateway.syncCameraMedia(
      outDir,
      serverOrigin: serverOrigin,
    );
    if (_disposed || items.isEmpty) return 0;

    for (final item in items) {
      if (item.isVideo) continue;
      await DyjPhotoOrientation.normalizeFileInPlace(item.path);
    }

    final backup = mediaBackup;
    if (backup != null) {
      for (final item in items) {
        final capturedMs = item.capturedAtSec != null
            ? item.capturedAtSec! * 1000
            : DateTime.now().millisecondsSinceEpoch;
        await backup.backupHardwareMediaItem(
          name: item.name,
          path: item.path,
          mediaType: item.mediaType,
          capturedAtMs: capturedMs,
        );
      }
    }

    if (_disposed || events.isEmpty || !_isPhotoSyncEnabled) return 0;
    var added = 0;
    final photoVerBefore = _photoVersion;
    final excludedOwners = _collectExcludedPhotoOwners();
    for (final item in items) {
      if (item.isVideo) continue;
      final capturedMs = item.capturedAtSec != null
          ? item.capturedAtSec! * 1000
          : DateTime.now().millisecondsSinceEpoch;
      final bestId = _bestEventIdForCapture(capturedMs);
      RecordEvent? matched = bestId != null ? eventByIdOrNull(bestId) : null;
      if (matched == null) {
        int? bestDelta;
        for (final e in events) {
          final w = _windowForEvent(e);
          if (capturedMs >= w.startMs - 15000 &&
              capturedMs <= w.endMs + 15000) {
            final delta = capturedMs < w.startMs
                ? w.startMs - capturedMs
                : (capturedMs > w.endMs ? capturedMs - w.endMs : 0);
            if (bestDelta == null || delta < bestDelta) {
              bestDelta = delta;
              matched = e;
            }
            continue;
          }
          final delta = capturedMs < w.startMs
              ? w.startMs - capturedMs
              : capturedMs - w.endMs;
          if (delta <= 30 * 60 * 1000 &&
              (bestDelta == null || delta < bestDelta)) {
            bestDelta = delta;
            matched = e;
          }
        }
      }
      matched ??= events.first;
      final created = _attachPhotoDeduplicated(
        matched.id,
        EventPhoto(
          id: 'dyj_${item.name}',
          time: _formatClockHms(capturedMs),
          path: item.path,
          capturedAtMs: capturedMs,
          source: item.source,
        ),
        deferNotify: true,
        excludedOwnerByPhoto: excludedOwners,
      );
      if (created) added++;
    }
    if (_photoVersion != photoVerBefore) {
      _persist();
      notifyListeners();
    }
    return added;
  }

  // ── Timeline 渲染数据 ───────────────────────────────────
  List<FeedGroup> get feedGroups {
    _ensureFeedCache();
    return _cachedFeedGroups!;
  }

  List<FeedListEntry> get feedEntries {
    _ensureFeedCache();
    return _cachedFeedEntries!;
  }

  void _ensureFeedCache() {
    final key = (
      _dataVersion,
      _photoVersion,
      _feedVersion,
      filter,
      _events.length,
      _summaries.length,
    );
    if (_cachedFeedKey == key &&
        _cachedFeedGroups != null &&
        _cachedFeedEntries != null) {
      return;
    }

    final f = filter;
    final sums = summaries
        .where((s) => f == FeedFilter.all || f == FeedFilter.summary)
        .toList();
    final evs = events
        .where(
          (e) =>
              !_deletedEventIds.contains(e.id) &&
              (f == FeedFilter.all || f == FeedFilter.event),
        )
        .toList();

    final entriesByDay =
        <int, List<({Object item, int sortMs, int priority, String id})>>{};

    // 同一天且具有相同 forkGroupId 的双路事件并排配对成 ForkedEventPair。
    final forkedByGroup = <String, List<RecordEvent>>{};
    for (final e in evs) {
      final fk = e.forkGroupId;
      if (fk != null && fk.isNotEmpty) {
        (forkedByGroup[fk] ??= []).add(e);
      }
    }
    final consumedForkIds = <String>{};
    for (final e in evs) {
      final fk = e.forkGroupId;
      if (fk != null && fk.isNotEmpty && (forkedByGroup[fk]?.length ?? 0) >= 2) {
        if (!consumedForkIds.add(fk)) continue;
        final pairList = List<RecordEvent>.of(forkedByGroup[fk]!)
          ..sort((a, b) {
            int weight(RecordEvent ev) => switch (ev.sourceLane) {
              'ble' => 3,
              'watch' => 2,
              'phone' => 1,
              _ => 0,
            };
            return weight(b).compareTo(weight(a));
          });
        RecordEvent? pairedLeft;
        RecordEvent? pairedRight;
        for (var i = 0; i < pairList.length && pairedLeft == null; i++) {
          for (var j = i + 1; j < pairList.length; j++) {
            if (pairList[i].dayOffset == pairList[j].dayOffset &&
                _canPairAsFork(pairList[i], pairList[j])) {
              pairedLeft = pairList[i];
              pairedRight = pairList[j];
              break;
            }
          }
        }
        if (pairedLeft != null && pairedRight != null) {
          (entriesByDay[pairedLeft.dayOffset] ??= []).add((
            item: ForkedEventPair(
              forkGroupId: fk,
              dayOffset: pairedLeft.dayOffset,
              time: pairedLeft.time,
              left: pairedLeft,
              right: pairedRight,
            ),
            sortMs: _eventSortMs(pairedLeft),
            priority: 1,
            id: 'fork-$fk',
          ));
          for (final extra in pairList) {
            if (extra.id == pairedLeft.id || extra.id == pairedRight.id) {
              continue;
            }
            (entriesByDay[extra.dayOffset] ??= []).add((
              item: extra,
              sortMs: _eventSortMs(extra),
              priority: 1,
              id: extra.id,
            ));
          }
        } else {
          for (final item in pairList) {
            (entriesByDay[item.dayOffset] ??= []).add((
              item: item,
              sortMs: _eventSortMs(item),
              priority: 1,
              id: item.id,
            ));
          }
        }
        continue;
      }
      (entriesByDay[e.dayOffset] ??= []).add((
        item: e,
        sortMs: _eventSortMs(e),
        priority: 1,
        id: e.id,
      ));
    }

    for (final s in sums) {
      final anchor = _summaryAnchor(s);
      (entriesByDay[anchor.dayOffset] ??= []).add((
        item: s,
        sortMs: anchor.endMs,
        priority: 0,
        id: s.id,
      ));
    }

    final byDay = <int, List<Object>>{};
    for (final entry in entriesByDay.entries) {
      final sorted = [...entry.value]
        ..sort((a, b) {
          final cmpMs = b.sortMs.compareTo(a.sortMs);
          if (cmpMs != 0) return cmpMs;
          final cmpPri = b.priority.compareTo(a.priority);
          if (cmpPri != 0) return cmpPri;
          return b.id.compareTo(a.id);
        });
      if (f == FeedFilter.summary) {
        byDay[entry.key] = [for (final x in sorted) x.item];
        continue;
      }
      final collapsed = <Object>[];
      var trivialRun = <RecordEvent>[];
      void flushTrivial() {
        if (trivialRun.isEmpty) return;
        if (_showTrivialClusters) {
          collapsed.add(
            RecordValueClassifier.buildClusterCard(entry.key, trivialRun),
          );
        }
        trivialRun = <RecordEvent>[];
      }

      for (final x in sorted) {
        final it = x.item;
        if (it is RecordEvent &&
            RecordValueClassifier.isLowValueForTimeline(
              it,
              hasActivePhotos: activePhotosForEvent(it).isNotEmpty,
            )) {
          trivialRun.add(it);
        } else {
          flushTrivial();
          collapsed.add(it);
        }
      }
      flushTrivial();
      byDay[entry.key] = collapsed;
    }

    // 隐藏或折叠静音记录时，附带照片仍可从当天「未归类图片」查看与归位。
    if (f == FeedFilter.all) {
      final excludedByDay = <int, List<EventPhoto>>{};
      for (final e in events) {
        final ex = photosForEvent(
          e,
        ).where((p) => _needsPhotoClassification(e, p)).toList();
        if (ex.isNotEmpty) {
          (excludedByDay[e.dayOffset] ??= []).addAll(ex);
        }
      }
      for (final entry in excludedByDay.entries) {
        final dayList = byDay[entry.key] ??= [];
        dayList.insert(
          0,
          UnclassifiedPhotosCard(
            dayOffset: entry.key,
            dayLabelText: dayLabel(entry.key),
            photos: entry.value,
          ),
        );
      }
    }

    final days = byDay.keys.where((d) => byDay[d]!.isNotEmpty).toList()..sort();
    final groups = <FeedGroup>[];
    final entries = <FeedListEntry>[];
    for (final d in days) {
      final label = dayLabel(d);
      final items = List<Object>.unmodifiable(byDay[d]!);
      groups.add(FeedGroup(label, items));
      entries.add(FeedDayHeaderEntry(dayOffset: d, dayLabel: label));
      for (var i = 0; i < items.length; i++) {
        entries.add(
          FeedItemEntry(
            item: items[i],
            first: i == 0,
            last: i == items.length - 1,
          ),
        );
      }
    }
    _cachedFeedKey = key;
    _cachedFeedGroups = List<FeedGroup>.unmodifiable(groups);
    _cachedFeedEntries = List<FeedListEntry>.unmodifiable(entries);
  }

  int _eventSortMs(RecordEvent e) {
    final segStart = segmentViews[e.id]?.segment.startAtMs;
    if (segStart != null && segStart > 0) return segStart;
    return _windowForEvent(e).startMs;
  }

  /// 总结卡的时间锚点：落在覆盖范围最新一条记录的结束时刻（对应时间点）。
  /// 找不到来源时回落到持久化 endAtMs，最后退回当前发起时刻。
  ({int dayOffset, int endMs}) _summaryAnchor(SummaryCard s) {
    final ids = s.srcIds.isNotEmpty
        ? s.srcIds
        : (s.state == SummaryState.pending ? selIds.toList() : const <String>[]);
    int? bestDay;
    int? bestEndMs;
    for (final id in ids) {
      final e = eventByIdOrNull(id);
      if (e == null || e.live) continue;
      final w = _windowForEvent(e);
      final end = math.max(w.endMs, w.startMs + 1);
      if (bestDay == null ||
          e.dayOffset < bestDay ||
          (e.dayOffset == bestDay && end > bestEndMs!)) {
        bestDay = e.dayOffset;
        bestEndMs = end;
      }
    }
    if (bestDay != null && bestEndMs != null) {
      return (dayOffset: bestDay, endMs: bestEndMs);
    }
    if (s.endAtMs != null && s.endAtMs! > 0) {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final dt = DateTime.fromMillisecondsSinceEpoch(s.endAtMs!);
      final d = DateTime(dt.year, dt.month, dt.day);
      return (
        dayOffset: today.difference(d).inDays.clamp(0, 3650),
        endMs: s.endAtMs!,
      );
    }
    final now = DateTime.now();
    final todayBase = DateTime(now.year, now.month, now.day);
    final mins = _minutesOfDay(s.time);
    return (
      dayOffset: 0,
      endMs: todayBase.add(Duration(minutes: mins)).millisecondsSinceEpoch + 1,
    );
  }

  /// 当前时间轴上自顶向下的全部可选记录 ID（用于滑动区间选择）。
  List<String> get selectableEventIds {
    final ordered = <String>[];
    final prevFilter = filter;
    // 在勾选模式下保持与展示完全一致；非勾选态也按 event 视图导出顺序。
    final groups = prevFilter == FeedFilter.summary
        ? const <FeedGroup>[]
        : feedGroups;
    for (final g in groups) {
      for (final item in g.items) {
        if (item is RecordEvent && !item.live) {
          ordered.add(item.id);
        }
      }
    }
    return ordered;
  }

  static int _minutesOfDay(String hhmm) {
    final parts = hhmm.split(':');
    if (parts.length != 2) return 0;
    return (int.tryParse(parts[0]) ?? 0) * 60 + (int.tryParse(parts[1]) ?? 0);
  }

  // ── 卡片展开/收起（互斥） ───────────────────────────────
  void tapCard(String id, {required bool isSummary}) {
    if (selMode) {
      if (!isSummary) toggleSel(id);
      return;
    }
    if (isSummary) {
      final s = summaryById(id);
      if (s == null || s.state != SummaryState.done) return; // 未完成/失败锁定
      // 总结没有「详情」可展开：点卡片直接进总结结果页
      openSum(id, fresh: true);
      return;
    }
    openCardId = openCardId == id ? null : id;
    notifyListeners();
  }

  void setFilter(FeedFilter f) {
    if (filter == f && activeAgentAppId == null) return;
    activeAgentAppId = null;
    filter = f;
    _invalidateFeedCache();
    notifyListeners();
  }

  void selectAgentApp(String appId) {
    if (tabsLocked) return;
    if (activeAgentAppId == appId) return;
    activeAgentAppId = appId;
    openCardId = null;
    notifyListeners();
  }

  // ── 勾选式总结 ─────────────────────────────────────────
  bool _canSelectForSummary(RecordEvent event) =>
      !event.live &&
      !_isHiddenSilentEvent(event) &&
      !RecordValueClassifier.isLowValueForTimeline(
        event,
        hasActivePhotos: activePhotosForEvent(event).isNotEmpty,
      );

  void startSummary() {
    _manualDaySelection = false;
    selMode = true;
    selIds.clear();
    selAnchorId = null;
    _selAnchorHistory.clear();
    activeQuickRange = null;
    openCardId = null;
    pend = SummaryCard(
      id: 'act${DateTime.now().millisecondsSinceEpoch}',
      time: nowHM(),
    );
    summaries = [pend!, ...summaries];
    _lockTabs(true);
  }

  void cancelSummary() {
    selMode = false;
    selAnchorId = null;
    _selAnchorHistory.clear();
    activeQuickRange = null;
    pend = null;
    // 取消只丢弃挂起的草稿卡，历史已完成的总结卡必须保留
    summaries = summaries
        .where((s) => s.state != SummaryState.pending)
        .toList();
    openCardId = null;
    _lockTabs(false);
  }

  void _lockTabs(bool lock) {
    tabsLocked = lock;
    if (lock) activeAgentAppId = null;
    filter = lock ? FeedFilter.event : FeedFilter.all;
    _invalidateFeedCache();
    notifyListeners();
  }

  bool inRange(RecordEvent e, String r) {
    if (!_canSelectForSummary(e)) return false;
    if (r == 'today') return e.dayOffset == 0;
    if (r == 'week') return e.dayOffset <= mondayOffset;
    final n = DateTime.now();
    final d = n.subtract(Duration(days: e.dayOffset));
    return d.month == n.month && d.year == n.year;
  }

  void selRange(String r) {
    _manualDaySelection = false;
    selAnchorId = null;
    _selAnchorHistory.clear();
    activeQuickRange = r;
    selIds
      ..clear()
      ..addAll(events.where((e) => inRange(e, r)).map((e) => e.id));
    _invalidateFeedCache();
    notifyListeners();
  }

  void selNone() {
    _manualDaySelection = false;
    activeQuickRange = null;
    selIds.clear();
    selAnchorId = null;
    _selAnchorHistory.clear();
    _invalidateFeedCache();
    notifyListeners();
  }

  void toggleSel(String id) {
    _manualDaySelection = false;
    final event = eventByIdOrNull(id);
    if (event == null || !_canSelectForSummary(event)) return;
    activeQuickRange = null;
    if (selIds.contains(id)) {
      selIds.remove(id);
      _selAnchorHistory.removeWhere((x) => x == id);
      if (selAnchorId == id) {
        selAnchorId = _selAnchorHistory.isEmpty ? null : _selAnchorHistory.last;
      }
    } else {
      selIds.add(id);
      _selAnchorHistory.removeWhere((x) => x == id);
      _selAnchorHistory.add(id);
      selAnchorId = id;
    }
    _invalidateFeedCache();
    notifyListeners();
  }

  ({int count, String targetTime})? previewRangeTo(String targetId) {
    final anchor = selAnchorId;
    if (!selMode || anchor == null || anchor == targetId) return null;
    final ordered = selectableEventIds;
    final aIdx = ordered.indexOf(anchor);
    final tIdx = ordered.indexOf(targetId);
    if (aIdx < 0 || tIdx < 0 || aIdx == tIdx) return null;
    final start = math.min(aIdx, tIdx);
    final end = math.max(aIdx, tIdx);
    final target = eventByIdOrNull(targetId);
    return (count: end - start + 1, targetTime: target?.time ?? '');
  }

  /// 把最近标记的起点 [selAnchorId] 到 [targetId] 之间的全部记录闭区间全选，并把锚点更新为 [targetId]。
  int selectRangeTo(String targetId) {
    final anchor = selAnchorId;
    if (!selMode || anchor == null) return 0;
    final ordered = selectableEventIds;
    final aIdx = ordered.indexOf(anchor);
    final tIdx = ordered.indexOf(targetId);
    if (aIdx < 0 || tIdx < 0) return 0;
    activeQuickRange = null;
    final start = math.min(aIdx, tIdx);
    final end = math.max(aIdx, tIdx);
    for (var i = start; i <= end; i++) {
      final id = ordered[i];
      selIds.add(id);
      _selAnchorHistory.removeWhere((x) => x == id);
      _selAnchorHistory.add(id);
    }
    selAnchorId = targetId;
    _invalidateFeedCache();
    notifyListeners();
    return end - start + 1;
  }

  int get selCount => _pickedSummaryEvents.length;

  Iterable<RecordEvent> get _pickedSummaryEvents =>
      events.where((e) => selIds.contains(e.id) && _canSelectForSummary(e));

  // ── 生成总结（真实链路） ────────────────────────────────
  /// 开始生成：卡片进入 generating，页面立即跳转到总结页展示进度。
  ///
  /// 真正的转写+大模型调用在后台跑；失败会落到 failed 态并给出可读原因，
  /// 用户可以重试或取消——不会出现"进度走完但内容是编的"。
  void genSummary() {
    final picked = _pickedSummaryEvents.toList();
    if (picked.isEmpty) return;
    selMode = false;
    selAnchorId = null;
    _selAnchorHistory.clear();
    activeQuickRange = null;
    final card = pend;
    if (card == null) return;
    _cancelledSummaryIds.remove(card.id);
    final endMs = picked.map((e) => _windowForEvent(e).endMs).reduce(math.max);
    final rangeLbl = _formatSummaryRangeLabel(picked);
    card
      ..state = SummaryState.generating
      ..progress = 0
      ..srcIds = picked.map((e) => e.id).toList()
      ..endAtMs = endMs
      ..rangeLabel = rangeLbl
      ..error = null;
    openCardId = card.id;
    _dataVersion++;
    _summaryPhotoCountCache.clear();
    _invalidateFeedCache();
    _lockTabs(false);
    navSub(RouteEntry('sum', card.id));
    _runGeneration(card, picked);
  }

  String _formatSummaryRangeLabel(List<RecordEvent> sources) {
    if (sources.isEmpty) return '';
    final ordered = sortEventsChronological(sources);
    final first = ordered.first;
    final last = ordered.last;
    final endDt = DateTime.fromMillisecondsSinceEpoch(
      _windowForEvent(last).endMs,
    );
    final endHm =
        '${endDt.hour.toString().padLeft(2, '0')}:'
        '${endDt.minute.toString().padLeft(2, '0')}';
    if (first.dayOffset == last.dayOffset) {
      return '${first.time}–$endHm';
    }
    return '${dayLabel(first.dayOffset)} ${first.time}–${dayLabel(last.dayOffset)} $endHm';
  }

  Future<void> _runGeneration(
    SummaryCard card,
    List<RecordEvent> sources, {
    SummaryCheckpoint? resumeFrom,
  }) async {
    final myEpoch = ++_genEpoch;
    _pausedSummaryIds.remove(card.id);
    _genProgress = resumeFrom?.progress ?? 0;
    _genStep = resumeFrom != null ? '从缓存上下文恢复总结…' : '解析来源内容…';
    _genTickHalfSeconds = 0;
    _genWatch = Stopwatch()..start();
    _genTicker?.cancel();
    // 每 500ms 刷新一次"已生成 N 秒"，只做展示计时，不伪造阶段推进
    _genTicker = Timer.periodic(const Duration(milliseconds: 500), (_) {
      _genTickHalfSeconds++;
      if (!_disposed) notifyListeners();
    });
    card
      ..pausedForBackground = false
      ..progress = (_genProgress * 100).clamp(0, 99)
      ..streamPreview = resumeFrom?.streamedText ?? '';
    _invalidateFeedCache();
    notifyListeners();

    final generator = _generator;
    try {
      if (generator == null) {
        throw const SummaryGenerationException('总结服务未就绪');
      }
      final draft = await generator.generate(
        sources,
        summaryId: card.id,
        resumeFrom: resumeFrom,
        routingOverride: summaryRoutingOverride,
        speakerResolver: displaySpeaker,
        knownSpeakerNames: voiceprintStore.preferredRosterNames(limit: 16),
        isCancelled: () =>
            _disposed ||
            _cancelledSummaryIds.contains(card.id) ||
            _genEpoch != myEpoch,
        isPaused: () => _pausedSummaryIds.contains(card.id),
        onRouteSelected: (label) {
          if (_disposed ||
              _cancelledSummaryIds.contains(card.id) ||
              _genEpoch != myEpoch) {
            return;
          }
          card.activeEngineLabel = label;
          notifyListeners();
        },
        onStreamDelta: (_, accumulated) {
          if (_disposed ||
              _cancelledSummaryIds.contains(card.id) ||
              _pausedSummaryIds.contains(card.id) ||
              _genEpoch != myEpoch ||
              summaryById(card.id) == null) {
            return;
          }
          card.streamPreview = accumulated;
          notifyListeners();
        },
        onProgress: (progress, step) {
          if (_disposed ||
              _cancelledSummaryIds.contains(card.id) ||
              _pausedSummaryIds.contains(card.id) ||
              _genEpoch != myEpoch ||
              summaryById(card.id) == null) {
            return;
          }
          _genProgress = progress.clamp(0, 1);
          _genStep = step;
          card.progress = _genProgress * 100;
          _invalidateFeedCache();
          notifyListeners();
        },
      );
      if (_disposed ||
          _cancelledSummaryIds.contains(card.id) ||
          _genEpoch != myEpoch ||
          summaryById(card.id) == null) {
        return;
      }
      final reconciledChanged = await reconcileVoiceprintsAndCluesForEvents(
        sources,
        extraClues: draft.speakerClues,
        notify: false,
      );
      if (_disposed ||
          _cancelledSummaryIds.contains(card.id) ||
          _genEpoch != myEpoch ||
          summaryById(card.id) == null) {
        return;
      }
      final resolvedTitle = reconciledChanged
          ? applySpeakerAliasesToText(draft.title, sources)
          : draft.title;
      final resolvedOverview = reconciledChanged
          ? applySpeakerAliasesToText(draft.overview, sources)
          : draft.overview;
      final resolvedPoints = reconciledChanged
          ? [
              for (final p in draft.points)
                InfoPoint(
                  applySpeakerAliasesToText(p.title, sources),
                  applySpeakerAliasesToText(p.detail, sources),
                  p.sources,
                ),
            ]
          : draft.points;
      final resolvedTodos = reconciledChanged
          ? [
              for (final t in draft.todos)
                applySpeakerAliasesToText(t, sources),
            ]
          : draft.todos;
      final resolvedFullText = reconciledChanged
          ? applySpeakerAliasesToText(draft.fullText, sources)
          : draft.fullText;
      final resolvedMarkdown = reconciledChanged
          ? applySpeakerAliasesToText(draft.markdown, sources)
          : draft.markdown;
      card
        ..state = SummaryState.done
        ..pausedForBackground = false
        ..streamPreview = ''
        ..progress = 100
        ..error = null
        ..title = resolvedTitle
        ..overview = resolvedOverview
        ..structure = draft.structure
        ..points = resolvedPoints
        ..todos = resolvedTodos
        ..markdown = resolvedMarkdown
        ..fullText = resolvedFullText
        ..endAtMs = sources.map((e) => _windowForEvent(e).endMs).reduce(math.max)
        ..rangeLabel = _formatSummaryRangeLabel(sources)
        ..subDesc = _describeSources(sources)
        ..srcDesc = sources
            .map((e) => '${dayLabel(e.dayOffset)} ${e.time} ${e.title}')
            .join('；');
      _dataVersion++;
      _summaryPhotoCountCache.clear();
      _invalidateFeedCache();
      _persist();
    } on SummaryPausedException catch (e) {
      if (_disposed ||
          _cancelledSummaryIds.contains(card.id) ||
          _genEpoch != myEpoch ||
          summaryById(card.id) == null) {
        return;
      }
      _genStep = '已暂停并缓存上下文，回到应用后可继续生成';
      card
        ..state = SummaryState.generating
        ..pausedForBackground = true
        ..streamPreview = e.checkpoint.streamedText
        ..progress = (e.checkpoint.progress * 100).clamp(0, 99);
      _dataVersion++;
      _invalidateFeedCache();
      _persist();
    } on Object catch (e) {
      if (_disposed ||
          _cancelledSummaryIds.contains(card.id) ||
          _genEpoch != myEpoch ||
          summaryById(card.id) == null) {
        return;
      }
      final message = e is SummaryGenerationException ? e.message : '生成失败：$e';
      // 失败不产出任何内容：卡片停在 failed，页面展示原因与重试入口
      card
        ..state = SummaryState.failed
        ..pausedForBackground = false
        ..error = message
        ..progress = 100;
      _dataVersion++;
      _invalidateFeedCache();
    } finally {
      if (_genEpoch == myEpoch) {
        _genTicker?.cancel();
        _genTicker = null;
        _genWatch?.stop();
      }
      if (!_disposed) notifyListeners();
    }
  }

  /// 切后台/失活时立即暂停在途总结生成并缓存上下文，防止 Metal/网络后台崩溃或丢失进度。
  Future<void> pauseGeneratingSummaryForBackground() async {
    SummaryCard? target;
    for (final s in summaries) {
      if (s.day == null &&
          s.state == SummaryState.generating &&
          !s.pausedForBackground) {
        target = s;
        break;
      }
    }
    if (target == null) return;
    _pausedSummaryIds.add(target.id);
    _genTicker?.cancel();
    _genTicker = null;
    _genWatch?.stop();
    target.pausedForBackground = true;
    _genStep = '已暂停并缓存上下文，回到应用后可继续生成';
    final cpStore = _checkpointStoreFor();
    if (cpStore != null) {
      final existing = await cpStore.load(target.id);
      await cpStore.save(
        SummaryCheckpoint(
          summaryId: target.id,
          srcIds: target.srcIds,
          completedBatchDigests:
              existing?.completedBatchDigests ?? const <String>[],
          totalBatches: existing?.totalBatches ?? 0,
          streamedText: target.streamPreview.isNotEmpty
              ? target.streamPreview
              : (existing?.streamedText ?? ''),
          progress: _genProgress.clamp(0, 0.99),
          step: _genStep,
          engineRoute: target.activeEngineLabel ?? existing?.engineRoute ?? 'cloud',
          pausedAtMs: DateTime.now().millisecondsSinceEpoch,
          pausedReason: 'background',
        ),
      );
    }
    if (!_disposed) notifyListeners();
  }

  /// 从缓存上下文继续生成被暂停的总结。
  Future<bool> resumePausedSummary([String? summaryId]) async {
    SummaryCard? target;
    if (summaryId != null && summaryId.isNotEmpty) {
      target = summaryById(summaryId);
    } else {
      for (final s in summaries) {
        if (s.state == SummaryState.generating && s.pausedForBackground) {
          target = s;
          break;
        }
      }
    }
    if (target == null ||
        target.day != null ||
        target.state != SummaryState.generating) {
      return false;
    }
    final cp = await _checkpointStoreFor()?.load(target.id);
    final ids = target.srcIds.isNotEmpty
        ? target.srcIds
        : (cp?.srcIds ?? const <String>[]);
    final sources = <RecordEvent>[
      for (final id in ids)
        if (eventByIdOrNull(id) != null) eventByIdOrNull(id)!,
    ];
    if (sources.isEmpty) return false;
    _cancelledSummaryIds.remove(target.id);
    unawaited(_runGeneration(target, sources, resumeFrom: cp));
    return true;
  }

  /// 取消正在生成中的总结卡：立即移除生成态卡片并弹栈返回，在途响应返回后自动忽略。
  void cancelGeneratingSummary([String? summaryId]) {
    final targetId =
        summaryId ??
        (pend?.state == SummaryState.generating ? pend?.id : stackTop?.id);
    if (targetId == null || targetId.isEmpty) return;
    final card = summaryById(targetId);
    if (card?.day != null || card?.state == SummaryState.done) return;
    _cancelledSummaryIds.add(targetId);
    _pausedSummaryIds.remove(targetId);
    unawaited(_checkpointStoreFor()?.remove(targetId));
    _genEpoch++;
    _genTicker?.cancel();
    _genTicker = null;
    _genWatch?.stop();
    summaries = [
      for (final s in summaries)
        if (s.id != targetId) s,
    ];
    if (pend?.id == targetId) pend = null;
    if (openCardId == targetId) openCardId = null;
    if (subStack.isNotEmpty &&
        stackTop?.type == 'sum' &&
        stackTop?.id == targetId) {
      subStack = subStack.sublist(0, subStack.length - 1);
    }
    _persist();
    notifyListeners();
  }

  /// 失败后重试：复用同一张卡。
  void retryGeneration(String summaryId) {
    final card = summaryById(summaryId);
    if (card == null || card.day != null || card.state != SummaryState.failed) {
      return;
    }
    final sources = <RecordEvent>[];
    for (final id in card.srcIds) {
      final e = eventByIdOrNull(id);
      if (e != null) sources.add(e);
    }
    if (sources.isEmpty) return;
    _cancelledSummaryIds.remove(card.id);
    card
      ..state = SummaryState.generating
      ..error = null
      ..progress = 0;
    _dataVersion++;
    _invalidateFeedCache();
    notifyListeners();
    _runGeneration(card, sources);
  }

  /// 放弃失败或已取消的总结卡（同步停止在途生成状态与计时器）。
  void dismissFailed(String summaryId) {
    final target = summaryById(summaryId);
    if (target?.day != null && target?.state == SummaryState.generating) return;
    _cancelledSummaryIds.add(summaryId);
    summaries = [
      for (final s in summaries)
        if (!(s.id == summaryId &&
            (s.state == SummaryState.failed ||
                s.state == SummaryState.generating)))
          s,
    ];
    if (pend?.id == summaryId) pend = null;
    if (openCardId == summaryId) openCardId = null;
    if (subStack.isNotEmpty && stackTop?.id == summaryId) {
      subStack = subStack.sublist(0, subStack.length - 1);
    }
    if (summaries.every((s) => s.state != SummaryState.generating)) {
      _genEpoch++;
      _genTicker?.cancel();
      _genTicker = null;
      _genWatch?.stop();
    }
    _persist();
    notifyListeners();
  }

  static String _describeSources(List<RecordEvent> sources) {
    if (sources.isEmpty) return '';
    final days = sources.map((e) => e.dayOffset).toSet().toList()..sort();
    if (days.length == 1) {
      final times =
          sources
              .map((e) => e.time.trim())
              .where((t) => t.isNotEmpty)
              .toList()
            ..sort();
      if (times.isEmpty) {
        return '${dayLabel(days.first)} · ${sources.length} 条记录';
      }
      if (times.first == times.last) {
        return '${dayLabel(days.first)} ${times.first} · ${sources.length} 条记录';
      }
      return '${dayLabel(days.first)} ${times.first}–${times.last} · ${sources.length} 条记录';
    }
    return '跨 ${dayLabel(days.last)} 至 ${dayLabel(days.first)} · ${sources.length} 条记录';
  }

  // 生成进度文案（真实计时 + 估算）
  int get genElapsedSeconds =>
      math.max(_genWatch?.elapsed.inSeconds ?? 0, _genTickHalfSeconds ~/ 2);
  String genElapsedText() => '已生成 $genElapsedSeconds 秒';
  String genEtaText() {
    final card = stackTop == null ? null : summaryById(stackTop!.id);
    final count = math.max(1, card?.srcIds.length ?? 1);
    final estimate = math.max(
      GenConst.minEstimateSeconds,
      count * GenConst.secondsPerSource,
    );
    final remain = estimate - genElapsedSeconds;
    if (remain <= 0) return '正在收尾整理…';
    return '预计还需 $remain 秒';
  }

  String genStepText() => _genStep.isEmpty ? '解析来源内容…' : _genStep;

  @override
  void dispose() {
    _disposed = true;
    _pullRefreshTimer?.cancel();
    _pullRefreshTimer = null;
    _genTicker?.cancel();
    voiceprintStore.removeListener(_onVoiceprintChanged);
    voiceprintStore.dispose();
    super.dispose();
  }

  // ── 说话人标记（局部确认并全局联动，未确认仍保留推测标识） ─────────────
  static bool isClusterSlotToken(String raw) {
    final s = raw.trim().replaceAll(RegExp(r'（推测）|\(推测\)'), '').trim();
    if (s.isEmpty || s == '—') return true;
    if (s == '未区分' || s == '说话人 未区分' || s == '无语音') return true;
    if (s.startsWith('说话人')) return true;
    return RegExp(r'^[A-Za-z0-9]{1,3}$').hasMatch(s);
  }

  static String normalizeSpeakerSlot(String raw) {
    var s = raw.trim();
    s = s.replaceAll(RegExp(r'（推测）|\(推测\)'), '').trim();
    if (s.isEmpty || s == '—') return '未区分';
    if (s == '未区分' || s == '说话人 未区分' || s == '无语音') return s;
    if (!isClusterSlotToken(s)) return s;
    if (s.startsWith('说话人 ')) return s;
    if (s.startsWith('说话人')) {
      final rest = s.substring(3).trim();
      return rest.isEmpty ? '未区分' : '说话人 $rest';
    }
    return '说话人 $s';
  }

  static bool isUnclusteredSpeaker(String slot) =>
      slot.isEmpty || slot == '未区分' || slot == '说话人 未区分' || slot == '无语音';

  String _sessionKeyForEvent(RecordEvent event) {
    final ses = segmentViewFor(event.id)?.file.session.trim() ?? '';
    return ses.isNotEmpty ? ses : 'event:${event.id}';
  }

  /// 为指定对话行追溯底层声纹簇编号（「说话人 N」）。
  ///
  /// 即使转录管线已将高置信度身份（如「老陈」）直接写入 turn.spk / utterance.speakerLabel，
  /// 仍可从 SegmentView 的 utterance.speakerCluster 还原原始声纹簇槽位以支持单段解绑与纠偏。
  String _resolveClusterSlotForTurn(
    RecordEvent event,
    int turnIndex,
    String rawSpeaker,
  ) {
    final norm = normalizeSpeakerSlot(rawSpeaker);
    if (isClusterSlotToken(rawSpeaker) && !isUnclusteredSpeaker(norm)) {
      return norm;
    }
    final view = segmentViewFor(event.id);
    if (view != null) {
      final turns = view.turns;
      if (turnIndex >= 0 && turnIndex < turns.length) {
        final srcIds = turns[turnIndex].srcUtteranceIds;
        if (srcIds.isNotEmpty) {
          for (final utt in view.utterances) {
            final c = utt.speakerCluster;
            if (srcIds.contains(utt.id) && c != null && c >= 0) {
              return '说话人 ${c + 1}';
            }
          }
        }
      }
      if (event.dialog.isEmpty &&
          turnIndex >= 0 &&
          turnIndex < view.utterances.length) {
        final c = view.utterances[turnIndex].speakerCluster;
        if (c != null && c >= 0) return '说话人 ${c + 1}';
      }
    }
    return norm;
  }

  String? speakerAliasFor(
    RecordEvent event,
    String rawSpeaker, {
    int? turnIndex,
  }) {
    final slot = turnIndex != null
        ? _resolveClusterSlotForTurn(event, turnIndex, rawSpeaker)
        : normalizeSpeakerSlot(rawSpeaker);
    if (isUnclusteredSpeaker(slot)) return null;
    final sesKey = _sessionKeyForEvent(event);
    if (voiceprintStore.isDetached(
      session: sesKey,
      speakerSlot: slot,
      eventId: event.id,
      rawName: rawSpeaker,
    )) {
      return null;
    }
    final byEvent = _speakerAliases['event:${event.id}:$slot'];
    if (byEvent != null && byEvent.trim().isNotEmpty) {
      return byEvent.trim();
    }
    final view = segmentViewFor(event.id);
    if (view != null && view.file.session.isNotEmpty) {
      final bySession = _speakerAliases['session:${view.file.session}:$slot'];
      if (bySession != null && bySession.trim().isNotEmpty) {
        return bySession.trim();
      }
    }
    return null;
  }

  /// 对外展示名：用户已确认标记则返回确认后的称呼（不带推测），未标记簇保留「（推测）」。
  String displaySpeaker(
    RecordEvent event,
    String rawSpeaker, {
    bool includeGuessSuffix = true,
  }) {
    final clean = rawSpeaker
        .trim()
        .replaceAll(RegExp(r'（推测）|\(推测\)'), '')
        .trim();
    final slot = normalizeSpeakerSlot(rawSpeaker);
    if (isUnclusteredSpeaker(slot)) return slot;
    final sesKey = _sessionKeyForEvent(event);
    if (voiceprintStore.isDetached(
      session: sesKey,
      speakerSlot: slot,
      eventId: event.id,
      rawName: clean,
    )) {
      if (isClusterSlotToken(slot) && !isUnclusteredSpeaker(slot)) {
        return includeGuessSuffix ? '$slot（推测）' : slot;
      }
      return includeGuessSuffix ? '说话人（推测）' : '说话人';
    }
    final alias = speakerAliasFor(event, slot);
    if (alias != null && alias.isNotEmpty) return alias;
    if (!isClusterSlotToken(clean)) return clean;
    return includeGuessSuffix ? '$slot（推测）' : slot;
  }

  /// 逐句展示说话人名称（优先单句覆盖 `turn:<eventId>:<turnIdx>`，次优先会话/记录槽位映射）。
  String displayTurnSpeaker(
    RecordEvent event,
    int turnIndex,
    String rawSpeaker, {
    bool includeGuessSuffix = true,
  }) {
    final override = _turnSpeakerOverrides['turn:${event.id}:$turnIndex'];
    if (override != null && override.trim().isNotEmpty) {
      return override.trim();
    }
    final slot = _resolveClusterSlotForTurn(event, turnIndex, rawSpeaker);
    final sesKey = _sessionKeyForEvent(event);
    if (voiceprintStore.isDetached(
      session: sesKey,
      speakerSlot: slot,
      eventId: event.id,
      rawName: rawSpeaker,
    )) {
      if (isClusterSlotToken(slot) && !isUnclusteredSpeaker(slot)) {
        return includeGuessSuffix ? '$slot（推测）' : slot;
      }
      return includeGuessSuffix ? '说话人（推测）' : '说话人';
    }
    final alias = speakerAliasFor(event, slot, turnIndex: turnIndex);
    if (alias != null && alias.isNotEmpty) return alias;
    return displaySpeaker(
      event,
      rawSpeaker,
      includeGuessSuffix: includeGuessSuffix,
    );
  }

  bool hasTurnOverridesFor(Iterable<RecordEvent> targets) {
    final ids = {for (final e in targets) e.id};
    for (final k in _turnSpeakerOverrides.keys) {
      for (final id in ids) {
        if (k.startsWith('turn:$id:')) return true;
      }
    }
    return false;
  }

  /// 统计同一记录（及同会话）中其余同类待批量同步修改的发言条数（用于「同改其余 xxx 处」）。
  int countOtherMatchingTurns(
    RecordEvent event,
    int turnIndex,
    String rawSpeaker,
  ) {
    final targetSlot = normalizeSpeakerSlot(rawSpeaker);
    final view = segmentViewFor(event.id);
    final sessionId = view?.file.session.trim() ?? '';
    final candidateEvents = <RecordEvent>[];
    if (!isUnclusteredSpeaker(targetSlot) && sessionId.isNotEmpty) {
      for (final e in events) {
        final evView = segmentViewFor(e.id);
        if (e.id == event.id ||
            (evView != null && evView.file.session.trim() == sessionId)) {
          candidateEvents.add(e);
        }
      }
    } else {
      candidateEvents.add(event);
    }

    var count = 0;
    for (final e in candidateEvents) {
      final turns = e.dialog.isNotEmpty ? e.dialog : e.raw;
      for (var i = 0; i < turns.length; i++) {
        if (e.id == event.id && i == turnIndex) continue;
        final tSlot = normalizeSpeakerSlot(turns[i].spk);
        if (isUnclusteredSpeaker(targetSlot)) {
          final over = _turnSpeakerOverrides['turn:${e.id}:$i'];
          if (isUnclusteredSpeaker(tSlot) &&
              (over == null || over.trim().isEmpty)) {
            count++;
          }
        } else if (tSlot == targetSlot) {
          count++;
        }
      }
    }
    return count;
  }

  static final RegExp _vocativePattern = RegExp(
    r'(?:^|[，,。！？!\s])(老[\u4e00-\u9fff]|小[\u4e00-\u9fff]|[\u4e00-\u9fff]{1,2}[总哥姐叔伯姨]|[\u4e00-\u9fff]{2,3})[，,]\s*(?:你|您|咱|咱们|请|看|说|讲|来|帮|觉得|同意|明天|今天|这|那)',
  );
  static const _vocativeStopWords = {
    '自己',
    '大家',
    '各位',
    '同学',
    '老师',
    '同事',
    '客户',
    '谢谢',
    '好的',
    '可以',
    '没有',
    '不是',
    '觉得',
    '同意',
    '那个',
    '这个',
  };

  /// 查询指定记录与说话人槽位的待确认候选建议（优先持久化建议，其次本地确定性语义分析）。
  SpeakerCandidateSuggestion? speakerSuggestionFor(
    RecordEvent event,
    String rawSpeaker, {
    int? turnIndex,
  }) {
    final slot = turnIndex != null
        ? _resolveClusterSlotForTurn(event, turnIndex, rawSpeaker)
        : normalizeSpeakerSlot(rawSpeaker);
    if (isUnclusteredSpeaker(slot) || !isClusterSlotToken(slot)) return null;
    if (speakerAliasFor(event, slot, turnIndex: turnIndex) != null) {
      return null;
    }
    final sesKey = _sessionKeyForEvent(event);
    if (voiceprintStore.isDetached(
      session: sesKey,
      speakerSlot: slot,
      eventId: event.id,
      rawName: rawSpeaker,
    )) {
      return null;
    }

    final stored = voiceprintStore.suggestionFor(
      session: sesKey,
      speakerSlot: slot,
    );
    if (stored != null &&
        !voiceprintStore.isSuggestionDismissed(
          session: sesKey,
          speakerSlot: slot,
          candidateName: stored.candidateName,
        )) {
      return stored;
    }

    final turns = event.dialog.isNotEmpty ? event.dialog : event.raw;
    if (turns.isEmpty) return null;
    final clues = SemanticSpeakerClueExtractor.extractFromTurnLines(
      turns,
      knownNames: voiceprintStore.preferredRosterNames(limit: 40).toSet(),
      eventId: event.id,
    );
    SemanticSpeakerClue? best;
    for (final c in clues) {
      if (c.speakerSlot != slot) continue;
      if (voiceprintStore.isSuggestionDismissed(
        session: sesKey,
        speakerSlot: slot,
        candidateName: c.candidateName,
      )) {
        continue;
      }
      if (best == null || c.confidence > best.confidence) {
        best = c;
      }
    }
    if (best == null) return null;
    return SpeakerCandidateSuggestion(
      session: sesKey,
      speakerSlot: slot,
      candidateName: best.candidateName,
      confidence: best.confidence,
      source: SpeakerSuggestionSource.semantic,
      reason: best.evidence,
      semanticScore: best.confidence,
      updatedAtMs: 0,
    );
  }

  /// 未确认声纹簇的轻提示标签后缀用候选名（若本句/本槽已明确命名则不显示）。
  String? pendingCandidateNameForEventSlot(
    RecordEvent event,
    String rawSpeaker, {
    int? turnIndex,
  }) {
    final slot = turnIndex != null
        ? _resolveClusterSlotForTurn(event, turnIndex, rawSpeaker)
        : normalizeSpeakerSlot(rawSpeaker);
    if (!isClusterSlotToken(slot) || isUnclusteredSpeaker(slot)) return null;
    final resolved = turnIndex != null
        ? displayTurnSpeaker(
            event,
            turnIndex,
            rawSpeaker,
            includeGuessSuffix: false,
          )
        : displaySpeaker(event, rawSpeaker, includeGuessSuffix: false);
    if (!isClusterSlotToken(resolved)) return null;
    return speakerSuggestionFor(
      event,
      slot,
      turnIndex: turnIndex,
    )?.candidateName;
  }

  /// 收集一组记录内所有待一键确认的「说话人 N → 疑似称呼」条目标签。
  List<
    ({
      RecordEvent event,
      SpeakerCandidateSuggestion suggestion,
      String sampleQuote,
    })
  >
  pendingSpeakerSuggestionsFor(Iterable<String> eventIds) {
    final out =
        <
          ({
            RecordEvent event,
            SpeakerCandidateSuggestion suggestion,
            String sampleQuote,
          })
        >[];
    final seenEventSlots = <String>{};
    for (final eid in eventIds) {
      final event = eventByIdOrNull(eid);
      if (event == null) continue;
      final turns = event.dialog.isNotEmpty ? event.dialog : event.raw;
      final sesKey = _sessionKeyForEvent(event);

      final genericSlots = <String>{};
      final quotesBySlot = <String, String>{};
      for (var i = 0; i < turns.length; i++) {
        final t = turns[i];
        final resolved = displayTurnSpeaker(
          event,
          i,
          t.spk,
          includeGuessSuffix: false,
        );
        final norm = normalizeSpeakerSlot(resolved);
        if (!isClusterSlotToken(norm) || isUnclusteredSpeaker(norm)) continue;
        genericSlots.add(norm);
        quotesBySlot.putIfAbsent(norm, () => t.text.trim());
      }

      // 同时纳入存储于 VoiceprintLibraryStore 的跨段建议
      for (final s in voiceprintStore.suggestionsForSession(sesKey)) {
        if (genericSlots.contains(s.speakerSlot) || turns.isEmpty) {
          genericSlots.add(s.speakerSlot);
        }
      }

      for (final slot in genericSlots) {
        final key = '${event.id}|$slot';
        if (!seenEventSlots.add(key)) continue;
        final sug = speakerSuggestionFor(event, slot);
        if (sug == null) continue;
        out.add((
          event: event,
          suggestion: sug,
          sampleQuote: quotesBySlot[slot] ?? '',
        ));
      }
    }
    out.sort(
      (a, b) => b.suggestion.confidence.compareTo(a.suggestion.confidence),
    );
    return out;
  }

  String? speakerSuggestionReasonFor(
    RecordEvent event,
    int turnIndex,
    String rawSpeaker,
  ) {
    return speakerSuggestionFor(
      event,
      rawSpeaker,
      turnIndex: turnIndex,
    )?.reason;
  }

  /// 为快捷命名浮层推断「可能为：XXX」候选名（联合声纹+语义建议 > 端侧声纹弱匹配 > 相邻对话上下文称呼）。
  String? speakerHintFor(RecordEvent event, int turnIndex, String rawSpeaker) {
    final suggestion = speakerSuggestionFor(
      event,
      rawSpeaker,
      turnIndex: turnIndex,
    );
    if (suggestion != null && suggestion.candidateName.trim().isNotEmpty) {
      return suggestion.candidateName.trim();
    }

    final slot = normalizeSpeakerSlot(rawSpeaker);
    final view = segmentViewFor(event.id);
    if (view != null && !isUnclusteredSpeaker(slot)) {
      final sesKey = view.file.session.isNotEmpty
          ? view.file.session
          : view.file.id;
      final vpHint = voiceprintStore.fuzzyHintFor(
        session: sesKey,
        speakerSlot: slot,
      );
      if (vpHint != null && vpHint.trim().isNotEmpty) {
        return vpHint.trim();
      }
    }

    final turns = event.dialog.isNotEmpty ? event.dialog : event.raw;
    if (turnIndex < 0 || turnIndex >= turns.length) return null;
    final direct = _contextualSpeakerHint(turns, turnIndex);
    if (direct != null) return direct;

    // 同一声纹簇在同一段对话中若此前或随后存在称呼/自报家门线索，整簇共享弱提示
    if (!isUnclusteredSpeaker(slot)) {
      for (var i = 0; i < turns.length; i++) {
        if (i == turnIndex) continue;
        if (normalizeSpeakerSlot(turns[i].spk) != slot) continue;
        final hint = _contextualSpeakerHint(turns, i);
        if (hint != null) return hint;
      }
    }
    return null;
  }

  static String? _contextualSpeakerHint(List<TurnLine> turns, int index) {
    final currentText = turns[index].text;
    final selfMatch = RegExp(
      r'我是([\u4e00-\u9fffA-Za-z]{2,4})(?:[，,。！？\s]|$)',
    ).firstMatch(currentText);
    if (selfMatch != null) {
      final name = (selfMatch.group(1) ?? '').trim();
      if (name.isNotEmpty && !_vocativeStopWords.contains(name)) return name;
    }
    if (index > 0) {
      final prev = turns[index - 1];
      final m = _vocativePattern.firstMatch(prev.text);
      if (m != null) {
        final cand = (m.group(1) ?? '').trim();
        if (cand.isNotEmpty && !_vocativeStopWords.contains(cand)) {
          return cand;
        }
      }
    }
    return null;
  }

  void setPendingMergedBubbleTurns(
    String eventId,
    int firstTurnIndex,
    List<int> turnIndices,
  ) {
    _pendingMergedBubbleTurns = (
      eventId: eventId,
      firstTurnIndex: firstTurnIndex,
      turnIndices: List<int>.unmodifiable(turnIndices),
    );
    _onAliasesMutated();
  }

  void clearPendingMergedBubbleTurns() {
    _pendingMergedBubbleTurns = null;
    _onAliasesMutated();
  }

  /// 快捷命名：支持仅改本句（或本合并气泡） / 同改其余同类说话人，以及记住声纹（入常用 5 槽位或人物库并回溯历史会话声纹）与记录最近使用名称。
  Future<({bool saved, bool frequentFull, PersonVoiceProfile? profile})>
  applyQuickSpeakerNaming({
    required RecordEvent event,
    required int turnIndex,
    required String rawSpeaker,
    required String newName,
    bool rememberVoiceprint = true,
    bool applyToOtherMatching = true,
    List<int>? mergedTurnIndices,
    List<double>? sampleEmbedding,
    String? sampleDeviceLabel,
    String? sampleSceneLabel,
    bool captureUndoSnapshot = true,
  }) async {
    final clean = newName.trim();
    if (clean.isEmpty) {
      return (saved: false, frequentFull: false, profile: null);
    }

    final undoBeforeAliases = captureUndoSnapshot
        ? Map<String, String>.of(_speakerAliases)
        : null;
    final undoBeforeTurns = captureUndoSnapshot
        ? Map<String, String>.of(_turnSpeakerOverrides)
        : null;
    final undoBeforeVp = captureUndoSnapshot
        ? voiceprintStore.exportJson()
        : null;

    final pendingBubble = _pendingMergedBubbleTurns;
    final effectiveBubbleTurns =
        mergedTurnIndices ??
        ((pendingBubble != null &&
                pendingBubble.eventId == event.id &&
                pendingBubble.firstTurnIndex == turnIndex)
            ? pendingBubble.turnIndices
            : null);

    final slot = _resolveClusterSlotForTurn(event, turnIndex, rawSpeaker);
    final view = segmentViewFor(event.id);
    final sesKey = _sessionKeyForEvent(event);
    voiceprintStore.recordRecentName(clean, notify: false);

    if (!applyToOtherMatching) {
      if (effectiveBubbleTurns != null && effectiveBubbleTurns.isNotEmpty) {
        for (final idx in effectiveBubbleTurns) {
          _turnSpeakerOverrides['turn:${event.id}:$idx'] = clean;
        }
      } else {
        _turnSpeakerOverrides['turn:${event.id}:$turnIndex'] = clean;
      }
    } else if (!isUnclusteredSpeaker(slot)) {
      voiceprintStore.clearDetachedSlot(
        session: sesKey,
        speakerSlot: slot,
        eventId: event.id,
        notify: false,
      );
      voiceprintStore.clearSuggestion(
        session: sesKey,
        speakerSlot: slot,
        notify: false,
      );
      _turnSpeakerOverrides['turn:${event.id}:$turnIndex'] = clean;
      final sesId = view?.file.session.trim() ?? '';
      final targets = <RecordEvent>[
        for (final e in events)
          if (e.id == event.id ||
              (sesId.isNotEmpty &&
                  segmentViewFor(e.id)?.file.session.trim() == sesId))
            e,
      ];
      if (!targets.any((e) => e.id == event.id)) targets.add(event);
      for (final e in targets) {
        final eSes = _sessionKeyForEvent(e);
        voiceprintStore.clearDetachedSlot(
          session: eSes,
          speakerSlot: slot,
          eventId: e.id,
          notify: false,
        );
        voiceprintStore.clearSuggestion(
          session: eSes,
          speakerSlot: slot,
          notify: false,
        );
        _turnSpeakerOverrides.removeWhere((k, _) {
          if (!k.startsWith('turn:${e.id}:')) return false;
          final idx = int.tryParse(k.split(':').last);
          if (idx == null) return false;
          final turns = e.dialog.isNotEmpty ? e.dialog : e.raw;
          if (idx < 0 || idx >= turns.length) return false;
          return _resolveClusterSlotForTurn(e, idx, turns[idx].spk) == slot;
        });
        _turnSpeakerOverrides['turn:${event.id}:$turnIndex'] = clean;
        if (view != null && sesId.isNotEmpty) {
          _speakerAliases['session:$sesId:$slot'] = clean;
        }
        _speakerAliases['event:${e.id}:$slot'] = clean;
      }
    } else {
      final turns = event.dialog.isNotEmpty ? event.dialog : event.raw;
      for (var i = 0; i < turns.length; i++) {
        if (i == turnIndex ||
            (isUnclusteredSpeaker(normalizeSpeakerSlot(turns[i].spk)) &&
                (_turnSpeakerOverrides['turn:${event.id}:$i'] ?? '')
                    .trim()
                    .isEmpty)) {
          _turnSpeakerOverrides['turn:${event.id}:$i'] = clean;
        }
      }
    }

    PersonVoiceProfile? savedProfile;
    var frequentFull = false;
    final retroSyncedEventIds = <String>{};
    if (rememberVoiceprint) {
      var centroid = sampleEmbedding;
      SpeakerProfileStore? pStore;
      if (_recordingStore != null) {
        try {
          pStore = SpeakerProfileStore(root: await _recordingStore!.root());
        } on Object {
          pStore = null;
        }
      }
      if ((centroid == null || centroid.isEmpty) &&
          view != null &&
          pStore != null &&
          view.file.session.isNotEmpty &&
          !isUnclusteredSpeaker(slot)) {
        final matchNum = RegExp(r'(\d+)$').firstMatch(slot);
        final clusterIdx = matchNum != null
            ? (int.tryParse(matchNum.group(1)!) ?? 1) - 1
            : 0;
        try {
          final set = await pStore.load(view.file.session);
          centroid = set.byIndex(clusterIdx)?.centroid;
        } on Object {
          // 离线/单测无声纹文件时不阻塞文本命名保存
        }
      }
      final existing = voiceprintStore.findByName(clean);
      final hadSlot = existing?.isInFrequentSlot ?? false;
      final devLabel =
          sampleDeviceLabel ??
          view?.file.resolvedSourceDeviceLabel ??
          event.sourceDeviceLabel ??
          '录音卡';
      final srcLane = view?.file.resolvedSourceLane.code ?? event.sourceLane;
      final scene = sampleSceneLabel ?? event.title;
      if (centroid != null && centroid.isNotEmpty) {
        voiceprintStore.observeChannelEmbedding(
          centroid,
          deviceLabel: devLabel,
          sourceLane: srcLane,
          sceneLabel: scene,
          notify: false,
        );
      }
      savedProfile = voiceprintStore.upsertPersonAndSample(
        name: clean,
        embedding: centroid,
        deviceLabel: devLabel,
        sourceLane: srcLane,
        sceneLabel: scene,
        preferFrequentSlot: true,
        notify: false,
      );
      if (!hadSlot && !savedProfile.isInFrequentSlot) {
        frequentFull = true;
      }

      // 全库跨设备回溯历史会话声纹质心（Margin + AS-Norm + 通道自适应；每会话最多 1-to-1 指认最佳簇）
      if (pStore != null &&
          savedProfile.samples.any((s) => s.embedding.isNotEmpty)) {
        final curSes = view?.file.session.trim() ?? '';
        final candidateSessions = <String>{
          for (final f in recordingFiles)
            if (f.session.trim().isNotEmpty) f.session.trim(),
          for (final v in segmentViews.values)
            if (v.file.session.trim().isNotEmpty) v.file.session.trim(),
        };
        for (final otherSes in candidateSessions) {
          if (!applyToOtherMatching && otherSes == curSes) continue;
          try {
            final otherSet = await pStore.load(otherSes);
            if (otherSet.profiles.isEmpty) continue;
            final otherEvents = [
              for (final ev in events)
                if (segmentViewFor(ev.id)?.file.session.trim() == otherSes) ev,
            ];
            final firstOtherView = otherEvents.isNotEmpty
                ? segmentViewFor(otherEvents.first.id)
                : null;
            final oDev =
                firstOtherView?.file.resolvedSourceDeviceLabel ??
                (otherEvents.isNotEmpty
                    ? otherEvents.first.sourceDeviceLabel
                    : null) ??
                otherSet.deviceLabel;
            final oLane =
                firstOtherView?.file.resolvedSourceLane.code ??
                (otherEvents.isNotEmpty
                    ? otherEvents.first.sourceLane
                    : null);
            final oScene = otherEvents.isNotEmpty
                ? otherEvents.first.title
                : '录音';

            final oChannelKey = VoiceChannel.normalizeChannelKey(
              oDev,
              sourceLane: oLane,
              sceneLabel: oScene,
            );
            if (_observedChannelKeys.add('$otherSes|$oChannelKey')) {
              for (final sp in otherSet.profiles) {
                if (sp.centroid.isEmpty) continue;
                voiceprintStore.observeChannelEmbedding(
                  sp.centroid,
                  deviceLabel: oDev,
                  sourceLane: oLane,
                  sceneLabel: oScene,
                  notify: false,
                );
              }
            }

            // 查找本会话内对 clean 匹配分最高的单一簇（1-to-1 互斥，避免跨人污染）
            ({String slot, VoiceprintMatchEvaluation eval, VoiceprintCandidateScore top})?
                bestCluster;
            for (final sp in otherSet.profiles) {
              if (sp.centroid.isEmpty) continue;
              final otherSlot = '说话人 ${sp.index + 1}';
              if (otherSes == curSes && otherSlot == slot) continue;
              if (voiceprintStore.isDetached(
                session: otherSes,
                speakerSlot: otherSlot,
              )) {
                continue;
              }
              final existingSesAlias =
                  (_speakerAliases['session:$otherSes:$otherSlot'] ?? '')
                      .trim();
              if (existingSesAlias.isNotEmpty && existingSesAlias != clean) {
                continue;
              }
              final peerCentroids = [
                for (final peer in otherSet.profiles)
                  if (peer.index != sp.index && peer.centroid.isNotEmpty)
                    peer.centroid,
              ];
              final eval = voiceprintStore.matchAllProfiles(
                sp.centroid,
                deviceLabel: oDev,
                sourceLane: oLane,
                sceneLabel: oScene,
                speechMs: sp.speechMs,
                sessionPeerCentroids: peerCentroids,
              );
              final topCand =
                  eval.candidates.isNotEmpty ? eval.candidates.first : null;
              if (topCand == null || topCand.profile.name.trim() != clean) {
                continue;
              }
              if (bestCluster == null ||
                  topCand.effectiveScore >
                      bestCluster.top.effectiveScore) {
                bestCluster = (slot: otherSlot, eval: eval, top: topCand);
              }
            }
            if (bestCluster == null) continue;
            final otherSlot = bestCluster.slot;
            final eval = bestCluster.eval;
            final topCand = bestCluster.top;
            final bestScore = topCand.effectiveScore;
            final autoConfirmed =
                eval.confirmed != null && eval.confirmed!.name.trim() == clean;
            if (autoConfirmed ||
                (bestScore >= 0.72 &&
                    (eval.margin >= 0.05 || eval.candidates.length == 1))) {
              if (!voiceprintStore.isDetached(
                session: otherSes,
                speakerSlot: otherSlot,
              )) {
                _speakerAliases['session:$otherSes:$otherSlot'] = clean;
              }
              for (final ev in otherEvents) {
                if (voiceprintStore.isDetached(
                  session: otherSes,
                  speakerSlot: otherSlot,
                  eventId: ev.id,
                  rawName: clean,
                )) {
                  continue;
                }
                final prevEvAlias =
                    (_speakerAliases['event:${ev.id}:$otherSlot'] ?? '').trim();
                if (prevEvAlias.isNotEmpty && prevEvAlias != clean) continue;
                if (prevEvAlias != clean && ev.id != event.id) {
                  retroSyncedEventIds.add(ev.id);
                }
                _speakerAliases['event:${ev.id}:$otherSlot'] = clean;
              }
              voiceprintStore.clearSuggestion(
                session: otherSes,
                speakerSlot: otherSlot,
                notify: false,
              );
            } else if (bestScore >= 0.44 &&
                !voiceprintStore.isSuggestionDismissed(
                  session: otherSes,
                  speakerSlot: otherSlot,
                  candidateName: clean,
                )) {
              final rDev = VoiceChannel.readableDeviceLabel(
                oDev,
                sourceLane: oLane,
                sceneLabel: oScene,
              );
              voiceprintStore.recordCandidateSuggestion(
                SpeakerCandidateSuggestion(
                  session: otherSes,
                  speakerSlot: otherSlot,
                  candidateName: clean,
                  confidence: bestScore.clamp(0.45, 0.79),
                  source: SpeakerSuggestionSource.voiceprint,
                  reason:
                      '${topCand.sameChannel ? "同设备" : "跨设备($rDev)"}声纹相似度 ${(bestScore * 100).round()}%',
                  acousticScore: bestScore,
                  margin: eval.margin,
                  channelKey: oChannelKey,
                  deviceLabel: rDev,
                ),
                notify: false,
              );
              voiceprintStore.recordFuzzyHint(
                session: otherSes,
                speakerSlot: otherSlot,
                candidateName: clean,
                notify: false,
              );
            }
          } on Object {
            // 忽略单个损坏会话档案
          }
        }
      }
    }

    if (captureUndoSnapshot &&
        undoBeforeAliases != null &&
        undoBeforeTurns != null &&
        undoBeforeVp != null) {
      _lastNamingUndo = _SpeakerNamingUndoSnapshot(
        previousAliases: undoBeforeAliases,
        previousTurnOverrides: undoBeforeTurns,
        previousVoiceprintJson: undoBeforeVp,
        retroSyncedEventCount: retroSyncedEventIds.length,
      );
    }

    if (_disposed) {
      return (saved: false, frequentFull: false, profile: savedProfile);
    }
    _onAliasesMutated();
    _persist();
    notifyListeners();
    return (saved: true, frequentFull: frequentFull, profile: savedProfile);
  }

  /// 撤销最近一次「声纹确认 + 历史自动回填」（供 SnackBar 1-Tap 撤销）。
  bool undoLastSpeakerNaming() {
    final snap = _lastNamingUndo;
    if (snap == null) return false;
    _speakerAliases
      ..clear()
      ..addAll(snap.previousAliases);
    _turnSpeakerOverrides
      ..clear()
      ..addAll(snap.previousTurnOverrides);
    voiceprintStore.restoreJson(snap.previousVoiceprintJson, notify: false);
    _lastNamingUndo = null;
    if (_disposed) return false;
    _onAliasesMutated();
    _persist();
    notifyListeners();
    return true;
  }

  /// 一键确认单条声纹/语义推荐：写回当前与同会话、入库对应通道质心，并自动回溯历史录音。
  Future<({bool saved, int retroSyncedCount})> confirmSpeakerSuggestion({
    required RecordEvent event,
    required SpeakerCandidateSuggestion suggestion,
  }) async {
    final turns = event.dialog.isNotEmpty ? event.dialog : event.raw;
    var firstIdx = 0;
    var rawSpk = suggestion.speakerSlot;
    for (var i = 0; i < turns.length; i++) {
      final slot = _resolveClusterSlotForTurn(event, i, turns[i].spk);
      if (slot == suggestion.speakerSlot) {
        firstIdx = i;
        rawSpk = turns[i].spk;
        break;
      }
    }
    final res = await applyQuickSpeakerNaming(
      event: event,
      turnIndex: firstIdx,
      rawSpeaker: rawSpk,
      newName: suggestion.candidateName,
      rememberVoiceprint: true,
      applyToOtherMatching: true,
    );
    return (saved: res.saved, retroSyncedCount: lastRetroSyncedEventCount);
  }

  /// 一键确认当前卡片/记录内全部候选建议（保留单一撤销点以便一键回退整批）。
  Future<({int confirmedCount, int retroSyncedCount})>
  confirmAllSpeakerSuggestions(
    List<
      ({
        RecordEvent event,
        SpeakerCandidateSuggestion suggestion,
        String sampleQuote,
      })
    >
    items,
  ) async {
    if (items.isEmpty) return (confirmedCount: 0, retroSyncedCount: 0);
    final beforeAliases = Map<String, String>.of(_speakerAliases);
    final beforeTurns = Map<String, String>.of(_turnSpeakerOverrides);
    final beforeVp = voiceprintStore.exportJson();

    var confirmed = 0;
    for (final item in items) {
      final turns = item.event.dialog.isNotEmpty
          ? item.event.dialog
          : item.event.raw;
      var firstIdx = 0;
      var rawSpk = item.suggestion.speakerSlot;
      for (var i = 0; i < turns.length; i++) {
        if (_resolveClusterSlotForTurn(item.event, i, turns[i].spk) ==
            item.suggestion.speakerSlot) {
          firstIdx = i;
          rawSpk = turns[i].spk;
          break;
        }
      }
      final res = await applyQuickSpeakerNaming(
        event: item.event,
        turnIndex: firstIdx,
        rawSpeaker: rawSpk,
        newName: item.suggestion.candidateName,
        rememberVoiceprint: true,
        applyToOtherMatching: true,
        captureUndoSnapshot: false,
      );
      if (res.saved) confirmed++;
    }

    final targetIds = {for (final i in items) i.event.id};
    final changedOtherEvents = <String>{};
    for (final entry in _speakerAliases.entries) {
      if (!entry.key.startsWith('event:')) continue;
      final rest = entry.key.substring(6);
      final colon = rest.indexOf(':');
      if (colon <= 0) continue;
      final evId = rest.substring(0, colon);
      if (!targetIds.contains(evId) &&
          beforeAliases[entry.key] != entry.value) {
        changedOtherEvents.add(evId);
      }
    }
    _lastNamingUndo = _SpeakerNamingUndoSnapshot(
      previousAliases: beforeAliases,
      previousTurnOverrides: beforeTurns,
      previousVoiceprintJson: beforeVp,
      retroSyncedEventCount: changedOtherEvents.length,
    );
    _onAliasesMutated();
    _persist();
    if (!_disposed) notifyListeners();
    return (
      confirmedCount: confirmed,
      retroSyncedCount: changedOtherEvents.length,
    );
  }

  void dismissSpeakerSuggestion({
    required RecordEvent event,
    required SpeakerCandidateSuggestion suggestion,
  }) {
    voiceprintStore.dismissSuggestion(
      session: _sessionKeyForEvent(event),
      speakerSlot: suggestion.speakerSlot,
      candidateName: suggestion.candidateName,
      notify: false,
    );
    _onAliasesMutated();
    _persist();
    if (!_disposed) notifyListeners();
  }

  /// 将当前记录片段的某个说话人槽位解绑为「未确认（说话人 N（推测））」，隔离错误归并防污染声纹库。
  void detachSpeakerForEvent({
    required RecordEvent event,
    required int turnIndex,
    required String rawSpeaker,
  }) {
    final slot = _resolveClusterSlotForTurn(event, turnIndex, rawSpeaker);
    if (isUnclusteredSpeaker(slot)) return;
    final currentName = displayTurnSpeaker(
      event,
      turnIndex,
      rawSpeaker,
      includeGuessSuffix: false,
    ).trim();
    final sesKey = _sessionKeyForEvent(event);

    _lastNamingUndo = _SpeakerNamingUndoSnapshot(
      previousAliases: Map<String, String>.of(_speakerAliases),
      previousTurnOverrides: Map<String, String>.of(_turnSpeakerOverrides),
      previousVoiceprintJson: voiceprintStore.exportJson(),
      retroSyncedEventCount: 0,
    );

    _speakerAliases.remove('event:${event.id}:$slot');
    final view = segmentViewFor(event.id);
    if (view != null && view.file.session.trim().isNotEmpty) {
      final sesId = view.file.session.trim();
      final sameSessionOtherEvents = events.any(
        (other) =>
            other.id != event.id &&
            segmentViewFor(other.id)?.file.session.trim() == sesId,
      );
      if (!sameSessionOtherEvents) {
        _speakerAliases.remove('session:$sesId:$slot');
      }
    }
    _turnSpeakerOverrides.removeWhere((k, _) {
      if (!k.startsWith('turn:${event.id}:')) return false;
      final idx = int.tryParse(k.split(':').last);
      if (idx == null) return false;
      final turns = event.dialog.isNotEmpty ? event.dialog : event.raw;
      if (idx < 0 || idx >= turns.length) return false;
      return _resolveClusterSlotForTurn(event, idx, turns[idx].spk) == slot;
    });

    voiceprintStore.detachSlot(
      session: sesKey,
      speakerSlot: slot,
      eventId: event.id,
      personName: isClusterSlotToken(currentName) ? null : currentName,
      notify: false,
    );
    voiceprintStore.clearSuggestion(
      session: sesKey,
      speakerSlot: slot,
      notify: false,
    );

    _onAliasesMutated();
    _persist();
    if (!_disposed) notifyListeners();
  }

  /// 在列表加载或总结生成后自动执行「全库声纹 × 通道统计 × 语义线索」联合对账。
  Future<bool> reconcileVoiceprintsAndCluesForEvents(
    List<RecordEvent> targets, {
    List<SemanticSpeakerClue> extraClues = const [],
    bool notify = true,
  }) async {
    if (targets.isEmpty) return false;
    SpeakerProfileStore? pStore;
    if (_recordingStore != null) {
      try {
        pStore = SpeakerProfileStore(root: await _recordingStore!.root());
      } on Object {
        pStore = null;
      }
    }

    final sessionCache = <String, SpeakerProfileSet?>{};
    final knownNames = voiceprintStore.preferredRosterNames(limit: 40).toSet();
    var aliasOrEnrollmentChanged = false;
    var anyStateMutated = false;

    for (final e in targets) {
      final view = segmentViewFor(e.id);
      final realSession = view?.file.session.trim() ?? '';
      final sesKey = realSession.isNotEmpty ? realSession : 'event:${e.id}';
      SpeakerProfileSet? profileSet;
      if (pStore != null && realSession.isNotEmpty) {
        if (sessionCache.containsKey(realSession)) {
          profileSet = sessionCache[realSession];
        } else {
          try {
            profileSet = await pStore.load(realSession);
          } on Object {
            profileSet = null;
          }
          sessionCache[realSession] = profileSet;
        }
      }

      final devLabel =
          view?.file.resolvedSourceDeviceLabel ??
          e.sourceDeviceLabel ??
          profileSet?.deviceLabel ??
          '录音卡';
      final srcLane = view?.file.resolvedSourceLane.code ?? e.sourceLane;
      final channelKey = VoiceChannel.normalizeChannelKey(
        devLabel,
        sourceLane: srcLane,
        sceneLabel: e.title,
      );

      final speakerCentroids = <String, List<double>>{};
      final speakerSpeechMs = <String, int>{};
      if (profileSet != null) {
        final observeKey = '$realSession|$channelKey';
        final shouldObserve = _observedChannelKeys.add(observeKey);
        for (final sp in profileSet.profiles) {
          if (sp.centroid.isEmpty) continue;
          final slot = '说话人 ${sp.index + 1}';
          speakerCentroids[slot] = sp.centroid;
          speakerSpeechMs[slot] = sp.speechMs;
          if (shouldObserve) {
            voiceprintStore.observeChannelEmbedding(
              sp.centroid,
              deviceLabel: devLabel,
              sourceLane: srcLane,
              sceneLabel: e.title,
              notify: false,
            );
          }
        }
      }

      final turns = e.dialog.isNotEmpty ? e.dialog : e.raw;
      final lockedSlotToName = <String, String>{};
      for (var ti = 0; ti < turns.length; ti++) {
        final rawSpk = turns[ti].spk;
        final slot = _resolveClusterSlotForTurn(e, ti, rawSpk);
        if (!SemanticSpeakerClueExtractor.isClusterSlot(slot)) continue;
        if (voiceprintStore.isDetached(
          session: sesKey,
          speakerSlot: slot,
          eventId: e.id,
          rawName: rawSpk,
        )) {
          continue;
        }
        final existingAlias =
            _speakerAliases['event:${e.id}:$slot'] ??
            (realSession.isNotEmpty
                ? _speakerAliases['session:$realSession:$slot']
                : null);
        if (existingAlias != null && existingAlias.trim().isNotEmpty) {
          lockedSlotToName[slot] = existingAlias.trim();
        } else if (!isClusterSlotToken(rawSpk) && !isUnclusteredSpeaker(rawSpk)) {
          lockedSlotToName[slot] = rawSpk.trim();
        }
      }
      for (final slot in speakerCentroids.keys) {
        if (lockedSlotToName.containsKey(slot)) continue;
        if (voiceprintStore.isDetached(
          session: sesKey,
          speakerSlot: slot,
          eventId: e.id,
        )) {
          continue;
        }
        final existingAlias =
            _speakerAliases['event:${e.id}:$slot'] ??
            (realSession.isNotEmpty
                ? _speakerAliases['session:$realSession:$slot']
                : null);
        if (existingAlias != null && existingAlias.trim().isNotEmpty) {
          lockedSlotToName[slot] = existingAlias.trim();
        }
      }

      // 从原始槽位视图抽取确定性语义线索 + 合并云端结构化线索
      final turnDtosForClues = <({String speaker, String text})>[
        for (var ti = 0; ti < turns.length; ti++)
          (
            speaker: _resolveClusterSlotForTurn(e, ti, turns[ti].spk),
            text: turns[ti].text,
          ),
      ];
      final localClues = SemanticSpeakerClueExtractor.extractFromTurnPairs(
        turnDtosForClues,
        knownNames: knownNames,
        eventId: e.id,
      );
      final combinedClues = <SemanticSpeakerClue>[
        ...localClues,
        for (final c in extraClues)
          if (c.eventId == e.id || (c.eventId == null && targets.length == 1))
            SemanticSpeakerClue(
              speakerSlot: c.speakerSlot,
              candidateName: c.candidateName,
              confidence: c.confidence,
              kind: c.kind,
              evidence: c.evidence,
              eventId: e.id,
            ),
      ];

      if (speakerCentroids.isEmpty && combinedClues.isEmpty) continue;

      final resolution = JointSpeakerResolver.resolveSession(
        session: sesKey,
        speakerCentroids: speakerCentroids,
        speakerSpeechMs: speakerSpeechMs,
        semanticClues: combinedClues,
        voiceprintStore: voiceprintStore,
        deviceLabel: devLabel,
        sourceLane: srcLane,
        sceneLabel: e.title,
        lockedSlotToName: lockedSlotToName,
        nowMs: DateTime.now().millisecondsSinceEpoch,
      );

      for (final outcome in resolution.autoConfirmed.values) {
        if (lockedSlotToName.containsKey(outcome.speakerSlot)) continue;
        if (voiceprintStore.isDetached(
          session: sesKey,
          speakerSlot: outcome.speakerSlot,
          eventId: e.id,
          rawName: outcome.personName,
        )) {
          continue;
        }
        if ((_speakerAliases['event:${e.id}:${outcome.speakerSlot}'] ?? '') !=
            outcome.personName) {
          _speakerAliases['event:${e.id}:${outcome.speakerSlot}'] =
              outcome.personName;
          aliasOrEnrollmentChanged = true;
          anyStateMutated = true;
        }
        if (realSession.isNotEmpty) {
          final hasMultipleEvents = events.where(
            (ev) => segmentViewFor(ev.id)?.file.session.trim() == realSession,
          ).length > 1;
          if (!hasMultipleEvents &&
              (_speakerAliases['session:$realSession:${outcome.speakerSlot}'] ??
                      '')
                  .isEmpty) {
            _speakerAliases['session:$realSession:${outcome.speakerSlot}'] =
                outcome.personName;
          }
        }
        voiceprintStore.clearSuggestion(
          session: sesKey,
          speakerSlot: outcome.speakerSlot,
          notify: false,
        );
        final centroid = speakerCentroids[outcome.speakerSlot];
        if (outcome.shouldEnrollChannelCentroid &&
            centroid != null &&
            centroid.isNotEmpty &&
            _autoEnrolledSessionSlots.add(
              '$sesKey|${outcome.speakerSlot}|${outcome.personName}',
            )) {
          voiceprintStore.upsertPersonAndSample(
            name: outcome.personName,
            embedding: centroid,
            deviceLabel: devLabel,
            sourceLane: srcLane,
            sceneLabel: e.title,
            preferFrequentSlot: true,
            notify: false,
          );
          anyStateMutated = true;
        }
      }

      for (final sug in resolution.suggestions.values) {
        if (lockedSlotToName.containsKey(sug.speakerSlot)) continue;
        if (voiceprintStore.isDetached(
          session: sesKey,
          speakerSlot: sug.speakerSlot,
          eventId: e.id,
        )) {
          continue;
        }
        final prev = voiceprintStore.suggestionFor(
          session: sesKey,
          speakerSlot: sug.speakerSlot,
        );
        if (prev?.candidateName == sug.candidateName &&
            prev?.reason == sug.reason) {
          continue;
        }
        voiceprintStore.recordCandidateSuggestion(sug, notify: false);
        anyStateMutated = true;
      }
    }

    if (anyStateMutated) {
      _onAliasesMutated();
      _persist();
      if (notify && !_disposed) notifyListeners();
    }
    return aliasOrEnrollmentChanged;
  }

  /// 生成卡片/详情摘要行里的说话人汇总文本。
  String displaySpeakersSummary(RecordEvent event) {
    final view = segmentViewFor(event.id);
    if (view != null && view.segment.speakerCount > 0) {
      return view.segment.speakerLabels
          .map((s) => displaySpeaker(event, s))
          .join(' / ');
    }
    final raw = event.speakers.trim();
    if (raw.isEmpty || raw == '无语音' || raw == '未区分') {
      return raw.isEmpty ? '未区分' : raw;
    }
    final parts = raw
        .split('/')
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty)
        .toList();
    if (parts.isEmpty) return raw;
    return parts.map((p) => displaySpeaker(event, p)).join(' / ');
  }

  /// 收集一组记录中可标记的说话人条目（保持原始声纹簇与代表原话）。
  List<
    ({
      String slot,
      String currentAlias,
      String sampleQuote,
      List<RecordEvent> events,
    })
  >
  speakerEntriesForEvents(List<RecordEvent> targets) {
    final bySlot =
        <String, ({String alias, String sample, List<RecordEvent> events})>{};
    void addTurn(RecordEvent event, String rawSpk, String text) {
      final slot = normalizeSpeakerSlot(rawSpk);
      if (isUnclusteredSpeaker(slot)) return;
      final trimmedText = text.trim();
      final existing = bySlot[slot];
      final alias = speakerAliasFor(event, slot) ?? '';
      if (existing == null) {
        bySlot[slot] = (alias: alias, sample: trimmedText, events: [event]);
      } else {
        if (!existing.events.any((item) => item.id == event.id)) {
          existing.events.add(event);
        }
        if (existing.sample.isEmpty && trimmedText.isNotEmpty) {
          bySlot[slot] = (
            alias: existing.alias.isNotEmpty ? existing.alias : alias,
            sample: trimmedText,
            events: existing.events,
          );
        } else if (existing.alias.isEmpty && alias.isNotEmpty) {
          bySlot[slot] = (
            alias: alias,
            sample: existing.sample,
            events: existing.events,
          );
        }
      }
    }

    for (final e in targets) {
      final view = segmentViewFor(e.id);
      if (view != null && view.turns.isNotEmpty) {
        for (final t in view.turns) {
          addTurn(e, t.speakerLabel, t.text);
        }
      } else if (view != null && view.utterances.isNotEmpty) {
        for (final u in view.utterances) {
          addTurn(e, u.speakerLabel ?? '未区分', u.text);
        }
      } else if (e.dialog.isNotEmpty) {
        for (final t in e.dialog) {
          addTurn(e, t.spk, t.text);
        }
      } else if (e.raw.isNotEmpty) {
        for (final t in e.raw) {
          addTurn(e, t.spk, t.text);
        }
      } else {
        for (final part in e.speakers.split('/')) {
          addTurn(e, part, '');
        }
      }
    }

    return [
      for (final entry in bySlot.entries)
        (
          slot: entry.key,
          currentAlias: entry.value.alias,
          sampleQuote: entry.value.sample,
          events: entry.value.events,
        ),
    ];
  }

  /// 设置或清除某个声纹簇的说话人称呼。
  void setSpeakerAlias(
    RecordEvent event,
    String rawSpeaker,
    String alias, {
    bool applyToSession = true,
  }) {
    final slot = normalizeSpeakerSlot(rawSpeaker);
    if (isUnclusteredSpeaker(slot)) return;
    final trimmed = alias.trim();
    final view = segmentViewFor(event.id);
    final keys = <String>['event:${event.id}:$slot'];
    if (applyToSession && view != null && view.file.session.isNotEmpty) {
      keys.add('session:${view.file.session}:$slot');
    }
    var changed = false;
    for (final k in keys) {
      if (trimmed.isEmpty) {
        if (_speakerAliases.remove(k) != null) changed = true;
      } else {
        if (_speakerAliases[k] != trimmed) {
          _speakerAliases[k] = trimmed;
          changed = true;
        }
      }
    }
    if (!changed) return;
    _onAliasesMutated();
    _persist();
    notifyListeners();
  }

  /// 批量为多条记录中的同一说话人槽位更新称呼。
  void setSpeakerAliasForEvents(
    List<RecordEvent> targets,
    String slot,
    String alias,
  ) {
    final normalized = normalizeSpeakerSlot(slot);
    if (isUnclusteredSpeaker(normalized)) return;
    final trimmed = alias.trim();
    for (final e in targets) {
      final view = segmentViewFor(e.id);
      final keys = <String>['event:${e.id}:$normalized'];
      if (view != null && view.file.session.isNotEmpty) {
        keys.add('session:${view.file.session}:$normalized');
      }
      for (final k in keys) {
        if (trimmed.isEmpty) {
          _speakerAliases.remove(k);
        } else {
          _speakerAliases[k] = trimmed;
        }
      }
    }
    _onAliasesMutated();
    _persist();
    notifyListeners();
  }

  /// 将文本（如行动项、润色全文）中已一致确认的声纹簇名称替换为称呼，冲突槽位保持原样。
  String applySpeakerAliasesToText(String text, List<RecordEvent> events) {
    if (text.isEmpty || _speakerAliases.isEmpty || events.isEmpty) return text;
    final slotAliases = <String, Set<String>>{};
    for (final item in speakerEntriesForEvents(events)) {
      if (item.currentAlias.isEmpty) continue;
      slotAliases
          .putIfAbsent(item.slot, () => <String>{})
          .add(item.currentAlias);
    }
    var out = text;
    for (final entry in slotAliases.entries) {
      if (entry.value.length != 1) continue;
      final alias = entry.value.first;
      final slot = entry.key;
      final escapedSlot = RegExp.escape(slot);
      // 先替换带（推测）或(推测)的完整形式
      out = out.replaceAll(RegExp('$escapedSlot\\s*(?:（推测）|\\(推测\\))'), alias);
      // 再替换未带（推测）的完整边界匹配（避免误伤「说话人 10」中的「说话人 1」）
      out = out.replaceAll(
        RegExp('(?<![A-Za-z0-9\\u4e00-\\u9fff])$escapedSlot(?![0-9A-Za-z])'),
        alias,
      );
    }
    return out;
  }

  /// 生成已套用用户说话人命名与单句覆盖的记录视图，供本机记忆检索索引（使命名后的如「老陈」可直接检索）。
  List<RecordEvent> eventsWithResolvedSpeakers() {
    if (_speakerAliases.isEmpty && _turnSpeakerOverrides.isEmpty) {
      return events;
    }
    return [
      for (final e in events)
        RecordEvent(
          id: e.id,
          dayOffset: e.dayOffset,
          title: applySpeakerAliasesToText(e.title, [e]),
          brief: applySpeakerAliasesToText(e.brief, [e]),
          longText: applySpeakerAliasesToText(e.longText, [e]),
          time: e.time,
          dur: e.dur,
          speakers: displaySpeakersSummary(e),
          mark: e.mark,
          srcMap: e.srcMap,
          dialog: [
            for (var i = 0; i < e.dialog.length; i++)
              TurnLine(
                displayTurnSpeaker(
                  e,
                  i,
                  e.dialog[i].spk,
                  includeGuessSuffix: false,
                ),
                applySpeakerAliasesToText(e.dialog[i].text, [e]),
                e.dialog[i].src,
              ),
          ],
          raw: [
            for (var i = 0; i < e.raw.length; i++)
              TurnLine(
                e.dialog.isEmpty
                    ? displayTurnSpeaker(
                        e,
                        i,
                        e.raw[i].spk,
                        includeGuessSuffix: false,
                      )
                    : displaySpeaker(
                        e,
                        e.raw[i].spk,
                        includeGuessSuffix: false,
                      ),
                applySpeakerAliasesToText(e.raw[i].text, [e]),
                e.raw[i].src,
              ),
          ],
          live: e.live,
          note: e.note,
          photos: e.photos,
          mergedSliceCount: e.mergedSliceCount,
          sourceLane: e.sourceLane,
          sourceDeviceLabel: e.sourceDeviceLabel,
          forkGroupId: e.forkGroupId,
        ),
    ];
  }

  /// 生成已套用用户说话人别名的总结视图，供本机记忆检索索引。
  List<SummaryCard> summariesWithResolvedSpeakers() {
    if (_speakerAliases.isEmpty) return summaries;
    return [
      for (final s in summaries)
        if (s.state != SummaryState.done)
          s
        else
          (() {
            final srcEvents = [
              for (final id in s.srcIds)
                if (eventByIdOrNull(id) != null) eventByIdOrNull(id)!,
            ];
            if (srcEvents.isEmpty) return s;
            final copy = SummaryCard.fromJson(s.toJson());
            if (copy.overview != null) {
              copy.overview = applySpeakerAliasesToText(
                copy.overview!,
                srcEvents,
              );
            }
            copy.todos = [
              for (final t in copy.todos)
                applySpeakerAliasesToText(t, srcEvents),
            ];
            copy.fullText = applySpeakerAliasesToText(copy.fullText, srcEvents);
            copy.points = [
              for (final p in copy.points)
                InfoPoint(
                  applySpeakerAliasesToText(p.title, srcEvents),
                  applySpeakerAliasesToText(p.detail, srcEvents),
                  p.sources,
                ),
            ];
            return copy;
          })(),
    ];
  }

  /// 清空本机数据时彻底擦除全部本地录音、分段、总结、声纹与路由状态。
  ///
  /// 刻意**保留**已下载的离线语音与声纹模型（`models/`），避免用户再次初始化时重复下载 260MB+ 文件。
  Future<void> wipeAllLocalData() async {
    _activeDayInput = null;
    _dayAttempt = null;
    _dayPreview = null;
    _dayTab = null;
    _manualDaySelection = false;
    _pendingEvidence = null;
    _genEpoch++;
    _genTicker?.cancel();
    _genTicker = null;
    _genWatch?.stop();

    if (_recordingStore != null) {
      try {
        await _recordingStore!.clearAll();
      } on Object catch (e) {
        debugPrint('[store] 清理本地录音目录异常：$e');
      }
    }
    final topicStore = _topicStoreFor();
    if (topicStore != null) {
      try {
        await topicStore.clear();
      } on Object {
        // 忽略分段缓存清理异常
      }
    }
    try {
      await taskScheduler?.discardOutputs(CleaningTaskIds.all);
    } on Object {
      // 忽略任务输出清理异常
    }

    selMode = false;
    tabsLocked = false;
    filter = FeedFilter.all;
    activeQuickRange = null;
    selIds.clear();
    selAnchorId = null;
    _selAnchorHistory.clear();
    pend = null;
    openCardId = null;
    subStack = [];
    summaries = [];
    events = [];
    recordingFiles = const [];
    segmentViews = const {};
    _mergedIdRedirects = const {};
    eventPhotos = {};
    _speakerAliases = {};
    _turnSpeakerOverrides = {};
    _lastNamingUndo = null;
    _observedChannelKeys.clear();
    _autoEnrolledSessionSlots.clear();
    _deletedEventIds.clear();
    _unreadableSummaries.clear();
    _lastLiveFile = null;
    _lastCompletedFile = null;
    liveSaveError = null;
    _showTrivialClusters = false;
    syncError = null;
    loadError = null;
    syncStage = null;
    syncProgress = 0;
    syncText = '';
    recleanStatus = '';
    replayStatus = '';
    _onAliasesMutated();
    _restoringState = true;
    try {
      voiceprintStore.restoreJson(null);
    } finally {
      _restoringState = false;
    }

    if (_json != null || _loadPersisted) {
      try {
        final js = await _jsonStore();
        await js.remove('route');
        await js.remove(_invalidHistoryKey);
        await _checkpointStoreFor()?.clearAll();
        if (_recordingStore == null) {
          await js.remove('recordings');
          await js.remove('migration');
        }
      } on Object catch (e) {
        debugPrint('[store] 清理会话持久化异常：$e');
      }
    }

    try {
      await photoLibrary.clearLocalCache();
    } on Object {
      // 忽略相册缓存清理异常
    }
    try {
      await mediaBackup?.clearLocalExports();
    } on Object {
      // 忽略导出文本与备份索引清理异常
    }
    try {
      final support = await getApplicationSupportDirectory();
      for (final sub in const ['photos', 'camera_photos', 'voiceprints']) {
        final dir = Directory('${support.path}/$sub');
        if (await dir.exists()) {
          await dir.delete(recursive: true);
        }
      }
    } on Object {
      // 测试环境无 path_provider 通道或已提前清理时忽略
    }

    if (!_disposed) notifyListeners();
  }

  /// 清空本机全部用户数据（[wipeAllLocalData] 的兼容别名）。
  Future<void> clearAllLocalData() => wipeAllLocalData();

  /// 删除指定时间轴事件（如「无意义碎碎念」）：同步清理孤立本地录音文件并持久化已删 ID。
  Future<int> deleteEvents(Iterable<String> eventIds) async {
    final targetIds = <String>{
      for (final raw in eventIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    };
    if (targetIds.isEmpty) return 0;

    for (final entry in _mergedIdRedirects.entries) {
      if (targetIds.contains(entry.value)) {
        targetIds.add(entry.key);
      }
    }
    _deletedEventIds.addAll(targetIds);

    final candidateDeviceNames = <String>{};
    for (final id in targetIds) {
      final view = segmentViews[id];
      if (view != null) {
        if (view.file.deviceName.isNotEmpty) {
          candidateDeviceNames.add(view.file.deviceName);
        }
        for (final child in view.mergedChildren) {
          if (child.file.deviceName.isNotEmpty) {
            candidateDeviceNames.add(child.file.deviceName);
          }
        }
      }
    }

    final stillReferencedDeviceNames = <String>{};
    for (final e in _events) {
      if (targetIds.contains(e.id) || _deletedEventIds.contains(e.id)) {
        continue;
      }
      final view = segmentViews[e.id];
      if (view != null) {
        if (view.file.deviceName.isNotEmpty) {
          stillReferencedDeviceNames.add(view.file.deviceName);
        }
        for (final child in view.mergedChildren) {
          if (child.file.deviceName.isNotEmpty) {
            stillReferencedDeviceNames.add(child.file.deviceName);
          }
        }
      }
    }

    final removableDeviceNames = candidateDeviceNames.difference(
      stillReferencedDeviceNames,
    );
    if (removableDeviceNames.isNotEmpty) {
      if (_recordingStore != null) {
        for (final devName in removableDeviceNames) {
          try {
            await _recordingStore!.remove(devName);
          } on Object catch (e) {
            debugPrint('[store] 删除本地录音目录失败($devName)：$e');
          }
        }
      }
      recordingFiles = [
        for (final f in recordingFiles)
          if (!removableDeviceNames.contains(f.deviceName)) f,
      ];
    }

    if (_recordings != null) {
      for (final id in targetIds) {
        try {
          await _recordings!.deleteRecording(id);
        } on Object catch (e) {
          debugPrint('[store] 删除旧版清单录音失败($id)：$e');
        }
      }
    }

    final beforeCount = _events.length;
    final remainingEvents = [
      for (final e in _events)
        if (!targetIds.contains(e.id)) e,
    ];
    final removedCount = beforeCount - remainingEvents.length;

    if (segmentViews.isNotEmpty) {
      final nextViews = Map<String, SegmentView>.from(segmentViews);
      for (final id in targetIds) {
        nextViews.remove(id);
      }
      _segmentViews = nextViews;
    }

    selIds.removeAll(targetIds);
    if (selAnchorId != null && targetIds.contains(selAnchorId)) {
      selAnchorId = null;
    }
    _selAnchorHistory.removeWhere((id) => targetIds.contains(id));

    for (final id in targetIds) {
      eventPhotos.remove(id);
    }
    if (openCardId != null && targetIds.contains(openCardId)) {
      openCardId = null;
    }
    subStack.removeWhere(
      (entry) => entry.type == 'detail' && targetIds.contains(entry.id),
    );

    events = remainingEvents;
    _persist();
    notifyListeners();
    // 共享录音仍保留原文件，须等删除标记写回后再向调用方报告完成。
    await pendingPersist;
    return removedCount;
  }

  // ── 会话持久化（对应原型 sessionStorage rc-route-v1） ──
  Map<String, dynamic> exportState() => {
    'stack': [
      for (final e in subStack) {'t': e.type, 'id': e.id},
    ],
    if (_dayAttempt case final attempt?)
      'dayAttempt': {'digest': attempt.digest, 'error': attempt.error},
    'sums': [
      for (final s in summaries.where((s) => s.state == SummaryState.done))
        s.toJson(),
      ..._unreadableSummaries,
    ],
    if (_deletedEventIds.isNotEmpty) 'deletedEvIds': _deletedEventIds.toList(),
    if (eventPhotos.isNotEmpty)
      'photos': {
        for (final entry in eventPhotos.entries)
          if (entry.value.isNotEmpty)
            entry.key: [for (final p in entry.value) p.toJson()],
      },
    if (_speakerAliases.isNotEmpty)
      'spkAliases': Map<String, String>.from(_speakerAliases),
    if (_turnSpeakerOverrides.isNotEmpty)
      'turnSpkOverrides': Map<String, String>.from(_turnSpeakerOverrides),
    'voiceprints': voiceprintStore.exportJson(),
  };

  // 保留本版本无法解析的条目，避免一次导航把它们从磁盘永久移除。
  final List<Object?> _unreadableSummaries = [];

  List<SummaryCard> _decodeSummaries(Object? raw) {
    _unreadableSummaries.clear();
    final result = <SummaryCard>[];
    if (raw is! List) return result;
    for (final item in raw) {
      if (item is Map<String, dynamic>) {
        try {
          result.add(SummaryCard.fromJson(item));
          continue;
        } on Object {
          debugPrint('[store] 跳过一条无法读取的历史总结，保留原始数据');
        }
      }
      _unreadableSummaries.add(item);
    }
    return result;
  }

  void restoreState(Map<String, dynamic>? data, {String? appSupportPath}) {
    if (data == null) return;
    _restoringState = true;
    try {
      summaries = _decodeSummaries(data['sums']);
      final attempt = data['dayAttempt'];
      _dayAttempt = attempt is Map && attempt['digest'] is String
          ? (
              digest: attempt['digest'] as String,
              error: attempt['error'] is String
                  ? attempt['error'] as String
                  : '应用已中断，未收到完整结果，无法确认是否已计费。',
            )
          : null;
      final rawPhotos = data['photos'];
      if (rawPhotos is Map) {
        final restored = <String, List<EventPhoto>>{};
        for (final entry in rawPhotos.entries) {
          final key = '${entry.key}';
          final val = entry.value;
          if (val is List) {
            restored[key] = [
              for (final item in val)
                if (item is Map<String, dynamic>)
                  EventPhoto.fromJson({
                    ...item,
                    if (item['p'] is String)
                      'p': RecordingStore.rebaseAppSupportPath(
                        item['p'] as String,
                        appSupportPath: appSupportPath,
                      ),
                  }),
            ];
          }
        }
        eventPhotos = restored;
      }
      final rawAliases = data['spkAliases'];
      if (rawAliases is Map) {
        _speakerAliases = {
          for (final entry in rawAliases.entries)
            if ('${entry.key}'.isNotEmpty && '${entry.value}'.trim().isNotEmpty)
              '${entry.key}': '${entry.value}'.trim(),
        };
      } else {
        _speakerAliases = {};
      }
      final rawTurnOverrides = data['turnSpkOverrides'];
      if (rawTurnOverrides is Map) {
        _turnSpeakerOverrides = {
          for (final entry in rawTurnOverrides.entries)
            if ('${entry.key}'.isNotEmpty && '${entry.value}'.trim().isNotEmpty)
              '${entry.key}': '${entry.value}'.trim(),
        };
      } else {
        _turnSpeakerOverrides = {};
      }
      final rawVp = data['voiceprints'];
      if (rawVp is Map<String, dynamic>) {
        voiceprintStore.restoreJson(rawVp);
      } else {
        voiceprintStore.restoreJson(null);
      }
      _deletedEventIds.clear();
      final rawDeletedIds = data['deletedEvIds'];
      if (rawDeletedIds is List) {
        for (final id in rawDeletedIds) {
          final clean = '$id'.trim();
          if (clean.isNotEmpty) _deletedEventIds.add(clean);
        }
      }
      if (_deletedEventIds.isNotEmpty && _events.isNotEmpty) {
        _events = [
          for (final e in _events)
            if (!_deletedEventIds.contains(e.id)) e,
        ];
        _eventByIdCache = null;
      }
      final stack = data['stack'];
      subStack = [
        for (final e in (stack is List ? stack : const []))
          if (e is Map<String, dynamic> &&
              e['id'] is String &&
              ((e['t'] == 'detail') ||
                  (e['t'] == 'take') ||
                  (e['t'] == 'unc') ||
                  (e['t'] == 'setsub') ||
                  (e['t'] == 'sum' && summaries.any((s) => s.id == e['id']))))
            RouteEntry(e['t'] as String, e['id'] as String),
      ];
    } finally {
      _restoringState = false;
    }
    _onAliasesMutated();
    _invalidateFeedCache();
    notifyListeners();
  }

  /// 落盘：导航栈 + 已完成的总结卡。串行队列保证快速连续修改绝不乱序覆盖，写失败不影响交互。
  void _persist() {
    if (!_loadPersisted || !_historyLoaded) return;
    final snapshot = exportState();
    _persistChain = _persistChain.then((_) async {
      try {
        final store = await _jsonStore();
        await store.write('route', snapshot);
      } on Object catch (e) {
        debugPrint('[store] 会话持久化失败：$e');
      }
    });
  }
}
