library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/dev/dev_driver.dart';
import 'core/platform/crash_guard.dart';
import 'core/storage/storage.dart';
import 'services/feedback/app_diagnostics_log.dart';
import 'core/store/agent_config_store.dart';
import 'core/store/app_store.dart';
import 'core/store/device_store.dart';
import 'core/store/membership_store.dart';
import 'core/store/settings_store.dart';
import 'core/store/ui_style_store.dart';
import 'core/theme/tokens.dart';
import 'pages/app_shell.dart';
import 'pages/login_page.dart';
import 'services/agent/agent_chat_controller.dart';
import 'services/ai/local_llm_service.dart';
import 'services/ai/local_model_memory_guard.dart';
import 'services/ai/summary_checkpoint_store.dart';
import 'services/ai/summary_generator.dart';
import 'services/analysis/chat_completion.dart';
import 'services/audio/recording_status.dart';
import 'services/auth_service.dart';
import 'services/billing/storekit_service.dart';
import 'services/external_data/external_data_hub_store.dart';
import 'services/external_data/external_data_scheduler.dart';
import 'services/external_data/getnote_sync_store.dart';
import 'services/health/health_signal_collector.dart';
import 'services/health/health_signal_controller.dart';
import 'services/health/health_signal_models.dart';
import 'services/health/health_signal_store.dart';
import 'services/media/media_backup_service.dart';
import 'services/memory/local_memory_index.dart';
import 'services/memory/memory_indexer.dart';
import 'services/memory/memory_search_service.dart';
import 'services/net/model_gateway.dart';
import 'services/net/model_provider_store.dart';
import 'services/polish/slice_polish_service.dart';
import 'services/recordings/multi_track_reconciler.dart';
import 'services/recordings/recording_pipeline.dart';
import 'services/recordings/recording_store.dart';
import 'services/schedule/cleaning_task_ids.dart';
import 'services/schedule/cleaning_tasks.dart';
import 'services/schedule/in_app_task_runner.dart';
import 'services/schedule/metered_chat.dart';
import 'services/schedule/organize_pass_service.dart';
import 'core/platform/bluetooth_permission.dart';
import 'services/schedule/task_scheduler.dart';
import 'services/segment/fast_topic_segment_agent.dart';
import 'services/segment/rolling_clean_segment_service.dart';
import 'services/segment/segment_build_service.dart';
import 'services/transcribe/model_manager_controller.dart';
import 'services/transcribe/asr_models.dart';
import 'services/transcribe/byo_asr_client.dart';
import 'services/transcribe/local_asr_service.dart';
import 'services/transcribe/system_speech_client.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 限制图片解码缓存上限，避免长 Timeline 相册缩略图堆积触发 iOS Jetsam 杀后台
  PaintingBinding.instance.imageCache.maximumSize = 80;
  PaintingBinding.instance.imageCache.maximumSizeBytes = 32 << 20;
  // 全局日志与崩溃兜底要在 runApp 之前装好，否则启动期异常与日志无迹可查
  AppDiagnosticsLog.instance.install();
  installCrashHandlers();
  KeyValueStore? prefs;
  SettingsStore settings;
  AgentConfigStore agentConfig;
  UIStyleStore uiStyle;
  MembershipStore membership;
  try {
    final opened = await PrefsStore.open();
    prefs = opened;
    settings = SettingsStore(store: opened);
    await settings.load();
    agentConfig = AgentConfigStore(store: opened);
    await agentConfig.load();
    uiStyle = UIStyleStore(store: opened);
    await uiStyle.load();
    membership = MembershipStore(
      store: opened,
      gateway: MethodChannelStoreKitGateway(),
    );
    await membership.load();
  } catch (_) {
    // 平台通道不可用时用内存默认值，保证仍可启动
    settings = SettingsStore(store: InMemoryStore());
    agentConfig = AgentConfigStore(store: InMemoryStore());
    uiStyle = UIStyleStore(store: InMemoryStore());
    membership = MembershipStore(
      store: InMemoryStore(),
      gateway: MethodChannelStoreKitGateway(),
    );
  }
  final providers = ModelProviderStore.instance;
  try {
    await providers.load();
    final legacyBase = agentConfig.customApiBase;
    if (legacyBase.trim().isNotEmpty) {
      if (providers.activeProvider == ModelProvider.wainao) {
        await agentConfig.setCloudEnabled(false);
      }
      await providers.importLegacyDraft(
        legacyBase,
        summaryModel: agentConfig.userPickedCloudModel
            ? agentConfig.cloudModel
            : '',
      );
      await agentConfig.setCustomApiBase('');
    }
  } catch (_) {
    // 密钥库临时不可用时继续启动。请求层读取失败会如实返回，不能切回外脑。
  }
  try {
    await GetNoteSyncStore.instance.load();
    await ExternalDataHubStore.instance.load();
  } catch (_) {
    // 密钥库或偏好临时不可用时不阻塞冷启动。
  }
  runApp(
    RecordingCardApp(
      settings: settings,
      agentConfig: agentConfig,
      prefs: prefs,
      uiStyle: uiStyle,
      membership: membership,
    ),
  );
}

