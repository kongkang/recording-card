/// 应用外壳 —— 窄屏（顶栏面包屑 + 底栏导航，子页隐藏底栏）与
/// 宽屏 ≥720px 双栏（左栏 Timeline 常显 + 右栏详情/空态，面包屑停用、面板内返回）。
library;

import 'dart:async';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/device/card_gateway.dart';
import '../core/platform/crash_guard.dart';
import '../core/storage/storage.dart';
import '../core/store/agent_config_store.dart';
import '../core/store/app_store.dart';
import '../core/store/device_store.dart';
import '../core/store/membership_store.dart';
import '../core/store/settings_store.dart';
import '../core/store/ui_style_store.dart';
import '../core/theme/tokens.dart';
import '../core/utils/rc_haptics.dart';
import '../services/agent/agent_chat_controller.dart';
import '../services/agent/hardware_agent_task_coordinator.dart';
import '../services/ai/local_llm_service.dart';
import '../services/ai/local_model_memory_guard.dart';
import '../services/audio/live_audio_recorder.dart';
import '../services/audio/pcm_ring_buffer.dart';
import '../services/audio/recording_status.dart';
import '../services/auth_service.dart';
import '../services/external_data/external_data_hub_store.dart';
import '../services/external_data/getnote_sync_store.dart';
import '../services/feedback/auto_diagnostics_reporter.dart';
import '../services/feedback/feedback_api_client.dart';
import '../services/feedback/feedback_voice_recorder.dart';
import '../services/feedback/shake_detector_service.dart';
import '../services/health/health_signal_controller.dart';
import '../services/keyboard/voice_keyboard_ipc.dart';
import '../services/keyboard/voice_keyboard_pipeline.dart';
import '../services/media/media_backup_service.dart';
import '../services/memory/memory_search_scope.dart';
import '../services/memory/memory_search_service.dart';
import '../services/net/model_gateway.dart';
import '../services/photos/photo_library_service.dart';
import '../services/recordings/recording_store.dart';
import '../services/transcribe/asr_models.dart';
import '../services/transcribe/local_asr_service.dart';
import '../services/transcribe/model_manager_controller.dart';
import '../services/transcribe/speech_engine.dart';
import '../services/transcribe/speech_models.dart';
import '../services/transcribe/system_speech_client.dart';
import '../widgets/legacy_upgrade_sheet.dart';
import '../widgets/os1_ai_space.dart';
import '../widgets/store_scope.dart';
import 'detail_page.dart';
import 'feedback_sheet.dart';
import 'setting_page.dart';
import 'demand_page.dart';
import 'focused_timeline_page.dart';
import 'settings/setting_sub_page.dart';
import 'status_sheet.dart';
import 'styles/styled_chrome.dart';
import 'summary_result_page.dart';
import 'timeline_page.dart';
import 'unclassified_photos_page.dart';

const _desktopCommands = MethodChannel('com.reai.recordingcard/desktop');

/// 硬件按键 / Action Button 语音指令双路离线转写：
/// 优先尝试系统端侧识别（[SystemSpeechClient]，`language: 'auto'`）；
/// 若系统识别抛错或返回空文本，自动回退到本地 SenseVoice（`language: 'auto'`）。
/// 若用户已显式指定首选 SenseVoice，则先跑 SenseVoice，不可用或为空时回退系统识别。
Future<String> transcribeVoiceCommandWithDualFallback(
  Float32List samples, {
  int sampleRate = 16000,
  SystemSpeechClient? systemSpeech,
  SpeechEngine? localAsr,
  Future<SpeechEngine?> Function()? resolveLocalAsr,
  ModelInstaller? installer,
  SpeechModelProvider? modelProvider,
  bool preferSenseVoice = false,
}) async {
  if (samples.isEmpty) return '';

  Future<String> trySystem() async {
    final sys = systemSpeech ?? SystemSpeechClient();
    await sys.requestAuthorization();
    final res = await sys.transcribeSamples(
      samples,
      sampleRate: sampleRate,
      language: 'auto',
    );
    return res.text.trim();
  }

  Future<({bool attempted, String text})> trySenseVoice() async {
    String? modelPath;
    String? tokensPath;
    if (modelProvider != null) {
      final resolved = await modelProvider.resolve();
      if (resolved != null &&
          !resolved.usesSystemAsr &&
          resolved.asrModelPath.isNotEmpty &&
          resolved.tokensPath.isNotEmpty) {
        modelPath = resolved.asrModelPath;
        tokensPath = resolved.tokensPath;
      }
    }
    if ((modelPath == null || tokensPath == null) && installer != null) {
      final asr = await installer.status(senseVoiceSpec);
      if (asr.installed) {
        modelPath = await installer.resolve(senseVoiceSpec, 'model.int8.onnx');
        tokensPath = await installer.resolve(senseVoiceSpec, 'tokens.txt');
      }
    }
    if (modelPath == null ||
        modelPath.isEmpty ||
        tokensPath == null ||
        tokensPath.isEmpty) {
      return (attempted: false, text: '');
    }
    final engine =
        localAsr ?? (resolveLocalAsr != null ? await resolveLocalAsr() : null);
    if (engine == null) {
      return (attempted: false, text: '');
    }
    await engine.load(
      modelPath: modelPath,
      tokensPath: tokensPath,
      language: 'auto',
    );
    final res = await engine.transcribe(samples, sampleRate: sampleRate);
    return (attempted: true, text: res.text.trim());
  }

  if (preferSenseVoice) {
    Object? localErr;
    try {
      final local = await trySenseVoice();
      if (local.text.isNotEmpty) return local.text;
    } on Object catch (e) {
      localErr = e;
    }
    try {
      final sysText = await trySystem();
      if (sysText.isNotEmpty) return sysText;
    } on Object {
      if (localErr != null) Error.throwWithStackTrace(localErr, StackTrace.current);
      rethrow;
    }
    return '';
  }

  Object? sysErr;
  try {
    final sysText = await trySystem();
    if (sysText.isNotEmpty) return sysText;
  } on Object catch (e) {
    sysErr = e;
  }

  final local = await trySenseVoice();
  if (local.text.isNotEmpty) return local.text;
  if (!local.attempted && sysErr != null) {
    throw sysErr;
  }
  return '';
}

class AppShell extends StatefulWidget {
  const AppShell({
    super.key,
    required this.store,
    this.device,
    this.recordingStatus,
    this.modelManager,
    this.modelGateway,
    this.settings,
    this.agentConfig,
    this.liveAudio,
    this.authService,
    this.photoLibrary,
    this.mediaBackup,
    this.healthSignals,
    this.getNoteStore,
    this.externalDataHub,
    this.memorySearch,
    this.agentChat,
    this.hardwareAgentCoordinator,
    this.transcribeSamples,
    this.systemSpeech,
    this.fallbackLocalAsr,
    this.modelInstaller,
    this.lookupExistingTranscript,
    this.supportsDynamicIslandOverride,
    this.onDeviceCreated,
    this.clock,
    this.crashStore,
    this.uiStyle,
    this.membership,
    this.memoryGuard,
    this.localLlm,
    this.voiceKeyboardPipeline,
    this.onClearAllLocalData,
    this.showShakeFeedbackGuide = false,
    this.shakeBackend,
    this.feedbackApiClient,
    this.feedbackAudioBackend,
    this.prefs,
    this.recordingStore,
  });