class RecordingCardApp extends StatefulWidget {
  const RecordingCardApp({
    super.key,
    required this.settings,
    this.agentConfig,
    this.prefs,
    this.uiStyle,
    this.membership,
  });

  final SettingsStore settings;
  final AgentConfigStore? agentConfig;
  final KeyValueStore? prefs;
  final UIStyleStore? uiStyle;
  final MembershipStore? membership;

  @override
  State<RecordingCardApp> createState() => _RecordingCardAppState();
}

class _RecordingCardAppState extends State<RecordingCardApp> {
  UIStyleStore? _ownedStyle;
  MembershipStore? _ownedMembership;
  UIStyleStore get _style => widget.uiStyle ?? _ownedStyle!;
  MembershipStore get _membership => widget.membership ?? _ownedMembership!;

  @override
  void initState() {
    super.initState();
    if (widget.uiStyle == null) {
      _ownedStyle = UIStyleStore(store: InMemoryStore());
    }
    if (widget.membership == null) {
      _ownedMembership = MembershipStore(store: InMemoryStore());
    }
  }

  @override
  void dispose() {
    _ownedStyle?.dispose();
    _ownedMembership?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final styleStore = _style;
    final membershipStore = _membership;
    return MembershipScope(
      store: membershipStore,
      child: UIStyleScope(
        store: styleStore,
        child: ListenableBuilder(
          listenable: styleStore,
          builder: (context, _) {
            final activeId = styleStore.activeStyleId;
            return MaterialApp(
              title: '录音卡',
              debugShowCheckedModeBanner: false,
              theme: buildRCThemeForStyle(activeId, brightness: Brightness.light),
              darkTheme: buildRCThemeForStyle(
                activeId,
                brightness: Brightness.dark,
              ),
              themeMode: themeModeForStyle(activeId),
              scrollBehavior: const RCScrollBehavior(),
              // 产品当前只有简体中文：显式声明语言，系统组件（日期选择、复制粘贴菜单）才会走中文
              supportedLocales: const [Locale('zh', 'CN')],
              localizationsDelegates: const [
                GlobalMaterialLocalizations.delegate,
                GlobalWidgetsLocalizations.delegate,
                GlobalCupertinoLocalizations.delegate,
              ],
              locale: const Locale('zh', 'CN'),
              home: _HomeGate(
                settings: widget.settings,
                agentConfig: widget.agentConfig,
                prefs: widget.prefs,
                uiStyle: styleStore,
                membership: membershipStore,
              ),
            );
          },
        ),
      ),
    );
  }
}

/// 截图锚点（dev 驱动取帧用；release 下无引用不产生开销）
final GlobalKey _shotKey = GlobalKey();

/// 开发期帧级自查驱动（详见 dev_driver.dart；release 恒为 null）
final DevDriver? dev = kDebugMode ? DevDriver(_shotKey) : null;

class _HomeGate extends StatefulWidget {
  const _HomeGate({
    required this.settings,
    this.agentConfig,
    this.prefs,
    this.uiStyle,
    this.membership,
  });

  final SettingsStore settings;
  final AgentConfigStore? agentConfig;
  final KeyValueStore? prefs;
  final UIStyleStore? uiStyle;
  final MembershipStore? membership;

  @override
  State<_HomeGate> createState() => _HomeGateState();
}