  final AppStore store;
  final DeviceStore? device;
  final RecordingStatusController? recordingStatus;
  final ModelManagerController? modelManager;
  final ModelGateway? modelGateway;
  final SettingsStore? settings;
  final AgentConfigStore? agentConfig;
  final LiveAudioRecorder? liveAudio;
  final AuthService? authService;
  final PhotoLibraryService? photoLibrary;
  final MediaBackupService? mediaBackup;
  final HealthSignalController? healthSignals;
  final GetNoteSyncStore? getNoteStore;
  final ExternalDataHubStore? externalDataHub;
  final MemorySearchService? memorySearch;
  final AgentChatController? agentChat;
  final HardwareAgentTaskCoordinator? hardwareAgentCoordinator;
  final SliceTranscribeFn? transcribeSamples;
  final SystemSpeechClient? systemSpeech;
  final SpeechEngine? fallbackLocalAsr;
  final ModelInstaller? modelInstaller;
  final TranscriptLookupFn? lookupExistingTranscript;
  final bool? supportsDynamicIslandOverride;
  final void Function(DeviceStore)? onDeviceCreated;
  final DateTime Function()? clock;
  final KeyValueStore? crashStore;
  final UIStyleStore? uiStyle;
  final MembershipStore? membership;
  final LocalModelMemoryGuard? memoryGuard;
  final LocalLlmService? localLlm;
  final VoiceKeyboardPipelineService? voiceKeyboardPipeline;
  final Future<void> Function()? onClearAllLocalData;
  final bool showShakeFeedbackGuide;
  final ShakeBackend? shakeBackend;
  final FeedbackApiClient? feedbackApiClient;
  final FeedbackAudioBackend? feedbackAudioBackend;
  final KeyValueStore? prefs;
  final RecordingStore? recordingStore;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> with WidgetsBindingObserver {
  late final DeviceStore _device = widget.device ?? DeviceStore();
  late final RecordingStatusController _recording =
      widget.recordingStatus ?? RecordingStatusController();
  late final SettingsStore _fallbackSettings = SettingsStore(
    store: InMemoryStore(),
    hasExistingHistory:
        widget.store.events.isNotEmpty ||
        widget.store.recordingFiles.isNotEmpty ||
        widget.store.summaries.isNotEmpty,
  );
  SettingsStore get _settings => widget.settings ?? _fallbackSettings;

  late final AgentConfigStore _agentConfig =
      widget.agentConfig ?? AgentConfigStore(store: InMemoryStore());
  late final AgentChatController _agentChat =
      widget.agentChat ??
      AgentChatController(
        appStore: widget.store,
        agentConfig: _agentConfig,
        healthStore: widget.healthSignals?.store,
      );

  /// 实时音频接收器：录音期间边录边把 PCM 收进本地，按可配置窗口（默认 1 分钟）切片即刻送本地 ASR 转写落库。
  late final bool _ownsLiveAudio = widget.liveAudio == null;
  late final LiveAudioRecorder _liveAudio =
      widget.liveAudio ??
      LiveAudioRecorder(
        gateway: _device.gateway,
        sliceDuration: _agentConfig.recordingSliceDuration,
      );
  late final PhotoLibraryService _photoLib =
      widget.photoLibrary ?? const PhotoLibraryService();
  late final bool _ownsMediaBackup =
      widget.mediaBackup == null && widget.store.mediaBackup == null;
  late final MediaBackupService _mediaBackup =
      widget.mediaBackup ??
      widget.store.mediaBackup ??
      MediaBackupService(
        agentConfig: _agentConfig,
        photoLibrary: _photoLib,
      );
  late bool _lastICloudEnabled = _agentConfig.icloudSyncEnabled;
  late ICloudSyncScope _lastICloudScope = _agentConfig.icloudSyncScope;
  late final HardwareAgentTaskCoordinator _hwAgent;
  late final bool _ownsHwAgent = widget.hardwareAgentCoordinator == null;
  VoiceKeyboardPipelineService? _voiceKeyboard;
  MethodChannelVoiceKeyboardIpc? _ownedVoiceKeyboardIpc;
  LocalLlmService? _ownedLocalLlm;
  bool _isAppInForeground = true;
  StreamSubscription<RealtimeAudioEvent>? _kbdBleSub;
  StreamController<Uint8List>? _kbdBleCtrl;
  StreamSubscription<LiveAudioSlice>? _liveSliceSub;
  StreamSubscription<LiveAudioSlice>? _phoneSliceSub;
  StreamSubscription<LiveAudioSlice>? _watchSliceSub;
  LocalAsrService? _ownedFallbackAsr;
  late DateTime _lastCalendarDay = DateUtils.dateOnly(_now());
  bool _supportsDynamicIsland = false;
  bool _askedPhotoPermThisSession = false;
  late RootTab _lastRootTab = widget.store.rootTab;
  bool _ownsBleReconnectSyncCb = false;
  final _primaryScrollProxy = _DelegatingPrimaryScrollController();
  late final ShakeDetectorService _shakeDetector = ShakeDetectorService(
    backend: widget.shakeBackend,
  );
  late final AutoDiagnosticsReporter _autoDiag = AutoDiagnosticsReporter(
    apiClient: widget.feedbackApiClient,
    prefs: widget.prefs,
    clock: widget.clock,
  );
  bool _feedbackOpen = false;
  bool _shakeGuideChecked = false;

  DateTime _now() => (widget.clock ?? DateTime.now)();

  bool get _resolvedSupportsDynamicIsland =>
      widget.supportsDynamicIslandOverride ?? _supportsDynamicIsland;

  Future<String> _defaultTranscribeSamples(
    Float32List samples, {
    int sampleRate = 16000,
  }) async {
    final preferSv = _agentConfig.preferredAsrEngine == 'sensevoice';
    if (widget.transcribeSamples != null) {
      if (widget.systemSpeech != null && !preferSv) {
        try {
          await widget.systemSpeech!.requestAuthorization();
          final sys = await widget.systemSpeech!.transcribeSamples(
            samples,
            sampleRate: sampleRate,
            language: 'auto',
          );
          if (sys.text.trim().isNotEmpty) return sys.text.trim();
        } on Object {
          // 系统识别失败时自动回退至本地 SenseVoice 回调
        }
      }
      return widget.transcribeSamples!(samples, sampleRate: sampleRate);
    }
    return transcribeVoiceCommandWithDualFallback(
      samples,
      sampleRate: sampleRate,
      systemSpeech: widget.systemSpeech,
      localAsr: widget.fallbackLocalAsr,
      resolveLocalAsr: () async => _ownedFallbackAsr ??= LocalAsrService(
        idleReleaseDelay: const Duration(seconds: 20),
      ),
      installer: widget.modelInstaller ?? ModelInstaller(),
      preferSenseVoice: preferSv,
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.store.addListener(_onStoreTabChanged);
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      _desktopCommands.setMethodCallHandler(_onDesktopCommand);
    }
    if (widget.device == null) widget.onDeviceCreated?.call(_device);
    // 让 store 知道设备在不在：没连卡时下拉不要去取回录音，更不该报"整理中断"。
    // 已经有人显式接线时不覆盖（测试用假设备，外壳不该抢方向盘）。
    widget.store.deviceConnected ??= () => _device.isConnected;
    _device.onAutoSyncMissedData ??= () => widget.store.syncRecordings();
    _device.onExplicitRecordingStopped ??= (sessionId, lane) {
      unawaited(
        widget.store.noteExplicitRecordingStopped(
          sessionId: sessionId,
          lane: lane,
        ),
      );
    };
    if (widget.store.hasPipeline) {
      _device.onApFastSync ??= () => widget.store.syncRecordingsViaAp();
    }
    _liveAudio.onAudioSamples = (pcm) {
      _device.onRealtimePcmSamplesForSilenceCheck(pcm);
      _recording.levels.addPcm(pcm);
      _voiceKeyboard?.ingestLivePcmFrame(pcm);
    };
    _device.onPhonePcmSamples = (pcm) {
      _recording.levels.addPcm(pcm);
      _voiceKeyboard?.ingestLivePcmFrame(pcm);
    };
    _device.addListener(_onDeviceChangedForKeyboard);
    if (widget.voiceKeyboardPipeline != null) {
      _voiceKeyboard = widget.voiceKeyboardPipeline;
    } else if (!Platform.environment.containsKey('FLUTTER_TEST') &&
        Platform.isIOS) {
      final ipc = MethodChannelVoiceKeyboardIpc();
      _ownedVoiceKeyboardIpc = ipc;
      final guard = widget.memoryGuard ?? LocalModelMemoryGuard();
      final llm =
          widget.localLlm ?? (_ownedLocalLlm = LocalLlmService(memoryGuard: guard));
      _voiceKeyboard = VoiceKeyboardPipelineService(
        resolveCapability: _resolveKeyboardCapability,
        resolveActiveRingBuffer: _resolveKeyboardRingBuffer,
        lastPcmAtMsResolver: () => _device.lastPhoneMicPcmAtMs,
        startTempBleRealtimeStream: _startKeyboardTempBleStream,
        stopTempBleRealtimeStream: _stopKeyboardTempBleStream,
        startTempPhoneMicCapture: _device.startTempKeyboardPhoneMic,
        stopTempPhoneMicCapture: _device.stopTempKeyboardPhoneMic,
        armFromDeepLink: _armKeyboardFromDeepLink,
        isInForeground: () => _isAppInForeground,
        startWatchDictation: _device.watchHardware.startDictation,
        stopWatchDictation: _device.watchHardware.stopDictation,
        cancelWatchDictation: _device.watchHardware.cancelDictation,
        watchDictationLevels: _device.watchHardware.dictationLevels,
        onKeyboardActivity: _device.touchKeyboardStandbyMic,
        onReleaseKeyboardStandbyMic: _device.stopKeyboardStandbyMic,
        enablePolish: false,
        memoryGuard: guard,
        transcribeSamples: _transcribeKeyboardSamples,
        localLlm: llm,
        cloudPolishFallback: (raw) async => raw,
        cloudReady: () => false,
        hotwordsResolver: () => _agentConfig.hotwords,
        ipc: ipc,
      );
    }
    widget.store.deviceRecording ??= () =>
        _device.isRecording ||
        _device.isPhoneRecording ||
        _device.isWatchFallbackRecording;
    widget.store.flushActiveRecordingSlice ??= () async {
      if (_liveAudio.isRunning) {
        return _liveAudio.flushActiveSlice();
      }
      if (_device.isWatchFallbackRecording ||
          (_device.isConnected && _device.activeKind == DeviceKind.appleWatch)) {
        return _device.flushWatchRecordingSlice();
      }
      if (_device.isPhoneRecording) {
        return _device.flushPhoneRecordingSlice();
      }
      return false;
    };
    if (_device.onBleReconnectedNeedSync == null) {
      _ownsBleReconnectSyncCb = true;
      _device.onBleReconnectedNeedSync = (_) => widget.store.syncAfterBleReconnect(
        flushWatch: _device.flushWatchRecordingSlice,
        flushPhone: _device.flushPhoneRecordingSlice,
        pullBleFiles: _device.activeCapabilities.hasFileSync,
      );
    }
    widget.store.deviceHasCameraMedia ??= () =>
        _device.activeCapabilities.hasCameraMedia;
    widget.store.photoLibrary = _photoLib;
    widget.store.mediaBackup ??= _mediaBackup;
    _mediaBackup.updatePhotoLibrary(_photoLib);
    unawaited(_mediaBackup.ensureLoaded());
    widget.store.photoSyncEnabled ??= () => _agentConfig.photoLinkEnabled;
    widget.store.hardwareMediaBackupEnabled ??= () =>
        _agentConfig.saveHardwareMediaToAlbum || _agentConfig.icloudSyncEnabled;
    widget.store.deviceGateway ??= () => _device.gateway;
    _device.attachAgentConfig(_agentConfig);
    _device.onDiagnosticError ??= (category, error, {elapsedMs}) async {
      unawaited(
        _autoDiag.reportFailure(
          category: category,
          errorSummary: error,
          agentConfig: _agentConfig,
          device: _device,
          auth: widget.authService,
          modelManager: widget.modelManager,
          modelGateway: widget.modelGateway,
          crashStore: widget.crashStore,
          elapsedMs: elapsedMs,
        ),
      );
    };
    widget.store.onSyncFailureDiagnostic ??= (error) => unawaited(
      _autoDiag.reportFailure(
        category: 'sync_failed',
        errorSummary: error,
        agentConfig: _agentConfig,
        device: _device,
        auth: widget.authService,
        modelManager: widget.modelManager,
        modelGateway: widget.modelGateway,
        crashStore: widget.crashStore,
      ),
    );
    _device.isExternalBleSyncBusy ??= () => widget.store.isHardwareCameraSyncBusy;
    _device.onHardwarePhotoCaptured ??= () {
      if (_device.isConnected &&
          _device.activeCapabilities.hasCameraMedia &&
          !_device.isCameraCaptureInFlight) {
        unawaited(widget.store.syncHardwareCameraPhotos(_device.gateway));
      }
    };
    void saveSlice(LiveAudioSlice slice) {
      // 入库失败已由 AppStore 记录并通知界面，避免流监听再抛未处理异常。
      widget.store.ingestLiveSlice(slice).ignore();
    }

    _liveSliceSub = _liveAudio.slices.listen(saveSlice);
    _phoneSliceSub = _device.phoneAudioSlices.listen(saveSlice);
    _watchSliceSub = _device.watchAudioSlices.listen(saveSlice);
    if (_ownsLiveAudio) {
      _device.setRecordingSliceDuration(_agentConfig.recordingSliceDuration);
    }
    _device.setIslandEnabled(_agentConfig.islandEnabled);
    if (_agentConfig.watchLinkEnabled != _device.watchHardware.linkEnabled) {
      unawaited(
        _device.setWatchLinkEnabled(_agentConfig.watchLinkEnabled).then((_) {
          if (_agentConfig.watchLinkEnabled) {
            final style =
                widget.uiStyle?.activeStyleId ?? RCUIStyleId.warmPaper;
            unawaited(_device.watchHardware.setUiStyle(style.wireId));
          }
        }),
      );
    }
    _agentConfig.addListener(_syncAgentIslandConfig);
    _hwAgent =
        widget.hardwareAgentCoordinator ??
        HardwareAgentTaskCoordinator(
          device: _device,
          agentConfig: _agentConfig,
          agentChat: _agentChat,
          liveAudio: _liveAudio,
          photoLibrary: _photoLib,
          mediaBackup: _mediaBackup,
          transcribeSamples: _defaultTranscribeSamples,
          lookupExistingTranscript: widget.lookupExistingTranscript,
        );
    _device.liveActivityService.onActionButtonAgent = () {
      unawaited(_hwAgent.handleIphoneAgentTrigger());
    };
    _device.liveActivityService.onActionButtonToggle = () {
      if (_agentConfig.iphoneActionButtonBehavior ==
          IphoneActionButtonBehavior.agentVoice) {
        unawaited(_hwAgent.handleIphoneAgentTrigger());
        return;
      }
      if (_device.isConnected) {
        unawaited(_device.toggleRecording());
      } else {
        unawaited(
          _device.togglePhoneRecording(
            islandEnabled: _agentConfig.islandEnabled,
          ),
        );
      }
    };
    if (widget.supportsDynamicIslandOverride == null) {
      unawaited(_loadLiveActivityCaps());
    }
    // Timeline 顶部状态块在录音期间一直显示计时：由外壳持有设备时钟
    _device.retainClock();
    _device.addListener(_syncRecordingStatus);
    _syncRecordingStatus();
    // 启动即核对一次蓝牙链路：若 _HomeGate 尚未发起或测试直接挂载外壳，核对上次设备与实况状态
    if (_device.linkState == LinkState.unknown &&
        !_device.isLinkBusy &&
        !_device.isRestoreInFlight) {
      unawaited(_device.restoreLink());
    }
    if (widget.shakeBackend != null ||
        !Platform.environment.containsKey('FLUTTER_TEST')) {
      unawaited(_shakeDetector.start(_onShakeTriggered));
    }
    if (widget.showShakeFeedbackGuide) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(_maybeShowShakeGuide());
      });
    }
  }

  static const String _shakeGuideKey = 'rc.feedback.shakeGuideShown.v104';

  void _onShakeTriggered() {
    if (!mounted || _feedbackOpen) return;
    RCHaptics.medium();
    unawaited(
      _openFeedbackSheet(triggerSource: FeedbackTriggerSource.shake),
    );
  }

  Future<void> _openFeedbackSheet({
    required FeedbackTriggerSource triggerSource,
  }) async {
    if (!mounted || _feedbackOpen) return;
    _feedbackOpen = true;
    try {
      await FeedbackSheet.show(
        context,
        triggerSource: triggerSource,
        apiClient: widget.feedbackApiClient,
        audioBackend: widget.feedbackAudioBackend,
        device: _device,
        auth: widget.authService,
        modelManager: widget.modelManager,
        modelGateway: widget.modelGateway,
        recordingStore: widget.recordingStore,
        crashStore: widget.crashStore,
      );
    } finally {
      _feedbackOpen = false;
    }
  }

  Future<void> _maybeShowShakeGuide() async {
    if (_shakeGuideChecked || !mounted || !widget.showShakeFeedbackGuide) {
      return;
    }
    _shakeGuideChecked = true;
    KeyValueStore? kv = widget.prefs;
    if (kv == null && !Platform.environment.containsKey('FLUTTER_TEST')) {
      try {
        kv = await PrefsStore.open();
      } catch (_) {
        kv = null;
      }
    }
    try {
      if (await kv?.getBool(_shakeGuideKey) == true) return;
    } catch (_) {}
    if (!mounted) return;

    var openNow = false;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = ctx.rc;
        return AlertDialog(
          key: const Key('shake-feedback-guide-dialog'),
          backgroundColor: c.card,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          title: Row(
            children: [
              Icon(Icons.vibration_rounded, color: c.label, size: 22),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '遇到问题？使劲摇一摇手机',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
              ),
            ],
          ),
          content: Text(
            '使用过程中如果遇到报错、转写异常或有新需求想法，使劲摇一摇手机即可随时弹出反馈界面并带上诊断日志。\n\n你也可以随时在「设置」顶部点击「内容反馈」提交。',
            style: TextStyle(fontSize: 13.5, height: 1.55, color: c.ink),
          ),
          actions: [
            TextButton(
              key: const Key('shake-guide-try-btn'),
              onPressed: () {
                openNow = true;
                Navigator.of(ctx).pop();
              },
              child: Text('去试试反馈', style: TextStyle(color: c.info)),
            ),
            FilledButton(
              key: const Key('shake-guide-confirm'),
              style: FilledButton.styleFrom(
                backgroundColor: c.label,
                foregroundColor: c.card,
              ),
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('我知道了'),
            ),
          ],
        );
      },
    );
    try {
      await kv?.setBool(_shakeGuideKey, true);
    } catch (_) {}
    if (openNow && mounted) {
      unawaited(
        _openFeedbackSheet(triggerSource: FeedbackTriggerSource.settings),
      );
    }
  }

  Future<void> _loadLiveActivityCaps() async {
    final caps = await _device.liveActivityService.queryCapabilities();
    if (!mounted) return;
    if (_supportsDynamicIsland != caps.supportsDynamicIsland) {
      setState(() => _supportsDynamicIsland = caps.supportsDynamicIsland);
    }
  }

  /// 上一帧设备是否在录音：用来识别「刚停止录音」这个边沿，冲刷最后一段实时切片。
  bool _wasRecording = false;

  Future<void> _clearAllLocalData() async {
    final custom = widget.onClearAllLocalData;
    if (custom != null) {
      await custom();
      return;
    }
    await _device.stopAllRecordingsForSignOut();
    await widget.store.wipeAllLocalData();
    await widget.healthSignals?.clearAllSamples();
    await widget.memorySearch?.clearAll();
    await widget.membership?.resetLocalUsage();
    await _agentChat.clearHistory();
    await clearLastCrash(store: widget.crashStore);
  }

  Future<void> _ensurePhotoPermissionOnRecordStart() async {
    if (!_agentConfig.photoLinkEnabled || _askedPhotoPermThisSession) return;
    final status = await _photoLib.checkPermission();
    if (status == PhotoPermissionState.notDetermined) {
      _askedPhotoPermThisSession = true;
      await _photoLib.requestPermission();
    } else if (status == PhotoPermissionState.granted) {
      _askedPhotoPermThisSession = true;
    }
  }

  void _syncAgentIslandConfig() {
    _device.setIslandEnabled(_agentConfig.islandEnabled);
    if (_agentConfig.watchLinkEnabled != _device.watchHardware.linkEnabled) {
      unawaited(
        _device.setWatchLinkEnabled(_agentConfig.watchLinkEnabled).then((_) {
          if (_agentConfig.watchLinkEnabled) {
            final style =
                widget.uiStyle?.activeStyleId ?? RCUIStyleId.warmPaper;
            unawaited(_device.watchHardware.setUiStyle(style.wireId));
          }
        }),
      );
    }
    if (_ownsLiveAudio) {
      final dur = _agentConfig.recordingSliceDuration;
      _liveAudio.setSliceDuration(dur);
      _device.setRecordingSliceDuration(dur);
    }
    if (_agentConfig.omiLinkEnabled != _device.omiLinkEnabled ||
        _agentConfig.feishuLinkEnabled != _device.feishuLinkEnabled ||
        _agentConfig.iflytekA1LinkEnabled != _device.iflytekA1LinkEnabled ||
        _agentConfig.ae20LinkEnabled != _device.ae20LinkEnabled ||
        _agentConfig.recpointLinkEnabled != _device.recpointLinkEnabled ||
        _agentConfig.pocketLinkEnabled != _device.pocketLinkEnabled ||
        _agentConfig.limitlessLinkEnabled != _device.limitlessLinkEnabled) {
      unawaited(
        _device.setExtHardwareEnabled(
          omi: _agentConfig.omiLinkEnabled,
          feishu: _agentConfig.feishuLinkEnabled,
          iflytekA1: _agentConfig.iflytekA1LinkEnabled,
          ae20: _agentConfig.ae20LinkEnabled,
          recpoint: _agentConfig.recpointLinkEnabled,
          pocket: _agentConfig.pocketLinkEnabled,
          limitless: _agentConfig.limitlessLinkEnabled,
        ),
      );
    }
    if (_agentConfig.icloudSyncEnabled &&
        (!_lastICloudEnabled ||
            _agentConfig.icloudSyncScope != _lastICloudScope)) {
      unawaited(
        _mediaBackup.syncAllNow(
          recordings: widget.store.recordingFiles,
          hardwarePhotos: [
            for (final list in widget.store.eventPhotos.values) ...list,
          ],
        ),
      );
    }
    _lastICloudEnabled = _agentConfig.icloudSyncEnabled;
    _lastICloudScope = _agentConfig.icloudSyncScope;
  }

  /// 设备录音态 / 本机录音态 → 实时音频流切片 + Timeline 顶部状态块。
  ///
  /// 录音开启期间按固定窗口（默认 1 分钟）边录边存并本地转写落 Timeline；
  /// 停止录音只冲刷并转写本地尾片，**不再自动从录音卡拉取 `.APM` 文件**
  /// （蓝牙文件拉取仅作为离线录音或流断档时的手动补传通道）。
  void _syncRecordingStatus() {
    final hwRecording = _device.isRecording;
    final watchFailover = _device.isWatchFallbackRecording;
    final phoneRecording = _device.isPhoneRecording;
    final recording = hwRecording || watchFailover || phoneRecording;
    if (recording) {
      if (hwRecording && _device.activeCapabilities.realtimeAudio) {
        _liveAudio.updateDeviceSessionId(_device.recordSession);
        _liveAudio.updateSourceDeviceLabel(_device.activeRecordingDeviceLabel);
        if (!_liveAudio.isRunning) {
          unawaited(_liveAudio.start());
        }
      } else if (_liveAudio.isRunning) {
        // 硬件切换至本机录音或 Apple Watch 离线切片模式：停掉蓝牙实时流，保持状态块不中断
        unawaited(_liveAudio.stop());
      }
      if (!_wasRecording) {
        if (widget.store.pauseOfflineSyncForLiveRecording()) {
          _device.markPendingPostReconnectSync();
        }
        widget.store.onLiveRecordingStarted();
        _recording.startRecording();
        unawaited(_ensurePhotoPermissionOnRecordStart());
      } else {
        _recording.ensureRecording();
      }
      _recording.updateElapsed(
        hwRecording
            ? _device.recSeconds
            : (watchFailover
                  ? _device.watchFailoverRecSeconds
                  : _device.phoneRecSeconds),
      );
    } else if (_wasRecording) {
      _wasRecording = false;
      unawaited(_onRecordingStopped());
      return;
    } else if (_device.isPendingForegroundPhoneFailover &&
        _recording.phase != RecordingPhase.idle) {
      _recording.stopRecording();
    }
    _wasRecording = recording;
  }

  /// 停止录音后：关闭实时流并把最后一段未满 1 分钟的尾部切片封口、完成本地转写落库。
  /// 不再触发蓝牙文件拉取（`_autoSyncAfterRecording`）。
  Future<void> _onRecordingStopped() async {
    final hadLiveSamples =
        _liveAudio.isRunning && _liveAudio.recordedSeconds > 0;
    if (hadLiveSamples) {
      _recording.startSync(detail: '正在转写最后一段实时录音…');
    } else {
      _recording.stopRecording();
    }
    await _liveAudio.stop();
    final savedCount = await widget.store.finishLiveRecording();
    if (!mounted) return;
    if (!_device.isRecording &&
        !_device.isPhoneRecording &&
        !_device.isWatchFallbackRecording) {
      _recording.stopRecording();
      if (savedCount > 0 || hadLiveSamples) {
        _device.noteSyncFinished(manual: false);
      }
    }
    if (_device.consumePendingPostReconnectSync() && _device.isConnected) {
      unawaited(
        widget.store.syncAfterBleReconnect(
          flushWatch: _device.flushWatchRecordingSlice,
          flushPhone: _device.flushPhoneRecordingSlice,
          pullBleFiles: _device.activeCapabilities.hasFileSync,
        ),
      );
    }
  }

  Future<void> _onDesktopCommand(MethodCall call) async {
    if (call.method == 'openSettings') {
      widget.store.go(RootTab.setting);
    }
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.clock != widget.clock) {
      _lastCalendarDay = DateUtils.dateOnly(_now());
    }
  }

  Future<String> _transcribeKeyboardSamples(
    Float32List samples, {
    int sampleRate = 16000,
  }) async {
    if (samples.isEmpty) return '';
    final sys = widget.systemSpeech ?? SystemSpeechClient();
    final preferSv = _agentConfig.preferredAsrEngine == 'sensevoice';

    // 后台禁止挂起等待语音识别授权弹窗；未授权则先试 SenseVoice，不行再明确报错
    if (!preferSv) {
      try {
        final caps = await sys.capabilities();
        var authGranted = caps.authStatus == 'granted';
        if (!authGranted && _isAppInForeground && caps.authStatus == 'notDetermined') {
          authGranted = (await sys.requestAuthorization()) == 'granted';
        }
        if (authGranted) {
          final res = await sys
              .transcribeSamples(samples, sampleRate: sampleRate, language: 'auto')
              .timeout(const Duration(seconds: 9));
          if (res.text.trim().isNotEmpty) return res.text.trim();
        }
      } on Object catch (e) {
        debugPrint('[voice-kbd] 系统识别回退本地模型：$e');
      }
    }

    return _defaultTranscribeSamples(samples, sampleRate: sampleRate);
  }

  void _onDeviceChangedForKeyboard() {
    _device.releaseKeyboardStandbyMicIfHardwareReady();
    unawaited(_voiceKeyboard?.publishHostState());
  }

  KeyboardSourceCapability _resolveKeyboardCapability() {
    final name = _device.connectedDisplayName.trim().isNotEmpty
        ? _device.connectedDisplayName.trim()
        : _device.activeModelLabel;
    if (_device.isConnected &&
        _device.activeCapabilities.realtimeAudio &&
        _device.isRecording &&
        _liveAudio.isRunning) {
      return KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.bleLive,
        sourceLabel: '$name 实时麦',
        deviceName: name,
        supportsBleRealtime: true,
        canStartDirectly: true,
      );
    }
    if (_device.isConnected &&
        _device.activeCapabilities.hasStandaloneRealtimeStream) {
      return KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.bleOnDemand,
        sourceLabel: '$name 实时麦',
        deviceName: name,
        supportsBleRealtime: true,
        canStartDirectly: true,
      );
    }
    if (_device.isWatchDictationReady) {
      return KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.watchOnDemand,
        sourceLabel: '$name 实时麦',
        deviceName: name,
        supportsBleRealtime: true,
        canStartDirectly: true,
      );
    }
    if (_device.isPhoneRecording || _device.isKeyboardStandbyMicActive) {
      return const KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.phoneMicLive,
        sourceLabel: '手机实时麦',
        supportsBleRealtime: false,
        canStartDirectly: true,
      );
    }
    if (_device.isConnected && _device.activeKind == DeviceKind.appleWatch) {
      return KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.sliceOnlyFallback,
        sourceLabel: '抬腕唤醒手表或用手机麦',
        deviceName: name,
        supportsBleRealtime: false,
        canStartDirectly: false,
      );
    }
    if (_device.isConnected &&
        _device.activeKind == DeviceKind.cardV2 &&
        !_device.isRecording) {
      return KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.sliceOnlyFallback,
        sourceLabel: '开启录音卡或用手机麦',
        deviceName: name,
        supportsBleRealtime: false,
        canStartDirectly: false,
      );
    }
    if (_device.isConnected && !_device.activeCapabilities.realtimeAudio) {
      return KeyboardSourceCapability(
        kind: KeyboardAudioSourceKind.sliceOnlyFallback,
        sourceLabel: '点击开启手机麦',
        deviceName: name,
        supportsBleRealtime: false,
        canStartDirectly: false,
      );
    }
    return KeyboardSourceCapability(
      kind: KeyboardAudioSourceKind.phoneMicOnDemand,
      sourceLabel: _isAppInForeground ? '手机实时麦' : '点击开启手机麦',
      supportsBleRealtime: false,
      canStartDirectly: _isAppInForeground,
    );
  }

  PcmRingBuffer? _resolveKeyboardRingBuffer() {
    if (_device.isConnected &&
        _device.activeCapabilities.realtimeAudio &&
        _device.isRecording &&
        _liveAudio.isRunning) {
      return _liveAudio.ringBuffer;
    }
    if (_device.isPhoneRecording || _device.isKeyboardStandbyMicActive) {
      return _device.keyboardStandbyRingBuffer;
    }
    return null;
  }

  Future<Stream<Uint8List>?> _startKeyboardTempBleStream() async {
    await _stopKeyboardTempBleStream();
    final ctrl = StreamController<Uint8List>();
    _kbdBleCtrl = ctrl;
    var receivedAudio = false;
    try {
      _kbdBleSub = _device.gateway.realtimeAudio().listen(
        (ev) {
          if (ctrl.isClosed) return;
          if (ev.kind == RealtimeAudioKind.audio &&
              ev.pcm != null &&
              ev.pcm!.isNotEmpty) {
            receivedAudio = true;
            ctrl.add(ev.pcm!);
          } else if (ev.kind == RealtimeAudioKind.closed && !receivedAudio) {
            ctrl.addError(StateError('蓝牙实时推流未输出音频即关闭'));
          }
        },
        onError: (Object err) {
          if (!ctrl.isClosed) ctrl.addError(err);
        },
      );
      await Future<void>.delayed(Duration.zero);
      return ctrl.stream;
    } on Object {
      await _stopKeyboardTempBleStream();
      return null;
    }
  }

  Future<void> _stopKeyboardTempBleStream() async {
    final sub = _kbdBleSub;
    _kbdBleSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } on Object catch (_) {}
    }
    final ctrl = _kbdBleCtrl;
    _kbdBleCtrl = null;
    if (ctrl != null && !ctrl.isClosed) {
      try {
        await ctrl.close();
      } on Object catch (_) {}
    }
  }

  Future<bool> _armKeyboardFromDeepLink() async {
    // 顺带在前台预先申请系统语音识别权限，避免退回后台听写时卡在权限弹窗
    unawaited(
      (widget.systemSpeech ?? SystemSpeechClient())
          .requestAuthorization()
          .timeout(const Duration(seconds: 4), onTimeout: () => 'timeout'),
    );
    if ((_device.isConnected &&
            (_device.activeCapabilities.hasStandaloneRealtimeStream ||
                (_device.activeCapabilities.realtimeAudio &&
                    _device.isRecording))) ||
        _device.isWatchDictationReady) {
      unawaited(_device.stopKeyboardStandbyMic());
      _showKeyboardArmNotice(
        '${_device.connectedDisplayName} 实时语音输入已就绪，请点左上角返回原应用继续说话',
      );
      return true;
    }
    try {
      final ok = await _device.startKeyboardStandbyMic();
      if (!ok) {
        _showKeyboardArmNotice(
          _device.phoneRecordingError ?? '请允许麦克风权限后返回输入框',
        );
        return false;
      }
    } on Object catch (e) {
      _showKeyboardArmNotice('$e');
      return false;
    }
    _showKeyboardArmNotice('手机临时麦已开启（说完立即自动关闭），请点左上角返回输入框');
    return true;
  }

  void _showKeyboardArmNotice(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: Text(message),
        duration: const Duration(seconds: 4),
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isAppInForeground = state == AppLifecycleState.resumed;
    unawaited(_voiceKeyboard?.publishHostState());
    if (state == AppLifecycleState.resumed) {
      widget.store.setAppBackgrounded(false);
      _device.handleAppResumed();
      final today = DateUtils.dateOnly(_now());
      final diffDays = today.difference(_lastCalendarDay).inDays;
      if (diffDays != 0) {
        _lastCalendarDay = today;
        final elapsed = diffDays > 0 ? diffDays : 1;
        unawaited(widget.store.onCalendarDayRollover(daysElapsed: elapsed));
      }
      final cycleReached =
          widget.store.pendingLocalAudioDurationMs >=
          widget.store.transcribeCycleMinutes * 60 * 1000;
      if (widget.store.pendingLocalAudioCount > 0 &&
          (widget.store.rootTab == RootTab.timeline || cycleReached)) {
        unawaited(
          widget.store.transcribeAndOrganizePending(reason: 'view-resume'),
        );
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      widget.store.setAppBackgrounded(true);
      widget.store.trimMemoryCache();
      _device.handleAppBackgrounded();
      if (!_liveAudio.isRunning) {
        _liveAudio.ringBuffer.clear();
      }
      if (!_device.isPhoneRecording && !_device.isKeyboardStandbyMicActive) {
        _device.phoneRingBuffer.clear();
        _device.keyboardStandbyRingBuffer.clear();
      }
      final fallbackAsr = _ownedFallbackAsr;
      if (fallbackAsr != null) {
        unawaited(fallbackAsr.releaseMemory());
      }
      unawaited(_agentChat.releaseBackgroundMemory());
    }
  }

  void _onStoreTabChanged() {
    final cur = widget.store.rootTab;
    if (_lastRootTab != RootTab.timeline &&
        cur == RootTab.timeline &&
        widget.store.pendingLocalAudioCount > 0) {
      unawaited(widget.store.transcribeAndOrganizePending(reason: 'tab-view'));
    }
    _lastRootTab = cur;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.store.removeListener(_onStoreTabChanged);
    if (!Platform.environment.containsKey('FLUTTER_TEST')) {
      _desktopCommands.setMethodCallHandler(null);
    }
    final fallbackAsr = _ownedFallbackAsr;
    if (fallbackAsr != null) {
      unawaited(fallbackAsr.dispose());
    }
    _agentConfig.removeListener(_syncAgentIslandConfig);
    _device.liveActivityService.onActionButtonAgent = null;
    _device.liveActivityService.onActionButtonToggle = null;
    if (_ownsBleReconnectSyncCb) {
      _device.onBleReconnectedNeedSync = null;
    }
    _device.removeListener(_onDeviceChangedForKeyboard);
    _device.onPhonePcmSamples = null;
    unawaited(_stopKeyboardTempBleStream());
    if (_ownsHwAgent) _hwAgent.dispose();
    if (widget.voiceKeyboardPipeline == null) {
      _voiceKeyboard?.dispose();
    }
    final kbdIpc = _ownedVoiceKeyboardIpc;
    if (kbdIpc != null) {
      unawaited(kbdIpc.dispose());
    }
    _ownedLocalLlm?.dispose();
    _liveSliceSub?.cancel();
    _phoneSliceSub?.cancel();
    _watchSliceSub?.cancel();
    _device.removeListener(_syncRecordingStatus);
    if (widget.liveAudio == null) _liveAudio.dispose();
    _device.releaseClock();
    if (widget.device == null) _device.dispose();
    if (widget.recordingStatus == null) _recording.dispose();
    if (widget.agentChat == null) _agentChat.dispose();
    if (_ownsMediaBackup) _mediaBackup.dispose();
    if (widget.agentConfig == null) _agentConfig.dispose();
    if (widget.settings == null) _fallbackSettings.dispose();
    _primaryScrollProxy.dispose();
    _shakeDetector.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MemorySearchScope(
      service: widget.memorySearch,
      child: StoreScope(
        store: widget.store,
        child: ListenableBuilder(
          listenable: Listenable.merge([widget.store, _settings]),
          builder: (context, _) => LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= RCDims.wideBreakpoint;
              return PopScope(
                // Android 物理返回键 / 手势：先退自管路由栈，栈空才交给系统退出
                canPop: false,
                onPopInvokedWithResult: (didPop, _) {
                  if (didPop) return;
                  final handled = widget.store.handleSystemBack();
                  if (!handled && mounted) {
                    // 栈已空：让系统退出 App（Android 期望行为）
                    SystemNavigator.pop();
                  }
                },
                child: PrimaryScrollController(
                  controller: _primaryScrollProxy,
                  scrollDirection: Axis.vertical,
                  automaticallyInheritForPlatforms: const <TargetPlatform>{},
                  child: Scaffold(
                    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                    body: Stack(
                      children: [
                        if (wide)
                          _WideLayout(
                            device: _device,
                            recordingStatus: _recording,
                            modelManager: widget.modelManager,
                            modelGateway: widget.modelGateway,
                            settings: _settings,
                            agentConfig: _agentConfig,
                            authService: widget.authService,
                            photoLibrary: _photoLib,
                            mediaBackup: _mediaBackup,
                            healthSignals: widget.healthSignals,
                            getNoteStore: widget.getNoteStore,
                            externalDataHub: widget.externalDataHub,
                            uiStyle: widget.uiStyle,
                            membership: widget.membership,
                            primaryScrollProxy: _primaryScrollProxy,
                            onOpenOs1: () => _agentChat.open(),
                            supportsDynamicIsland:
                                _resolvedSupportsDynamicIsland,
                            crashStore: widget.crashStore,
                            onClearAllLocalData: _clearAllLocalData,
                            onOpenFeedback: () => unawaited(
                              _openFeedbackSheet(
                                triggerSource: FeedbackTriggerSource.settings,
                              ),
                            ),
                          )
                        else
                          _NarrowLayout(
                            device: _device,
                            recordingStatus: _recording,
                            modelManager: widget.modelManager,
                            modelGateway: widget.modelGateway,
                            settings: _settings,
                            agentConfig: _agentConfig,
                            authService: widget.authService,
                            photoLibrary: _photoLib,
                            mediaBackup: _mediaBackup,
                            healthSignals: widget.healthSignals,
                            getNoteStore: widget.getNoteStore,
                            externalDataHub: widget.externalDataHub,
                            uiStyle: widget.uiStyle,
                            membership: widget.membership,
                            primaryScrollProxy: _primaryScrollProxy,
                            onOpenOs1: () => _agentChat.open(),
                            supportsDynamicIsland:
                                _resolvedSupportsDynamicIsland,
                            crashStore: widget.crashStore,
                            onClearAllLocalData: _clearAllLocalData,
                            onOpenFeedback: () => unawaited(
                              _openFeedbackSheet(
                                triggerSource: FeedbackTriggerSource.settings,
                              ),
                            ),
                          ),
                      ListenableBuilder(
                        listenable: _hwAgent,
                        builder: (context, _) {
                          final toastText = _hwAgent.lastButtonToast;
                          final text = _hwAgent.statusText;
                          if ((toastText == null || toastText.isEmpty) &&
                              (text == null || text.isEmpty)) {
                            return const SizedBox.shrink();
                          }
                          final topPad = MediaQuery.paddingOf(context).top + 10;
                          return Positioned(
                            top: topPad,
                            left: 16,
                            right: 16,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (toastText != null && toastText.isNotEmpty)
                                  Padding(
                                    padding: EdgeInsets.only(
                                      bottom: (text != null && text.isNotEmpty)
                                          ? 8
                                          : 0,
                                    ),
                                    child: IgnorePointer(
                                      child: Container(
                                        key: const Key('hw-button-toast'),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 14,
                                          vertical: 8,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0xEB111827),
                                          borderRadius: BorderRadius.circular(12),
                                          border: Border.all(
                                            color: const Color(0x4034D399),
                                          ),
                                          boxShadow: const [
                                            BoxShadow(
                                              color: Color(0x30000000),
                                              blurRadius: 12,
                                              offset: Offset(0, 4),
                                            ),
                                          ],
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            const Icon(
                                              Icons.radio_button_checked_rounded,
                                              size: 14,
                                              color: Color(0xFF34D399),
                                            ),
                                            const SizedBox(width: 7),
                                            Flexible(
                                              child: Text(
                                                toastText,
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w600,
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                if (text != null && text.isNotEmpty)
                                  Center(
                                    child: Material(
                                      color: Colors.transparent,
                                      child: InkWell(
                                        key: const Key('hw-agent-task-pill'),
                                        borderRadius: BorderRadius.circular(999),
                                        onTap: () {
                                          if (_hwAgent.phase ==
                                              HardwareAgentPhase.listening) {
                                            unawaited(
                                              _hwAgent.handleIphoneAgentTrigger(),
                                            );
                                          } else {
                                            _agentChat.open();
                                          }
                                        },
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 14,
                                            vertical: 8,
                                          ),
                                          decoration: BoxDecoration(
                                            color: context.rc.isDark
                                                ? const Color(0xEB222228)
                                                : context.rc.label.withValues(
                                                    alpha: 0.92,
                                                  ),
                                            borderRadius: BorderRadius.circular(
                                              _hwAgent.statusIsError ? 14 : 999,
                                            ),
                                            boxShadow: const [
                                              BoxShadow(
                                                color: Color(0x28000000),
                                                blurRadius: 12,
                                                offset: Offset(0, 4),
                                              ),
                                            ],
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              SizedBox(
                                                width: 8,
                                                height: 8,
                                                child: DecoratedBox(
                                                  decoration: BoxDecoration(
                                                    shape: BoxShape.circle,
                                                    color: _hwAgent.statusIsError
                                                        ? context.rc.danger
                                                        : (_hwAgent.phase ==
                                                                  HardwareAgentPhase
                                                                      .listening
                                                              ? context.rc.ok
                                                              : const Color(
                                                                  0xFF60A5FA,
                                                                )),
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              Flexible(
                                                child: Text(
                                                  text,
                                                  maxLines:
                                                      _hwAgent.statusIsError
                                                      ? 3
                                                      : 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          );
                        },
                      ),
                      ListenableBuilder(
                        listenable: _device,
                        builder: (context, _) {
                          final notice = _device.disconnectNotice;
                          if (notice == null ||
                              notice.isEmpty ||
                              _device.sheetOpen ||
                              _device.isConnected) {
                            return const SizedBox.shrink();
                          }
                          final c = context.rc;
                          final bottomInset =
                              MediaQuery.paddingOf(context).bottom;
                          final toastCard = Material(
                            color: Colors.transparent,
                            child: InkWell(
                              key: const Key('ble-disconnect-toast'),
                              borderRadius: BorderRadius.circular(12),
                              onTap: _device.openSheet,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 10,
                                ),
                                decoration: BoxDecoration(
                                  color: c.isDark
                                      ? const Color(0xF025211A)
                                      : const Color(0xF5FFF8EB),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: c.warn.withValues(alpha: 0.45),
                                  ),
                                  boxShadow: const [
                                    BoxShadow(
                                      color: Color(0x22000000),
                                      blurRadius: 10,
                                      offset: Offset(0, 3),
                                    ),
                                  ],
                                ),
                                child: Row(
                                  children: [
                                    Icon(
                                      _device.isPendingForegroundPhoneFailover
                                          ? Icons.mic_off_rounded
                                          : Icons.bluetooth_disabled_rounded,
                                      size: 16,
                                      color: c.warn,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        notice,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          height: 1.35,
                                          fontWeight: FontWeight.w500,
                                          color: c.label,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    GestureDetector(
                                      key: const Key(
                                        'ble-disconnect-toast-close',
                                      ),
                                      behavior: HitTestBehavior.opaque,
                                      onTap: _device.dismissDisconnectNotice,
                                      child: Padding(
                                        padding: const EdgeInsets.all(4),
                                        child: Icon(
                                          Icons.close,
                                          size: 16,
                                          color: c.sec,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                          return Positioned(
                            bottom: wide
                                ? bottomInset + 20
                                : bottomInset + RCDims.wideChrome + 28,
                            left: wide ? null : 14,
                            right: wide ? 20 : 14,
                            child: wide
                                ? ConstrainedBox(
                                    constraints: const BoxConstraints(
                                      maxWidth: 420,
                                    ),
                                    child: toastCard,
                                  )
                                : toastCard,
                          );
                        },
                      ),
                      ListenableBuilder(
                        listenable: _agentConfig,
                        builder: (context, _) => StatusSheetOverlay(
                          store: _device,
                          agentConfig: _agentConfig,
                          islandEnabled: _agentConfig.islandEnabled,
                        ),
                      ),
                      LegacyUpgradeSheetOverlay(
                        controller: _device.legacyUpgrade,
                      ),
                      Os1AiSpaceOverlay(controller: _agentChat),
                    ],
                  ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

/// 代理主滚动控制器：外层 Scaffold（状态栏点按与顶栏回顶）读取该代理，
/// 每个可见主页面 / 子页面各自持有独立的真实 ScrollController 并在激活时绑定。
/// 这样压入/弹出子页面时各页面 Scrollable 不会切换 controller，也不会销毁 ScrollPosition，
/// 返回上一页时即可完整保留原来的滚动位置。
class _DelegatingPrimaryScrollController extends ScrollController {
  ScrollController? _delegate;

  void bind(ScrollController controller) {
    _delegate = controller;
  }

  void unbind(ScrollController controller) {
    if (identical(_delegate, controller)) {
      _delegate = null;
    }
  }

  @override
  bool get hasClients => _delegate?.hasClients ?? false;

  @override
  Iterable<ScrollPosition> get positions =>
      _delegate?.positions ?? const <ScrollPosition>[];

  @override
  ScrollPosition get position => _delegate!.position;

  @override
  Future<void> animateTo(
    double offset, {
    required Duration duration,
    required Curve curve,
  }) {
    final target = _delegate;
    if (target == null || target.positions.length != 1) {
      return Future<void>.value();
    }
    return target.animateTo(offset, duration: duration, curve: curve);
  }

  @override
  void jumpTo(double value) {
    final target = _delegate;
    if (target == null || target.positions.length != 1) return;
    target.jumpTo(value);
  }

  @override
  void dispose() {
    _delegate = null;
    super.dispose();
  }
}

/// 为每个页面提供生命周期稳定的独立 PrimaryScrollController，
/// 并仅在 [active] 为 true 时将该控制器绑定到外层 [_DelegatingPrimaryScrollController]。
class _PagePrimaryScrollScope extends StatefulWidget {
  const _PagePrimaryScrollScope({
    super.key,
    required this.proxy,
    required this.active,
    required this.child,
  });

  final _DelegatingPrimaryScrollController? proxy;
  final bool active;
  final Widget child;

  @override
  State<_PagePrimaryScrollScope> createState() =>
      _PagePrimaryScrollScopeState();
}

class _PagePrimaryScrollScopeState extends State<_PagePrimaryScrollScope> {
  final ScrollController _controller = ScrollController();

  @override
  void initState() {
    super.initState();
    if (widget.active) {
      widget.proxy?.bind(_controller);
    }
  }

  @override
  void didUpdateWidget(covariant _PagePrimaryScrollScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.proxy, widget.proxy)) {
      oldWidget.proxy?.unbind(_controller);
    }
    if (widget.active) {
      widget.proxy?.bind(_controller);
    } else if (oldWidget.active) {
      widget.proxy?.unbind(_controller);
    }
  }

  @override
  void dispose() {
    widget.proxy?.unbind(_controller);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PrimaryScrollController(
      controller: _controller,
      scrollDirection: Axis.vertical,
      automaticallyInheritForPlatforms: TargetPlatform.values.toSet(),
      child: widget.child,
    );
  }
}

void _scrollActiveToTop(BuildContext context) {
  final ctrl = PrimaryScrollController.maybeOf(context);
  if (ctrl == null || ctrl.positions.length != 1) return;
  if (ctrl.position.pixels <= 0) return;
  ctrl.animateTo(
    0.0,
    duration: const Duration(milliseconds: 320),
    curve: Curves.easeOutCubic,
  );
}

/// 顶栏标题区：根页「录音卡」+ 胶囊；子页「‹ {返回目标}」（窄屏）
class _Header extends StatelessWidget {
  const _Header({
    required this.height,
    required this.wide,
    required this.device,
    this.topInset = 0,
  });
  final double height;

  /// 窄屏真机安全区：刘海高度并入顶栏背景，内容仍占下方 [height] 区域
  final double topInset;
  final bool wide;
  final DeviceStore device;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final s = context.rcStyle;
    if (s.styleId != RCUIStyleId.warmPaper) {
      return StyledAppHeader(
        height: height,
        topInset: topInset,
        wide: wide,
        device: device,
        onTapTop: () => _scrollActiveToTop(context),
      );
    }
    final store = StoreScope.of(context);
    final sub = store.subStack.isNotEmpty;
    return Container(
      key: const Key('app-header'),
      height: height,
      padding: EdgeInsets.fromLTRB(20, topInset, 20, 0),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(bottom: BorderSide(color: c.sep)),
      ),
      child: Row(
        children: [
          if (!wide && sub) ...[
            TextButton(
              key: const Key('crumb-back'),
              onPressed: () {
                RCHaptics.light();
                store.goBack();
              },
              style: TextButton.styleFrom(
                foregroundColor: c.label,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Row(
                children: [
                  const Icon(Icons.chevron_left, size: 18),
                  Text(
                    store.crumbDest,
                    key: const Key('crumb-dest'),
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: GestureDetector(
                key: const Key('header-tap-top'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _scrollActiveToTop(context),
                child: const SizedBox.expand(),
              ),
            ),
          ] else
            Expanded(
              child: GestureDetector(
                key: const Key('header-tap-top'),
                behavior: HitTestBehavior.opaque,
                onTap: () => _scrollActiveToTop(context),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '录音卡',
                    key: const Key('app-title'),
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: c.label,
                      fontFamilyFallback: s.serifTitles
                          ? rcSerifFontFallback
                          : rcFontFallback,
                    ),
                  ),
                ),
              ),
            ),
          // 真实电量经 DeviceStore 刷新（refreshFromDevice），需监听设备状态重建胶囊
          ListenableBuilder(
            listenable: device,
            builder: (context, _) => HwCapsule(
              onTap: device.openSheet,
              level: device.battery,
              connected: device.isConnected,
              recording: device.isRecording,
              phoneRecording: device.isPhoneRecording,
              watchRecording: device.isWatchFallbackRecording,
              pendingFailover: device.isPendingForegroundPhoneFailover,
              charging: device.isCharging,
              reconnecting: device.isReconnecting,
            ),
          ),
        ],
      ),
    );
  }
}

class _BottomNav extends StatelessWidget {
  final bool demand;
  const _BottomNav({
    required this.demand,
    required this.height,
    this.bottomInset = 0,
    required this.onOpenOs1,
  });
  final double height;

  /// 窄屏/宽屏真机安全区：home indicator 高度并入底栏背景，图标区仍占上方 [height]
  final double bottomInset;
  final VoidCallback onOpenOs1;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final s = context.rcStyle;
    if (s.styleId != RCUIStyleId.warmPaper) {
      return StyledBottomNav(
        height: height,
        bottomInset: bottomInset,
        onOpenOs1: onOpenOs1,
      );
    }
    final store = StoreScope.of(context);
    Widget item(String label, RootTab tab, String keyName, IconData icon) {
      final on = store.rootTab == tab;
      final itemColor = on ? c.label : c.sec;
      return Expanded(
        child: InkWell(
          key: Key(keyName),
          onTap: () {
            RCHaptics.selection();
            store.go(tab);
          },
          child: SizedBox(
            height: double.infinity,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, size: 20, color: itemColor),
                    const SizedBox(height: 3),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.15,
                        color: itemColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget sunriseItem() {
      return Expanded(
        child: GestureDetector(
          key: const Key('nav-ai-sunrise'),
          behavior: HitTestBehavior.opaque,
          onTap: () {
            RCHaptics.medium();
            onOpenOs1();
          },
          child: SizedBox(
            height: double.infinity,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.topCenter,
              children: [
                Positioned(
                  top: -18,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        key: const Key('nav-ai-sunrise-orb'),
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          gradient: RadialGradient(
                            center: const Alignment(-0.28, -0.44),
                            radius: 0.9,
                            colors: s.os1OrbColors,
                          ),
                          border: Border.all(color: c.bg, width: 3),
                          boxShadow: [
                            BoxShadow(
                              color: s.accent.withValues(alpha: 0.36),
                              blurRadius: 14,
                              offset: const Offset(0, 5),
                            ),
                          ],
                        ),
                        child: const Icon(
                          Icons.all_inclusive_rounded,
                          size: 22,
                          color: Color(0xFFFFF6EE),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        'OS1',
                        style: TextStyle(
                          fontSize: 10.5,
                          height: 1.1,
                          fontWeight: FontWeight.w700,
                          color: s.os1OrbLabelColor,
                          letterSpacing: 0.3,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      key: const Key('bottom-nav'),
      height: height,
      padding: EdgeInsets.only(bottom: bottomInset),
      decoration: BoxDecoration(
        color: c.bg,
        border: Border(top: BorderSide(color: c.sep)),
      ),
      alignment: Alignment.topCenter,
      child: Row(
        children: [
          item(
            demand ? '录音' : 'Timeline',
            RootTab.timeline,
            'nav-timeline',
            demand ? Icons.mic_none : Icons.schedule,
          ),
          sunriseItem(),
          item(
            'Setting',
            RootTab.setting,
            'nav-setting',
            Icons.settings_outlined,
          ),
        ],
      ),
    );
  }
}

/// 宽屏右栏栈内条目对应的页面部件；支持显式传入上一层 [prev] 以决定面板内返回按钮。
Widget _wideSubPage(
  AppStore store,
  RouteEntry top, {
  SettingsStore? settings,
  RouteEntry? prev,
  required bool showPaneBack,
  required AgentConfigStore agentConfig,
  DeviceStore? device,
  ModelManagerController? modelManager,
  ModelGateway? modelGateway,
  AuthService? authService,
  HealthSignalController? healthSignals,
  MediaBackupService? mediaBackup,
  GetNoteSyncStore? getNoteStore,
  ExternalDataHubStore? externalDataHub,
  UIStyleStore? uiStyle,
  MembershipStore? membership,
  Future<void> Function()? onClearAllLocalData,
}) {
  if (top.type == 'sum') {
    return SummaryResultPage(
      summaryId: top.id,
      showPaneBack: showPaneBack && top.type == 'sum',
      onCancelGeneration: () => store.cancelGeneratingSummary(top.id),
    );
  }
  if (top.type == 'unc') {
    return UnclassifiedPhotosPage(
      dayOffset: int.tryParse(top.id) ?? 0,
      showPaneBack: showPaneBack && top.type == 'unc',
    );
  }
  if (top.type == 'setsub') {
    final backLabel = prev?.type == 'setsub'
        ? '返回${AppStore.settingSubBackLabel(prev!.id)}'
        : '返回 Setting';
    return SettingSubPage(
      subId: top.id,
      agentConfig: agentConfig,
      device: device,
      modelManager: modelManager,
      modelGateway: modelGateway,
      authService: authService,
      healthSignals: healthSignals,
      mediaBackup: mediaBackup,
      getNoteStore: getNoteStore,
      externalDataHub: externalDataHub,
      uiStyle: uiStyle,
      membership: membership,
      onClearAllLocalData: onClearAllLocalData,
      showPaneBack: showPaneBack && top.type == 'setsub',
      backLabel: backLabel,
    );
  }
  return DetailPage(
    eventId: top.id,
    initialRaw: settings?.originalOnly ?? false,
    showPaneBack: showPaneBack && top.type == 'detail',
    backLabel: '返回${AppStore.pageLabels[prev?.type] ?? ''}',
  );
}

/// 窄屏首页和宽屏左栏共用相同的录音方式与切换规则。
Widget _recordingHome({
  required AppStore store,
  required SettingsStore settings,
  required DeviceStore device,
  required AgentConfigStore agentConfig,
  required RecordingStatusController recordingStatus,
  required ModelGateway? modelGateway,
  required bool wide,
}) {
  if (settings.onDemand) {
    return DemandPage(
      device: device,
      settings: settings,
      agentConfig: agentConfig,
      levels: recordingStatus.levels,
    );
  }
  final focus = settings.focusedTimeline && !store.selMode;
  // 部分界面风格的底栏有独立「总结」入口，继续使用原来的归档和筛选页。
  if (focus &&
      !settings.timelineExpanded &&
      store.filter != FeedFilter.summary) {
    return FocusedTimelinePage(
      recordingStatus: recordingStatus,
      onExpand: () => settings.expandTimeline(true),
    );
  }
  final timeline = TimelinePage(
    asLeftPane: wide,
    recordingStatus: recordingStatus,
    device: device,
    modelGateway: modelGateway,
  );
  if (!focus || !settings.timelineExpanded) return timeline;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(left: 12),
        child: TextButton.icon(
          key: const Key('focus-return'),
          onPressed: () {
            store.setFilter(FeedFilter.all);
            settings.expandTimeline(false);
          },
          icon: const Icon(Icons.chevron_left_rounded, size: 18),
          label: const Text('回到今天'),
        ),
      ),
      Expanded(child: timeline),
    ],
  );
}

class _NarrowLayout extends StatelessWidget {
  const _NarrowLayout({
    required this.device,
    required this.recordingStatus,
    required this.agentConfig,
    this.modelManager,
    this.modelGateway,
    required this.settings,
    this.authService,
    this.photoLibrary,
    this.mediaBackup,
    this.healthSignals,
    this.getNoteStore,
    this.externalDataHub,
    this.uiStyle,
    this.membership,
    this.primaryScrollProxy,
    required this.onOpenOs1,
    this.supportsDynamicIsland = false,
    this.crashStore,
    this.onClearAllLocalData,
    this.onOpenFeedback,
  });
  final DeviceStore device;
  final RecordingStatusController recordingStatus;
  final ModelManagerController? modelManager;
  final ModelGateway? modelGateway;
  final SettingsStore settings;
  final AgentConfigStore agentConfig;
  final AuthService? authService;
  final PhotoLibraryService? photoLibrary;
  final MediaBackupService? mediaBackup;
  final HealthSignalController? healthSignals;
  final GetNoteSyncStore? getNoteStore;
  final ExternalDataHubStore? externalDataHub;
  final UIStyleStore? uiStyle;
  final MembershipStore? membership;
  final _DelegatingPrimaryScrollController? primaryScrollProxy;
  final VoidCallback onOpenOs1;
  final bool supportsDynamicIsland;
  final KeyValueStore? crashStore;
  final Future<void> Function()? onClearAllLocalData;
  final VoidCallback? onOpenFeedback;

  @override
  Widget build(BuildContext context) {
    SettingPage settingsPage(bool advanced) => SettingPage(
      advanced: advanced,
      device: device,
      modelManager: modelManager,
      modelGateway: modelGateway,
      settings: settings,
      agentConfig: agentConfig,
      authService: authService,
      photoLibrary: photoLibrary,
      mediaBackup: mediaBackup,
      healthSignals: healthSignals,
      getNoteStore: getNoteStore,
      externalDataHub: externalDataHub,
      uiStyle: uiStyle,
      membership: membership,
      supportsDynamicIsland: supportsDynamicIsland,
      crashStore: crashStore,
      onClearAllLocalData: onClearAllLocalData,
      onOpenFeedback: onOpenFeedback,
    );
    final store = StoreScope.of(context);
    final s = context.rcStyle;
    final floatingDock = isFloatingDockStyle(s.styleId);
    final sub = store.subStack.isNotEmpty;
    // 真机安全区：刘海并入顶栏背景，home indicator 并入底栏背景
    // （widget 测试里 padding 为 0，高度与原型/断言一致）
    final insets = MediaQuery.paddingOf(context);
    final navigatorWidget = Navigator(
      pages: [
        MaterialPage(
          key: const ValueKey('root-page'),
          // 覆盖路由包 Offstage：与旧内联渲染语义一致（被盖页不进 hit test/find）
          child: _PagePrimaryScrollScope(
            proxy: primaryScrollProxy,
            active: store.subStack.isEmpty,
            child: Offstage(
              offstage: store.subStack.isNotEmpty,
              child: switch (store.rootTab) {
                RootTab.timeline => _recordingHome(
                  store: store,
                  settings: settings,
                  device: device,
                  agentConfig: agentConfig,
                  recordingStatus: recordingStatus,
                  modelGateway: modelGateway,
                  wide: false,
                ),
                RootTab.setting => settingsPage(false),
              },
            ),
          ),
        ),
        for (final e in store.subStack)
          MaterialPage(
            key: ValueKey('sub-${e.type}-${e.id}'),
            child: _PagePrimaryScrollScope(
              proxy: primaryScrollProxy,
              active: e == store.subStack.last,
              child: Offstage(
                offstage: e != store.subStack.last,
                child: e == const RouteEntry('setsub', 'advanced')
                    ? settingsPage(true)
                    : e.type == 'take'
                    ? TakeDetailPage(id: e.id)
                    : _subPage(
                        store,
                        settings,
                        e,
                        agentConfig,
                        device,
                        modelManager,
                        modelGateway,
                        authService,
                        healthSignals,
                        mediaBackup,
                        getNoteStore,
                        externalDataHub,
                        uiStyle,
                        membership,
                        onClearAllLocalData,
                      ),
              ),
            ),
          ),
      ],
      onDidRemovePage: (page) {
        // 手势/系统返回 → 页面被移除而 store 未收敛：同步栈状态。
        // store 主动驱动的移除（面包屑/扁平化）在页移除时栈已一致，此处守卫跳过
        final key = page.key;
        if (key is ValueKey<String>) {
          final last = store.subStack.lastOrNull;
          if (last != null && 'sub-${last.type}-${last.id}' == key.value) {
            store.onSubPopped();
          }
        }
      },
    );
    return Column(
      children: [
        _Header(
          height: RCDims.narrowHeader + insets.top,
          topInset: insets.top,
          wide: false,
          device: device,
        ),
        Expanded(
          // 栈页走 Navigator pages：系统级 iOS 边缘滑动返回
          //（MaterialPage 在 iOS 用 Cupertino 转场自带返回手势），栈仍由 store 单一事实源驱动
          child: floatingDock
              ? Stack(
                  children: [
                    Positioned.fill(child: navigatorWidget),
                    if (!sub)
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 0,
                        child: StyledBottomNav(
                          bottomInset: insets.bottom,
                          onOpenOs1: onOpenOs1,
                        ),
                      ),
                  ],
                )
              : navigatorWidget,
        ),
        // 子页隐藏底栏，经顶栏面包屑或边缘滑动返回；内容底部让出 home indicator
        if (!floatingDock && !sub)
          _BottomNav(
            demand: settings.onDemand,
            height: 56 + insets.bottom,
            bottomInset: insets.bottom,
            onOpenOs1: onOpenOs1,
          )
        else if (sub && insets.bottom > 0)
          SizedBox(height: insets.bottom),
      ],
    );
  }

  /// 栈内条目对应的页面（Navigator 页面渲染用；宽屏右栏走 _wideSubPage）
  static Widget _subPage(
    AppStore store,
    SettingsStore? settings,
    RouteEntry e,
    AgentConfigStore agentConfig,
    DeviceStore device,
    ModelManagerController? modelManager,
    ModelGateway? modelGateway,
    AuthService? authService,
    HealthSignalController? healthSignals,
    MediaBackupService? mediaBackup,
    GetNoteSyncStore? getNoteStore,
    ExternalDataHubStore? externalDataHub,
    UIStyleStore? uiStyle,
    MembershipStore? membership,
    Future<void> Function()? onClearAllLocalData,
  ) {
    if (e.type == 'sum') {
      return SummaryResultPage(
        summaryId: e.id,
        showPaneBack: false,
        onCancelGeneration: () => store.cancelGeneratingSummary(e.id),
      );
    }
    if (e.type == 'unc') {
      return UnclassifiedPhotosPage(
        dayOffset: int.tryParse(e.id) ?? 0,
        showPaneBack: false,
      );
    }
    if (e.type == 'setsub') {
      return SettingSubPage(
        subId: e.id,
        agentConfig: agentConfig,
        device: device,
        modelManager: modelManager,
        modelGateway: modelGateway,
        authService: authService,
        healthSignals: healthSignals,
        getNoteStore: getNoteStore,
        externalDataHub: externalDataHub,
        uiStyle: uiStyle,
        membership: membership,
        onClearAllLocalData: onClearAllLocalData,
        showPaneBack: false,
      );
    }
    return DetailPage(
      initialRaw: settings?.originalOnly ?? false,
      eventId: e.id,
      showPaneBack: false,
      backLabel: '',
    );
  }
}

class _WideLayout extends StatelessWidget {
  const _WideLayout({
    required this.device,
    required this.recordingStatus,
    required this.agentConfig,
    this.modelManager,
    this.modelGateway,
    required this.settings,
    this.authService,
    this.photoLibrary,
    this.mediaBackup,
    this.healthSignals,
    this.getNoteStore,
    this.externalDataHub,
    this.uiStyle,
    this.membership,
    this.primaryScrollProxy,
    required this.onOpenOs1,
    this.supportsDynamicIsland = false,
    this.crashStore,
    this.onClearAllLocalData,
    this.onOpenFeedback,
  });
  final DeviceStore device;
  final RecordingStatusController recordingStatus;
  final ModelManagerController? modelManager;
  final ModelGateway? modelGateway;
  final SettingsStore settings;
  final AgentConfigStore agentConfig;
  final AuthService? authService;
  final PhotoLibraryService? photoLibrary;
  final MediaBackupService? mediaBackup;
  final HealthSignalController? healthSignals;
  final GetNoteSyncStore? getNoteStore;
  final ExternalDataHubStore? externalDataHub;
  final UIStyleStore? uiStyle;
  final MembershipStore? membership;
  final _DelegatingPrimaryScrollController? primaryScrollProxy;
  final VoidCallback onOpenOs1;
  final bool supportsDynamicIsland;
  final KeyValueStore? crashStore;
  final Future<void> Function()? onClearAllLocalData;
  final VoidCallback? onOpenFeedback;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    SettingPage settingsPage(bool advanced) => SettingPage(
      advanced: advanced,
      device: device,
      modelManager: modelManager,
      modelGateway: modelGateway,
      settings: settings,
      agentConfig: agentConfig,
      authService: authService,
      photoLibrary: photoLibrary,
      mediaBackup: mediaBackup,
      healthSignals: healthSignals,
      getNoteStore: getNoteStore,
      externalDataHub: externalDataHub,
      uiStyle: uiStyle,
      membership: membership,
      supportsDynamicIsland: supportsDynamicIsland,
      crashStore: crashStore,
      onClearAllLocalData: onClearAllLocalData,
      onOpenFeedback: onOpenFeedback,
    );
    final store = StoreScope.of(context);
    final sub = store.subStack.isNotEmpty;
    // iPad / Android 15+ edge-to-edge 安全区：顶部状态栏并入顶栏，底部手势条并入底栏
    final insets = MediaQuery.paddingOf(context);
    return Column(
      children: [
        _Header(
          height: RCDims.wideChrome + insets.top,
          topInset: insets.top,
          wide: true,
          device: device,
        ),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: 380,
                child: _PagePrimaryScrollScope(
                  proxy: primaryScrollProxy,
                  active: !sub,
                  child: switch (store.rootTab) {
                    RootTab.timeline => _recordingHome(
                      store: store,
                      settings: settings,
                      device: device,
                      agentConfig: agentConfig,
                      recordingStatus: recordingStatus,
                      modelGateway: modelGateway,
                      wide: true,
                    ),
                    RootTab.setting => settingsPage(false),
                  },
                ),
              ),
              Container(width: 1, color: c.sep),
              Expanded(
                child: sub
                    ? Stack(
                        fit: StackFit.expand,
                        children: [
                          for (var i = 0; i < store.subStack.length; i++)
                            _PagePrimaryScrollScope(
                              key: ValueKey(
                                'wide-sub-${store.subStack[i].type}-${store.subStack[i].id}',
                              ),
                              proxy: primaryScrollProxy,
                              active: i == store.subStack.length - 1,
                              child: Offstage(
                                offstage: i != store.subStack.length - 1,
                                child: Material(
                                  color: c.bg,
                                  child:
                                      store.subStack[i] ==
                                          const RouteEntry('setsub', 'advanced')
                                      ? settingsPage(true)
                                      : store.subStack[i].type == 'take'
                                      ? TakeDetailPage(id: store.subStack[i].id)
                                      : _wideSubPage(
                                          store,
                                          store.subStack[i],
                                          settings: settings,
                                          prev: i > 0
                                              ? store.subStack[i - 1]
                                              : null,
                                          showPaneBack: i > 0,
                                          agentConfig: agentConfig,
                                          device: device,
                                          modelManager: modelManager,
                                          modelGateway: modelGateway,
                                          authService: authService,
                                          healthSignals: healthSignals,
                                          mediaBackup: mediaBackup,
                                          getNoteStore: getNoteStore,
                                          externalDataHub: externalDataHub,
                                          uiStyle: uiStyle,
                                          membership: membership,
                                          onClearAllLocalData:
                                              onClearAllLocalData,
                                        ),
                                ),
                              ),
                            ),
                        ],
                      )
                    : const _EmptyPane(),
              ),
            ],
          ),
        ),
        _BottomNav(
          demand: settings.onDemand,
          height: RCDims.wideChrome + insets.bottom,
          bottomInset: insets.bottom,
          onOpenOs1: onOpenOs1,
        ),
      ],
    );
  }
}

class _EmptyPane extends StatelessWidget {
  const _EmptyPane();

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return Center(
      key: const Key('empty-pane'),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.schedule, size: 40, color: c.ax),
          const SizedBox(height: 10),
          Text(
            '选择左侧记录查看详情',
            style: TextStyle(fontSize: 13, color: c.sec),
          ),
        ],
      ),
    );
  }
}