class _HomeGateState extends State<_HomeGate> with WidgetsBindingObserver {
  final _auth = AuthService();
  final _summaryCheckpoints = SummaryCheckpointStore();
  late final _store = AppStore(summaryCheckpoints: _summaryCheckpoints);
  late final LocalModelMemoryGuard _memoryGuard;
  late final LocalLlmService _localLlm;
  late final DeviceStore _device;
  final _recordingStatus = RecordingStatusController();
  late final SettingsStore _settings = widget.settings;
  late final AgentConfigStore _agentConfig =
      widget.agentConfig ?? AgentConfigStore(store: InMemoryStore());
  late final MembershipStore _membership =
      widget.membership ??
      MembershipStore(
        store: widget.prefs ?? InMemoryStore(),
        gateway: MethodChannelStoreKitGateway(),
      );

  final _modelProviders = ModelProviderStore.instance;
  late final ModelGateway _modelGateway;
  late final ModelInstaller _installer;
  late final SystemSpeechClient _systemSpeech;
  late final InstalledSpeechModelProvider _models;
  late final RoutingSpeechEngine _asr;
  late final RecordingStore _recordingStore;
  late final HealthSignalController _healthSignals;
  late final RecordingPipeline _pipeline;
  late final ModelManagerController _modelManager;
  late final SummaryGenerator _summaries;
  late final MeteredChatCompletion _meteredChat;
  late (ModelProvider, ModelProviderProfile?, bool) _cloudSelection;
  TaskScheduler? _scheduler;
  InAppTaskRunner? _taskRunner;
  late final AgentChatController _agentChat;
  late final MemorySearchService _memorySearch;
  late final MediaBackupService _mediaBackup;
  bool _booted = false;
  bool _wasSignedIn = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _device = DeviceStore(
      autoStart: true,
      deferInitialRestore: true,
      stateStore: JsonStore(store: widget.prefs ?? InMemoryStore()),
      initialWatchLinkEnabled: _agentConfig.watchLinkEnabled,
      initialOmiLinkEnabled: _agentConfig.omiLinkEnabled,
      initialFeishuLinkEnabled: _agentConfig.feishuLinkEnabled,
      initialIflytekA1LinkEnabled: _agentConfig.iflytekA1LinkEnabled,
      onAutoSyncMissedData: () => _store.syncRecordings(),
    );
    _device.onApFastSync = () => _store.syncRecordingsViaAp();
    _auth.addListener(_onAuthChanged);
    _modelGateway = ModelGateway(
      client: _auth.apiClient,
      enabledCheck: () => _agentConfig.cloudEnabled,
      localOnlyCheck: () => _agentConfig.localOnlyMode,
      providers: _modelProviders,
    );
    _memoryGuard = LocalModelMemoryGuard(
      onTrimNativeMemory: () => const BluetoothPermission().trimNativeMemory(),
    );
    _localLlm = LocalLlmService(memoryGuard: _memoryGuard);
    _summaries = SummaryGenerator(
      gateway: _modelGateway,
      agentConfig: _agentConfig,
      localLlm: _localLlm,
      checkpointStore: _summaryCheckpoints,
    );

    // 本地转写/润色/分段流水线（离线优先；iOS 26+ 默认系统内置免下载，按需可切 SenseVoice）
    _installer = ModelInstaller();
    _systemSpeech = SystemSpeechClient();
    _modelManager = ModelManagerController(
      installer: _installer,
      systemSpeech: _systemSpeech,
      agentConfig: _agentConfig,
      onInstalled: () => _store.processPendingRecordings(),
    );
    _models = InstalledSpeechModelProvider(
      _installer,
      useByoCloudAsr: () async {
        if (!_modelManager.hasStatuses) {
          await _modelManager.refresh();
        }
        return _modelManager.effectiveAsrMode == 'byo_cloud';
      },
      useSystemAsr: () async {
        if (!_modelManager.hasStatuses) {
          await _modelManager.refresh();
        }
        return _modelManager.effectiveAsrMode == 'system';
      },
    );
    _asr = RoutingSpeechEngine(
      localEngine: LocalAsrService(
        idleReleaseDelay: const Duration(seconds: 20),
      ),
      systemSpeech: _systemSpeech,
      byoAsr: ByoAsrClient(),
      agentConfig: _agentConfig,
    );
    _memoryGuard.registerReleaser(LocalHeavyModelSlot.asr, _asr.releaseMemory);
    _recordingStore = RecordingStore();
    _healthSignals = HealthSignalController(
      store: HealthSignalStore(),
      collector: createPlatformHealthCollector(),
      config: _agentConfig,
      recordingSpans: () async {
        final files = await _recordingStore.loadAll();
        return [
          for (final file in files)
            if (file.startAtMs > 0 && file.durationMs > 0)
              RecordingSpan(
                id: file.id,
                startMs: file.startAtMs,
                endMs: file.startAtMs + file.durationMs,
              ),
        ];
      },
    );
    unawaited(_healthSignals.start());
    _meteredChat = MeteredChatCompletion(
      ModelGatewayChatCompletion(_modelGateway, scene: ModelScene.polish),
    );
    final segmentChat = _meteredChat.withInner(
      ModelGatewayChatCompletion(_modelGateway, scene: ModelScene.segmentation),
    );

    _pipeline = RecordingPipeline(
      gateway: _device.gateway,
      store: _recordingStore,
      engine: _asr,
      models: _models,
      settings: _settings,
      agentConfig: _agentConfig,
      polish: SlicePolishService(
        chat: _meteredChat,
        modelResolver: () => _modelGateway.modelFor(ModelScene.polish),
        ready: () => _modelGateway.readyFor(ModelScene.polish),
        hotwordsResolver: () => _agentConfig.hotwords,
      ),
      segments: SegmentBuildService(
        chat: segmentChat,
        modelResolver: () => _modelGateway.modelFor(ModelScene.segmentation),
        ready: () => _modelGateway.readyFor(ModelScene.segmentation),
      ),
      topicAgent: FastTopicSegmentAgent(
        chat: segmentChat,
        modelResolver: () => _modelGateway.modelFor(ModelScene.segmentation),
        ready: () => _modelGateway.readyFor(ModelScene.segmentation),
      ),
      rollingCleaner: RollingCleanSegmentService(
        chat: _meteredChat,
        modelResolver: () => _modelGateway.modelFor(ModelScene.polish),
        ready: () => _modelGateway.readyFor(ModelScene.polish),
        resolveRoot: _recordingStore.root,
        voiceprintStore: _store.voiceprintStore,
        agentConfig: _agentConfig,
      ),
      voiceprintStore: _store.voiceprintStore,
      multiTrackReconciler: MultiTrackReconciler(
        chat: _meteredChat,
        modelResolver: () => _modelGateway.modelFor(ModelScene.polish),
        ready: () => _modelGateway.readyFor(ModelScene.polish),
      ),
      bleDeviceLabelResolver: () => _device.activeRecordingDeviceLabel,
      apmSourceSampleRateResolver: _device.apmSourceSampleRateHzFor,
      localQuotaAllowTranscribe: () =>
          _modelManager.effectiveAsrMode == 'byo_cloud' ||
          _membership.canTranscribeLocally,
      onLocalTranscribed: (ms) =>
          unawaited(_membership.recordLocalTranscriptionMs(ms)),
    );
    _membership.onLocalQuotaUnlocked = () =>
        unawaited(_store.processPendingRecordings());
    _store.attachPipeline(
      pipeline: _pipeline,
      store: _recordingStore,
      generator: _summaries,
      status: _recordingStatus,
    );
    _store.deferredBatchTranscription = true;
    _syncTranscribeCycle();
    _agentConfig.addListener(_syncTranscribeCycle);
    _agentChat = AgentChatController(
      appStore: _store,
      agentConfig: _agentConfig,
      gateway: _modelGateway,
      healthStore: _healthSignals.store,
    );
    _memorySearch = MemorySearchService(
      index: LocalMemoryIndex(),
      corpus: () => MemoryCorpus(
        events: _store.eventsWithResolvedSpeakers(),
        summaries: _store.summariesWithResolvedSpeakers(),
      ),
      chat: (turns) => _modelGateway.chat([
        for (final turn in turns)
          ChatMessage(role: turn.role, content: turn.content),
      ], scene: ModelScene.agent),
    );
    _mediaBackup = MediaBackupService(agentConfig: _agentConfig);
    _store.mediaBackup = _mediaBackup;
    _store.photoSyncEnabled = () => _agentConfig.photoLinkEnabled;
    _store.hardwareMediaBackupEnabled = () =>
        _agentConfig.saveHardwareMediaToAlbum || _agentConfig.icloudSyncEnabled;
    _store.deviceGateway = () => _device.gateway;
    _device.attachAgentConfig(_agentConfig);
    _device.isExternalBleSyncBusy = () =>
        _pipeline.isBusy || _store.isHardwareCameraSyncBusy;
    _device.onManualBleSync = () => _store.syncRecordings();
    _device.onBleReconnectedNeedSync = (_) => _store.syncAfterBleReconnect(
      flushWatch: _device.flushWatchRecordingSlice,
      flushPhone: _device.flushPhoneRecordingSlice,
      pullBleFiles: _device.activeCapabilities.hasFileSync,
    );
    _cloudSelection = _currentCloudSelection;
    _modelProviders.addListener(_onCloudSelectionChanged);
    _agentConfig.addListener(_onCloudSelectionChanged);
    widget.uiStyle?.addListener(_onUiStyleChanged);
    unawaited(_initDeviceAndRestore());
    unawaited(_boot());
    if (dev != null) {
      dev!
        ..store = _store
        ..device = _device
        ..auth = _auth;
    }
  }

  (ModelProvider, ModelProviderProfile?, bool) get _currentCloudSelection {
    final provider = _modelProviders.activeProvider;
    return (
      provider,
      provider == ModelProvider.wainao
          ? null
          : _modelProviders.profileFor(provider),
      _agentConfig.cloudEnabled,
    );
  }

  void _onCloudSelectionChanged() {
    final selection = _currentCloudSelection;
    if (_cloudSelection == selection) return;
    _cloudSelection = selection;
    if (!_booted || !_auth.isSignedIn || !selection.$3) return;
    if (selection.$1 == ModelProvider.wainao) {
      unawaited(_continuePendingAfterModels(_discoverAndSyncModels()));
    } else {
      unawaited(_store.processPendingRecordings());
    }
  }

  Future<void> _discoverAndSyncModels() async {
    if (_modelGateway.usesExternalProvider) return;
    await _modelGateway.discoverModels();
    _agentConfig.syncGatewayModels(
      _modelGateway.discoveredTextModels,
      primaryTextModel: _modelGateway.textModel,
    );
  }

  /// 启动装载：等鉴权恢复 → 并行拉取模型目录与本地历史 → 等模型目录就绪后继续处理未完录音。
  Future<void> _boot() async {
    await _auth.ready;
    _wasSignedIn = _auth.isSignedIn;
    // 无论是否已登录，后台自动检查并补齐端侧语音模型（iOS Apple-Hosted / RC_MODEL_BASE）。
    unawaited(_modelManager.autoEnsureInstalled());
    Future<void>? discoverFuture;
    if (_auth.isSignedIn) {
      discoverFuture = _discoverAndSyncModels();
      // 已登录用户后台预热微信 SDK 与社会化渠道（决定设置页/登出后入口可用性），不阻塞启动。
      unawaited(_auth.prewarmWechat());
      unawaited(_auth.prewarmSocialProviders());
    } else {
      // 未登录：并行预热微信 SDK 与线上可用社会化渠道（均内部吞异常 + 短超时），不卡住 Splash。
      await Future.wait([
        _auth.prewarmWechat(),
        _auth.prewarmSocialProviders(),
      ]);
    }
    await _store.init();
    unawaited(_membership.backfillCurrentMonthUsage(_store.recordingFiles));
    unawaited(_membership.refreshStoreKit());
    await _startScheduler();
    if (mounted) setState(() => _booted = true);
    // 有本地未完成的录音就继续处理（不访问设备）；等模型目录探测完再触发云端清洗
    unawaited(_continuePendingAfterModels(discoverFuture));
  }

  Future<String> _transcribeSliceForAgent(
    Float32List samples, {
    int sampleRate = 16000,
  }) async {
    return transcribeVoiceCommandWithDualFallback(
      samples,
      sampleRate: sampleRate,
      systemSpeech: _systemSpeech,
      localAsr: _asr.localEngine,
      installer: _installer,
      modelProvider: _models,
      preferSenseVoice: _agentConfig.preferredAsrEngine == 'sensevoice',
    );
  }

  Future<String?> _lookupExistingTranscript(int startMs, int endMs) async {
    final files = await _recordingStore.loadAll();
    for (final file in files) {
      if (file.startAtMs <= 0 || file.durationMs <= 0) continue;
      final fileEndMs = file.startAtMs + file.durationMs;
      if (fileEndMs < endMs - 500 || file.startAtMs > endMs) continue;
      final texts = <String>[];
      if (file.turns.isNotEmpty) {
        for (final t in file.turns) {
          final absStart = file.startAtMs + t.startMs;
          final absEnd = file.startAtMs + t.endMs;
          if (absEnd > startMs &&
              absStart < endMs &&
              t.text.trim().isNotEmpty) {
            texts.add(t.text.trim());
          }
        }
      } else {
        for (final u in file.utterances) {
          final absStart = file.startAtMs + u.startMs;
          final absEnd = file.startAtMs + u.endMs;
          if (absEnd > startMs &&
              absStart < endMs &&
              u.text.trim().isNotEmpty) {
            texts.add(u.text.trim());
          }
        }
      }
      final joined = texts.join(' ').trim();
      if (joined.isNotEmpty) return joined;
    }
    return null;
  }

  Future<void> _startScheduler() async {
    KeyValueStore backing;
    try {
      backing = await PrefsStore.open();
    } catch (_) {
      backing = InMemoryStore();
    }
    final scheduler = TaskScheduler(store: JsonStore(store: backing));
    await scheduler.load();
    final organize = OrganizePassService(
      chat: _meteredChat.withInner(
        ModelGatewayChatCompletion(_modelGateway, scene: ModelScene.organize),
      ),
      modelResolver: () => _modelGateway.modelFor(ModelScene.organize),
      ready: () => _modelGateway.readyFor(ModelScene.organize),
    );
    registerCleaningHandlers(
      scheduler: scheduler,
      store: _store,
      pipeline: _pipeline,
      meter: _meteredChat,
      organize: organize,
      agentConfig: _agentConfig,
    );
    registerExternalDataSyncHandler(
      scheduler: scheduler,
      appStore: _store,
      getNoteStore: GetNoteSyncStore.instance,
      externalHub: ExternalDataHubStore.instance,
    );
    await scheduler.ensureTasks([
      ...defaultCleaningTasks(shortMinutes: _agentConfig.cleanCycleMinutes),
      ...defaultExternalDataTasks(),
    ]);
    final short = scheduler.taskById(CleaningTaskIds.short);
    if (short != null &&
        short.schedule.mode == 'interval' &&
        short.schedule.everyMinutes != _agentConfig.cleanCycleMinutes) {
      await _agentConfig.setCleanCycleMinutes(short.schedule.everyMinutes);
    }
    bindCleaningCycle(scheduler, _agentConfig);
    _scheduler = scheduler;
    _store.attachTaskScheduler(scheduler);
    final runner = InAppTaskRunner(scheduler);
    _taskRunner = runner;
    runner.start();
  }

  Future<void> _continuePendingAfterModels(Future<void>? discoverFuture) async {
    if (discoverFuture != null) {
      await discoverFuture.timeout(
        const Duration(seconds: 6),
        onTimeout: () {},
      );
    }
    await _store.processPendingRecordings();
  }

  void _onAuthChanged() {
    final signedIn = _auth.isSignedIn;
    if (_wasSignedIn && !signedIn) {
      unawaited(_device.stopAllRecordingsForSignOut());
      _device.closeSheet();
      _store.go(RootTab.timeline);
    } else if (!_wasSignedIn && signedIn) {
      unawaited(
        _discoverAndSyncModels().then((_) => _store.processPendingRecordings()),
      );
      unawaited(_membership.refreshStoreKit());
    }
    _wasSignedIn = signedIn;
  }

  void _onUiStyleChanged() {
    final style = widget.uiStyle?.activeStyleId ?? RCUIStyleId.warmPaper;
    unawaited(_device.watchHardware.setUiStyle(style.wireId));
  }

  Future<void> _initDeviceAndRestore() async {
    await _device.watchHardware.setUiStyle(
      (widget.uiStyle?.activeStyleId ?? RCUIStyleId.warmPaper).wireId,
    );
    await _device.setWatchLinkEnabled(_agentConfig.watchLinkEnabled);
    await _device.setExtHardwareEnabled(
      omi: _agentConfig.omiLinkEnabled,
      feishu: _agentConfig.feishuLinkEnabled,
      iflytekA1: _agentConfig.iflytekA1LinkEnabled,
      ae20: _agentConfig.ae20LinkEnabled,
      recpoint: _agentConfig.recpointLinkEnabled,
      pocket: _agentConfig.pocketLinkEnabled,
      limitless: _agentConfig.limitlessLinkEnabled,
    );
    if (!mounted) return;
    await _device.restoreLink();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _auth.notifyAppResumed();
      _store.setAppBackgrounded(false);
      _taskRunner?.start();
      _device.handleAppResumed();
      final top = _store.stackTop;
      if (top != null && top.type == 'sum') {
        unawaited(_store.resumePausedSummary(top.id));
      }
    } else if (state == AppLifecycleState.inactive) {
      // iOS willResignActive 阶段抢先停掉 Metal/流式生成并缓存检查点，防切后台崩溃
      unawaited(_store.pauseGeneratingSummaryForBackground());
      unawaited(_localLlm.pauseAndDrainForBackground());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _store.setAppBackgrounded(true);
      _taskRunner?.stop();
      _device.handleAppBackgrounded();
      unawaited(_store.pauseGeneratingSummaryForBackground());
      unawaited(_localLlm.pauseAndDrainForBackground());
      unawaited(_trimMemoryForBackground());
    }
  }

  @override
  void didHaveMemoryPressure() {
    unawaited(_trimMemoryForBackground(aggressive: true));
  }

  Future<void> _trimMemoryForBackground({bool aggressive = false}) async {
    try {
      final cache = PaintingBinding.instance.imageCache;
      cache.clear();
      if (aggressive) {
        cache.clearLiveImages();
      }
    } on Object {
      // 测试环境未初始化图片缓存时忽略
    }
    _store.trimMemoryCache();
    _recordingStore.clearMemoryCache();
    if (!_device.isPhoneRecording) {
      _device.phoneRingBuffer.clear();
    }
    await _agentChat.releaseBackgroundMemory();
    await _memoryGuard.releaseAll(
      reason: aggressive ? 'memory_pressure' : 'background',
    );
    await _asr.releaseMemory();
    await const BluetoothPermission().trimNativeMemory();
  }

  void _syncTranscribeCycle() {
    _store.transcribeCycleMinutes = _agentConfig.transcribeCycleMinutes;
    _store.setShowTrivialClusters(_agentConfig.showTrivialClusters);
    _recordingStatus.transcribeCycleMinutes =
        _agentConfig.transcribeCycleMinutes;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _agentConfig.removeListener(_syncTranscribeCycle);
    _taskRunner?.stop();
    _scheduler?.dispose();
    _auth.removeListener(_onAuthChanged);
    _modelProviders.removeListener(_onCloudSelectionChanged);
    _agentConfig.removeListener(_onCloudSelectionChanged);
    widget.uiStyle?.removeListener(_onUiStyleChanged);
    _device.dispose();
    _store.dispose();
    _recordingStatus.dispose();
    _agentChat.dispose();
    _localLlm.dispose();
    _memoryGuard.dispose();
    unawaited(_memorySearch.close());
    _healthSignals.dispose();
    _mediaBackup.dispose();
    _modelManager.dispose();
    _membership.onLocalQuotaUnlocked = null;
    if (widget.membership == null) _membership.dispose();
    if (widget.agentConfig == null) _agentConfig.dispose();
    unawaited(_asr.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      key: _shotKey,
      child: ListenableBuilder(
        listenable: _auth,
        builder: (context, _) {
          if (!_booted) {
            return const _Splash();
          }
          if (_auth.isSignedIn) {
            return AppShell(
              store: _store,
              device: _device,
              recordingStatus: _recordingStatus,
              modelManager: _modelManager,
              modelGateway: _modelGateway,
              settings: _settings,
              agentConfig: _agentConfig,
              authService: _auth,
              mediaBackup: _mediaBackup,
              healthSignals: _healthSignals,
              getNoteStore: GetNoteSyncStore.instance,
              externalDataHub: ExternalDataHubStore.instance,
              memorySearch: _memorySearch,
              agentChat: _agentChat,
              transcribeSamples: _transcribeSliceForAgent,
              lookupExistingTranscript: _lookupExistingTranscript,
              uiStyle: widget.uiStyle,
              membership: _membership,
              memoryGuard: _memoryGuard,
              localLlm: _localLlm,
              showShakeFeedbackGuide: true,
              prefs: widget.prefs,
              recordingStore: _recordingStore,
            );
          }
          return LoginPage(
            auth: _auth,
            onSignedIn: () => unawaited(_discoverAndSyncModels()),
          );
        },
      ),
    );
  }
}

/// 启动态：等鉴权恢复与本地数据装载，避免"登录页闪一下又进主页"。
class _Splash extends StatelessWidget {
  const _Splash();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      body: const Center(
        key: Key('app-splash'),
        child: SizedBox(
          width: 22,
          height: 22,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      ),
    );
  }
}
