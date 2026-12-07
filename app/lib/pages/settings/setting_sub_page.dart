/// Setting 二级配置页 —— 本地语音引擎 / 云端模型设置 / Agent 预设与提示词 / 扩展能力（Skills · Tools · MCP）。
///
/// 窄屏由外层 `AppShell` 顶栏面包屑（`‹ Setting`）返回；宽屏置于右栏；
/// 无 `StoreScope` 的独立挂载场景（如单页测试）自动提供顶部返回栏。
library;

import 'dart:async';
import 'dart:io';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

import '../../core/config/remote/model_gateway_config.dart';
import '../../core/device/card_gateway.dart';
import '../../core/store/agent_config_store.dart';
import '../../core/store/app_store.dart';
import '../../core/store/device_store.dart';
import '../../core/store/membership_store.dart';
import '../../core/store/ui_style_store.dart';
import '../../core/store/voiceprint_library_store.dart';
import '../../core/theme/tokens.dart';
import '../../services/audio/voice_sample_capture.dart';
import '../../services/auth/oauth_config.dart';
import '../../services/auth_service.dart';
import '../../services/external_data/external_data_hub_store.dart';
import '../../services/external_data/getnote_sync_store.dart';
import '../../services/health/health_signal_controller.dart';
import '../../services/media/icloud_sync_service.dart';
import '../../services/media/media_backup_service.dart';
import '../../services/memory/memory_search_scope.dart';
import '../../services/net/api_exception.dart';
import '../../services/net/model_gateway.dart';
import '../../services/net/model_provider_store.dart';
import '../../services/transcribe/asr_models.dart';
import '../../services/transcribe/byo_asr_client.dart';
import '../../services/transcribe/local_asr_service.dart';
import '../../services/transcribe/model_manager_controller.dart';
import '../../services/transcribe/system_speech_client.dart';
import '../../services/watch/watch_hardware_service.dart';
import '../../widgets/rc_switch.dart';
import '../../widgets/store_scope.dart';
import 'account_data_actions.dart';
import 'agent_apps_body.dart';
import '../../services/agent_apps/agent_app_store.dart';
import 'developer_schedule_section.dart';
import 'dyj_hfp_call_test_section.dart';
import 'external_data_hub_body.dart';
import 'getnote_sync_body.dart';
import 'health_signal_body.dart';
import 'membership_body.dart';
import 'memory_search_body.dart';
import 'ui_style_body.dart';

class SettingSubPage extends StatelessWidget {
  const SettingSubPage({
    super.key,
    required this.subId,
    required this.agentConfig,
    this.device,
    this.modelManager,
    this.byoAsrClient,
    this.modelProviders,
    this.modelGateway,
    this.authService,
    this.healthSignals,
    this.mediaBackup,
    this.getNoteStore,
    this.externalDataHub,
    this.uiStyle,
    this.membership,
    this.onClearAllLocalData,
    this.showPaneBack = false,
    this.backLabel = '返回 Setting',
    this.standalone = false,
    this.standaloneBackLabel = 'Setting',
  });

  final String
  subId; // 'membership' | 'login' | 'style' | 'local' | 'cloud' | 'prompts' | 'voiceprint' | 'ext' | 'mem' | 'island' | 'watch' | 'exthw' | 'extapi' | 'extdata' | 'extapi:<id>' | 'health' | 'icloud' | 'data' | 'dev'
  final AgentConfigStore agentConfig;
  final DeviceStore? device;
  final ModelManagerController? modelManager;
  final ByoAsrClient? byoAsrClient;
  final ModelProviderStore? modelProviders;
  final ModelGateway? modelGateway;
  final AuthService? authService;
  final HealthSignalController? healthSignals;
  final MediaBackupService? mediaBackup;
  final GetNoteSyncStore? getNoteStore;
  final ExternalDataHubStore? externalDataHub;
  final UIStyleStore? uiStyle;
  final MembershipStore? membership;
  final Future<void> Function()? onClearAllLocalData;
  final bool showPaneBack;
  final String backLabel;
  final bool standalone;
  final String standaloneBackLabel;

  ExternalDataHubStore get _hub =>
      externalDataHub ?? ExternalDataHubStore.instance;

  String get _title {
    if (subId.startsWith('extapi:')) {
      final cid = subId.substring(7);
      return _hub.connectorById(cid)?.name ?? '第三方 API 接入';
    }
    return switch (subId) {
      'membership' => '会员与订阅',
      'login' => '云端账号授权',
      'style' => '界面风格',
      'local' => '本地语音引擎',
      'cloud' => '云端模型设置',
      'prompts' => '预设风格与提示词',
      'voiceprint' => '声纹识别',
      'proapps' => '专业应用管理',
      'ext' => '扩展能力（Skills · Tools · MCP）',
      'mem' => '本机记忆检索',
      'island' => '灵动岛与操作按钮',
      'watch' => 'Apple Watch 联动',
      'exthw' => '第三方硬件 SDK',
      'extapi' || 'extnotes' || 'extrecorders' => '第三方 API 接入',
      'extdata' => 'Get 笔记',
      'health' => '行为与健康信号',
      'icloud' => 'iCloud 同步与本机文件',
      'data' => '数据管理',
      'dev' => '开发者设置',
      _ => '设置详情',
    };
  }

  Widget? _buildTitleHelpButton() {
    if (subId == 'local') {
      return _SettingsHelpButton(
        key: const Key('local-engine-help'),
        title: _title,
        message: [
          '录音在本机转成文字。',
          if (modelManager?.supportsSystemAsr == true)
            '系统转写使用${modelManager!.systemCapabilities.effectiveEngineTitle}。'
          else
            '此设备可下载增强转写模型。',
          '增强转写（SenseVoice）约 228 MB，适合多语言和方言录音。',
          '区分说话人（CAM++）约 27 MB，按声音区分说话人。',
          '人声检测（Silero VAD）随应用内置，用于跳过静音。',
        ].join('\n\n'),
      );
    }
    if (subId == 'cloud') {
      return const _SettingsHelpButton(
        key: Key('cloud-provider-help'),
        title: '模型服务',
        message:
            '外脑会按场景自动选择模型。第三方服务使用你选择的模型并计入该服务商的用量。提示词、技能与 Agent 流程仍由本机管理，任务所需内容会发给选中的服务商。',
      );
    }
    if (subId == 'exthw') {
      return const _SettingsHelpButton(
        key: Key('ext-hw-help'),
        title: '第三方硬件 SDK',
        message: '开启对应设备后，可在首页右上角设备列表中扫描连接第三方硬件，固件升级与配网请继续使用各硬件官方 App。',
      );
    }
    if (subId == 'extapi' || subId == 'extnotes' || subId == 'extrecorders') {
      return const _SettingsHelpButton(
        key: Key('ext-api-help'),
        title: '第三方 API 接入',
        message:
            '支持通过各平台官方 API 连续翻页拉取全部历史笔记、阅读划线与云端录音记录。\n\n开启「自动导入」后，系统每 60 分钟自动检查新增与更新；所有密钥均仅保存于本机系统密钥库（Keychain）。',
      );
    }
    if (subId == 'extdata') {
      return const _SettingsHelpButton(
        key: Key('getnote-help'),
        title: 'Get 笔记',
        message:
            '请在 biji.com/openapi 创建应用并获取 Client ID（cli_...）与 API Key（gk_live_...）。\n\n同步时会从第 1 页起连续游标翻页直至全部历史拉取完成，每页结果实时落盘并按 note_id 幂等去重；凭据仅保存在本机系统密钥库（Keychain）。',
      );
    }
    if (subId.startsWith('extapi:')) {
      final cid = subId.substring(7);
      final conn = _hub.connectorById(cid);
      if (conn == null) return null;
      return _SettingsHelpButton(
        key: Key('ext-conn-help-$cid'),
        title: conn.name,
        message:
            '${conn.setupGuide}\n\n所有凭据仅保存于本机系统密钥库（Keychain），开启「自动导入」后每 60 分钟自动检查新增与更新。',
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final appStore = StoreScope.maybeOf(context);
    final helpBtn = _buildTitleHelpButton();
    return Scaffold(
      backgroundColor: c.bg,
      appBar: standalone
          ? AppBar(
              backgroundColor: c.bg,
              surfaceTintColor: Colors.transparent,
              elevation: 0,
              leadingWidth: standaloneBackLabel == 'Setting' ? 108 : 164,
              leading: TextButton.icon(
                key: const Key('standalone-crumb-back'),
                onPressed: () => Navigator.of(context).maybePop(),
                icon: Icon(Icons.chevron_left, size: 18, color: c.label),
                label: Text(
                  standaloneBackLabel,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w600,
                    color: c.label,
                  ),
                ),
              ),
            )
          : null,
      body: ColoredBox(
        key: const Key('p-setsub'),
        color: c.bg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (showPaneBack && appStore != null)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('pb-setsub'),
                  onPressed: appStore.goBack,
                  icon: const Icon(Icons.chevron_left, size: 18),
                  label: Text(backLabel),
                  style: TextButton.styleFrom(
                    foregroundColor: c.sec,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    minimumSize: Size.zero,
                    textStyle: const TextStyle(fontSize: 13),
                  ),
                ),
              ),
            Expanded(
              child: ListView(
                key: Key('setsub-scroll-$subId'),
                padding: EdgeInsets.fromLTRB(
                  22,
                  14,
                  22,
                  RCDims.pageBottomPad +
                      (standalone ? MediaQuery.paddingOf(context).bottom : 0),
                ),
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _title,
                          key: const Key('setsub-title'),
                          style: TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w800,
                            color: c.label,
                          ),
                        ),
                      ),
                      ?helpBtn,
                    ],
                  ),
                  const SizedBox(height: 14),
                  switch (subId) {
                    'membership' => _membershipBody(context),
                    'login' => _LoginAuthBody(
                      authService: authService,
                      device: device,
                    ),
                    'style' => UIStyleBody(
                      styleStore: uiStyle,
                      device: device,
                    ),
                    'local' => _LocalEngineBody(
                      controller: modelManager,
                      config: agentConfig,
                      byoAsrClient: byoAsrClient,
                    ),
                    'cloud' => _CloudModelBody(
                      config: agentConfig,
                      store: modelProviders ?? ModelProviderStore.instance,
                      modelGateway: modelGateway,
                      authService: authService,
                    ),
                    'prompts' => _AgentPromptsBody(config: agentConfig),
                    'voiceprint' => _VoiceprintBody(controller: modelManager),
                    'proapps' => AgentAppsSettingsBody(
                      pkgStore: AgentAppStore.instance,
                      appStore: appStore,
                    ),
                    'ext' => _AgentExtensionsBody(config: agentConfig),
                    'mem' => _memorySearchBody(context),
                    'island' => _DynamicIslandBody(config: agentConfig),
                    'watch' => _AppleWatchLinkBody(
                      config: agentConfig,
                      device: device,
                    ),
                    'exthw' => _ExtHardwareLinkBody(
                      config: agentConfig,
                      device: device,
                    ),
                    'extapi' || 'extnotes' || 'extrecorders' =>
                      ExternalApiListBody(
                        getNoteStore: getNoteStore ?? GetNoteSyncStore.instance,
                        hubStore: _hub,
                        onOpenSub: standalone
                            ? (targetId) {
                                Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => SettingSubPage(
                                      subId: targetId,
                                      agentConfig: agentConfig,
                                      device: device,
                                      modelManager: modelManager,
                                      modelProviders: modelProviders,
                                      modelGateway: modelGateway,
                                      authService: authService,
                                      healthSignals: healthSignals,
                                      getNoteStore: getNoteStore,
                                      externalDataHub: externalDataHub,
                                      uiStyle: uiStyle,
                                      membership:
                                          membership ??
                                          MembershipScope.maybeOf(context),
                                      standalone: true,
                                      standaloneBackLabel: '第三方 API 接入',
                                    ),
                                  ),
                                );
                              }
                            : null,
                      ),
                    'extdata' => GetNoteSyncBody(
                      store: getNoteStore ?? GetNoteSyncStore.instance,
                    ),
                    final s when s.startsWith('extapi:') =>
                      ExternalConnectorDetailBody(
                        store: _hub,
                        connectorId: s.substring(7),
                      ),
                    'health' =>
                      healthSignals == null
                          ? const Text('采集服务未装载')
                          : HealthSignalSettingsBody(
                              controller: healthSignals!,
                            ),
                    'icloud' => _ICloudSyncSubBody(
                      config: agentConfig,
                      mediaBackup:
                          mediaBackup ?? StoreScope.maybeOf(context)?.mediaBackup,
                    ),
                    'data' => _DataManagementSubBody(
                      device: device,
                      healthSignals: healthSignals,
                      onClearAllLocalData: onClearAllLocalData,
                    ),
                    'dev' => _DeveloperCleanBody(
                      config: agentConfig,
                      membership:
                          membership ?? MembershipScope.maybeOf(context),
                      device: device,
                    ),
                    _ => const SizedBox.shrink(),
                  },
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _membershipBody(BuildContext context) {
    final resolved = membership ?? MembershipScope.maybeOf(context);
    if (resolved != null) {
      return MembershipBody(store: resolved);
    }
    return const _OwnedMembershipBody();
  }

  Widget _memorySearchBody(BuildContext context) {
    final service = MemorySearchScope.maybeOf(context);
    if (service == null) {
      return const Text('检索服务未装载', key: Key('memory-search-missing'));
    }
    return MemorySearchBody(ask: service.ask);
  }
}

/// 当独立测试未挂载 [MembershipScope] 时自持一个生命周期受控的 [MembershipStore]。
class _OwnedMembershipBody extends StatefulWidget {
  const _OwnedMembershipBody();

  @override
  State<_OwnedMembershipBody> createState() => _OwnedMembershipBodyState();
}

class _OwnedMembershipBodyState extends State<_OwnedMembershipBody> {
  late final MembershipStore _store = MembershipStore();

  @override
  void dispose() {
    _store.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MembershipBody(store: _store);
}

class _SettingsHelpButton extends StatelessWidget {
  const _SettingsHelpButton({
    super.key,
    required this.title,
    required this.message,
  });

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: '查看说明',
    icon: const Icon(Icons.help_outline, size: 20),
    onPressed: () => showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: SingleChildScrollView(child: Text(message)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    ),
  );
}

// ── 1) 本地语音引擎 ──────────────────────────────────────────

class _LocalEngineBody extends StatefulWidget {
  const _LocalEngineBody({
    required this.controller,
    this.config,
    this.byoAsrClient,
  });

  final ModelManagerController? controller;
  final AgentConfigStore? config;
  final ByoAsrClient? byoAsrClient;

  @override
  State<_LocalEngineBody> createState() => _LocalEngineBodyState();
}

class _LocalEngineBodyState extends State<_LocalEngineBody> {
  late final TextEditingController _byoUrlCtrl;
  late final TextEditingController _byoModelCtrl;
  late final TextEditingController _byoKeyCtrl;
  late final TextEditingController _hotwordCtrl;
  bool _byoBusy = false;
  String? _byoStatusMsg;
  bool _byoStatusOk = false;

  @override
  void initState() {
    super.initState();
    final cfg = widget.config;
    _byoUrlCtrl = TextEditingController(text: cfg?.byoAsrUrl ?? '');
    _byoModelCtrl = TextEditingController(text: cfg?.byoAsrModel ?? '');
    _byoKeyCtrl = TextEditingController(text: cfg?.byoAsrApiKey ?? '');
    _hotwordCtrl = TextEditingController();
    _byoStatusOk = cfg?.byoAsrConnected ?? false;
    _byoStatusMsg = _byoStatusOk ? '已连接' : null;
    final ctrl = widget.controller;
    if (ctrl != null && !ctrl.hasStatuses) {
      unawaited(ctrl.refresh());
    }
  }

  @override
  void dispose() {
    _byoUrlCtrl.dispose();
    _byoModelCtrl.dispose();
    _byoKeyCtrl.dispose();
    _hotwordCtrl.dispose();
    super.dispose();
  }

  void _showHint(BuildContext context, String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  ({String title, String content}) _deleteDialogCopy(
    ModelManagerController ctrl,
    ModelSpec spec,
  ) {
    if (spec.id == senseVoiceSpec.id) {
      return (
        title: '删除增强转写？',
        content: ctrl.supportsSystemAsr
            ? '删除后使用系统转写。可随时重新下载。'
            : '删除后将暂停本地转写，直到重新下载。',
      );
    }
    return (title: '删除说话人识别？', content: '新录音将暂时无法区分说话人。可随时重新下载。');
  }

  Future<void> _confirmDeleteModel(
    BuildContext context,
    ModelManagerController ctrl,
    ModelSpec spec,
  ) async {
    final copy = _deleteDialogCopy(ctrl, spec);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('model-delete-confirm-dialog'),
        title: Text(copy.title),
        content: Text(copy.content),
        actions: [
          TextButton(
            key: const Key('model-delete-cancel-btn'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('model-delete-confirm-btn'),
            style: FilledButton.styleFrom(
              backgroundColor: context.rc.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ctrl.delete(spec);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    final config = widget.config;
    final listenables = <Listenable>[?ctrl, ?config];
    if (listenables.isEmpty) {
      return _buildContent(context);
    }
    return ListenableBuilder(
      listenable: Listenable.merge(listenables),
      builder: (ctx, _) => _buildContent(ctx),
    );
  }

  Widget _buildContent(BuildContext context) {
    final ctrl = widget.controller;
    final cfg = widget.config;
    final specs =
        ctrl?.specs ??
        const [senseVoiceSpec, sileroVadSpec, campplusEmbeddingSpec];
    final effectiveMode =
        ctrl?.effectiveAsrMode ??
        ((cfg?.preferredAsrEngine == 'byo_cloud' &&
                (cfg?.byoAsrConnected ?? false))
            ? 'byo_cloud'
            : 'pending');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildStatusCard(context, ctrl, effectiveMode),
        const SizedBox(height: 18),
        const _SubSectionLabel('转写方式'),
        const SizedBox(height: 8),
        _buildEngineSelectorCard(context, ctrl, effectiveMode),
        const SizedBox(height: 18),
        const _SubSectionLabel('下载管理'),
        for (final spec in specs.where((spec) => !spec.bundled)) ...[
          const SizedBox(height: 10),
          _buildSpecCard(context, spec, ctrl),
        ],
        if (cfg != null) ...[
          const SizedBox(height: 18),
          const _SubSectionLabel('热词'),
          const SizedBox(height: 8),
          _buildHotwordsCard(context, cfg),
        ],
      ],
    );
  }

  Widget _buildStatusCard(
    BuildContext context,
    ModelManagerController? ctrl,
    String effectiveMode,
  ) {
    final c = context.rc;
    final sysCaps =
        ctrl?.systemCapabilities ?? SystemSpeechCapabilities.unsupported;
    final speakerReady = ctrl?.speakerReady ?? false;
    final configured = ctrl?.configured ?? false;

    final isReady =
        effectiveMode == 'system' ||
        effectiveMode == 'sensevoice' ||
        effectiveMode == 'byo_cloud';
    final title = effectiveMode == 'byo_cloud'
        ? '自建转写已启用'
        : isReady
        ? '本地转写已就绪'
        : (ctrl != null && !configured ? '下载服务暂不可用' : '等待下载转写模型');

    final showActionBtn =
        ctrl != null &&
        (effectiveMode == 'pending' || !speakerReady || ctrl.hasRemoteUpdates);
    final showSysPackDownload =
        ctrl != null &&
        effectiveMode == 'system' &&
        sysCaps.isAndroid &&
        !sysCaps.offlinePackInstalled &&
        sysCaps.canDownloadOfflinePack;
    final String btnLabel;
    if (ctrl != null && ctrl.busy) {
      btnLabel = '下载中…';
    } else if (ctrl != null &&
        ctrl.hasRemoteUpdates &&
        speakerReady &&
        isReady) {
      btnLabel = '更新模型';
    } else if (isReady && !speakerReady) {
      btnLabel = '下载说话人识别';
    } else {
      btnLabel = '下载增强转写';
    }

    return Container(
      key: const Key('local-status-card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isReady ? c.ok : c.warn,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
              ),
            ],
          ),
          if (showActionBtn || showSysPackDownload) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (showSysPackDownload)
                  OutlinedButton(
                    key: const Key('model-dl-sys-pack'),
                    onPressed: ctrl.busy
                        ? null
                        : () => unawaited(ctrl.requestSystemLanguagePack()),
                    child: const Text('下载中文语音包'),
                  ),
                if (showActionBtn)
                  OutlinedButton(
                    key: const Key('model-install-all'),
                    onPressed: ctrl.busy || !configured
                        ? null
                        : () => unawaited(
                            effectiveMode == 'pending' || ctrl.hasRemoteUpdates
                                ? ctrl.installAll()
                                : ctrl.installSpec(campplusEmbeddingSpec),
                          ),
                    child: Text(btnLabel),
                  ),
              ],
            ),
          ],
          if (ctrl != null && ctrl.busy) ...[
            const SizedBox(height: 10),
            LinearProgressIndicator(
              value: ctrl.progress > 0 ? ctrl.progress : null,
              minHeight: 4,
              backgroundColor: c.sep,
            ),
            const SizedBox(height: 6),
            Text(
              ctrl.text,
              key: const Key('model-progress-text'),
              style: TextStyle(fontSize: 12, color: c.sec),
            ),
          ],
          if (ctrl != null && ctrl.error != null) ...[
            const SizedBox(height: 8),
            Text(
              '下载失败，请重试',
              key: const Key('model-error'),
              style: TextStyle(fontSize: 12, height: 1.4, color: c.danger),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _saveByoAsr() async {
    final cfg = widget.config;
    if (_byoBusy || cfg == null) return;
    final url = _byoUrlCtrl.text.trim();
    final rawModel = _byoModelCtrl.text.trim();
    final model = rawModel.isEmpty ? 'whisper-1' : rawModel;
    final key = _byoKeyCtrl.text.trim();
    setState(() {
      _byoBusy = true;
      _byoStatusMsg = null;
    });
    final ctrl = widget.controller;
    String? err;
    if (ctrl != null) {
      err = await ctrl.connectAndEnableByoAsr(
        url: url,
        model: model,
        apiKey: key,
        client: widget.byoAsrClient,
      );
    } else {
      final tester = widget.byoAsrClient ?? ByoAsrClient();
      try {
        await tester.testConnection(
          baseUrl: url,
          model: model,
          apiKey: key,
        );
        await cfg.updateByoAsrConfig(
          url: url,
          model: model,
          apiKey: key,
          connected: true,
        );
        await cfg.setPreferredAsrEngine('byo_cloud');
      } on AsrException catch (e) {
        err = e.message;
        await cfg.updateByoAsrConfig(
          url: url,
          model: model,
          apiKey: key,
          connected: false,
        );
      } on Object catch (e) {
        err = '$e';
      }
    }
    if (!mounted) return;
    setState(() {
      _byoBusy = false;
      _byoStatusOk = err == null;
      _byoStatusMsg = err ?? '已连接';
    });
  }

  Future<void> _submitHotword(AgentConfigStore cfg) async {
    final raw = _hotwordCtrl.text.trim();
    if (raw.isEmpty) return;
    await cfg.addHotwordsFromRaw(raw);
    if (!mounted) return;
    _hotwordCtrl.clear();
  }

  Widget _buildEngineSelectorCard(
    BuildContext context,
    ModelManagerController? ctrl,
    String effectiveMode,
  ) {
    final c = context.rc;
    final cfg = widget.config;
    final sysOk = ctrl?.supportsSystemAsr ?? false;
    final senseInstalled = ctrl?.statusFor(senseVoiceSpec)?.installed ?? false;
    final configured = ctrl?.configured ?? false;
    final byoSelected = ctrl != null
        ? ctrl.selectedEngine == LocalAsrEngineMode.byoCloud
        : cfg?.preferredAsrEngine == 'byo_cloud';

    final senseStateLabel = senseInstalled
        ? '已下载'
        : (ctrl?.busy == true &&
                  ctrl?.selectedEngine != LocalAsrEngineMode.system
              ? '下载中…'
              : '需下载');

    return Container(
      key: const Key('asr-engine-group'),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        children: [
          if (sysOk) ...[
            _buildEngineOptionRow(
              context,
              key: const Key('asr-opt-system'),
              title: '系统转写',
              tags: [
                _tagPill(
                  '免下载',
                  bg: c.isDark
                      ? const Color(0xFF242428)
                      : const Color(0xFFF0F0EC),
                  fg: c.sec,
                ),
              ],
              selected: effectiveMode == 'system',
              onTap: ctrl == null || ctrl.busy
                  ? null
                  : () => unawaited(
                      ctrl.selectAsrEngine(LocalAsrEngineMode.system),
                    ),
            ),
            Divider(height: 1, thickness: 1, color: c.sep),
          ],
          _buildEngineOptionRow(
            context,
            key: const Key('asr-opt-sensevoice'),
            title: '增强转写',
            tags: [
              _tagPill(
                senseStateLabel,
                bg: c.isDark
                    ? const Color(0xFF242428)
                    : const Color(0xFFF0F0EC),
                fg: c.sec,
              ),
            ],
            selected: effectiveMode == 'sensevoice',
            onTap: ctrl == null || ctrl.busy
                ? null
                : () {
                    if (!senseInstalled && !configured) {
                      _showHint(context, '下载服务暂不可用');
                      return;
                    }
                    unawaited(
                      ctrl.selectAsrEngine(LocalAsrEngineMode.sensevoice),
                    );
                  },
          ),
          if (cfg != null) ...[
            Divider(height: 1, thickness: 1, color: c.sep),
            _buildEngineOptionRow(
              context,
              key: const Key('asr-opt-byo-cloud'),
              title: '自建服务',
              tags: [
                if (cfg.byoAsrConnected)
                  _tagPill(
                    cfg.byoAsrModel.isNotEmpty ? cfg.byoAsrModel : '已启用',
                    bg: c.isDark
                        ? c.ok.withValues(alpha: 0.16)
                        : const Color(0xFFE8F5EA),
                    fg: c.okInk,
                  ),
              ],
              selected: byoSelected,
              onTap: ctrl?.busy == true
                  ? null
                  : () => unawaited(
                      ctrl != null
                          ? ctrl.selectAsrEngine(LocalAsrEngineMode.byoCloud)
                          : cfg.setPreferredAsrEngine('byo_cloud'),
                    ),
            ),
            if (byoSelected) _buildByoForm(context, c),
          ],
        ],
      ),
    );
  }

  Widget _buildByoForm(BuildContext context, RCColorScheme c) {
    final statusMsg = _byoStatusMsg;
    return Container(
      key: const Key('nc-byo-asr-card'),
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 14),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: c.sep)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 8),
          TextField(
            key: const Key('byo-asr-url-inp'),
            controller: _byoUrlCtrl,
            style: TextStyle(fontSize: 13.5, color: c.label),
            decoration: const InputDecoration(
              labelText: '服务地址',
              hintText: 'http://192.168.1.x:8000/v1',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('byo-asr-model-inp'),
            controller: _byoModelCtrl,
            style: TextStyle(fontSize: 13.5, color: c.label),
            decoration: const InputDecoration(
              labelText: '模型',
              hintText: 'whisper-1',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('byo-asr-key-inp'),
            controller: _byoKeyCtrl,
            obscureText: true,
            style: TextStyle(fontSize: 13.5, color: c.label),
            decoration: const InputDecoration(
              labelText: 'API Key（可选）',
              hintText: '免密可留空',
              isDense: true,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 10),
          FilledButton(
            key: const Key('byo-asr-save-btn'),
            onPressed: _byoBusy ? null : () => unawaited(_saveByoAsr()),
            child: Text(_byoBusy ? '连接中…' : '连接并启用'),
          ),
          if (statusMsg != null && statusMsg.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              statusMsg,
              key: const Key('byo-asr-status'),
              style: TextStyle(
                fontSize: 12,
                color: _byoStatusOk ? c.okInk : c.danger,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHotwordsCard(BuildContext context, AgentConfigStore cfg) {
    final c = context.rc;
    final list = cfg.hotwords;
    return Container(
      key: const Key('nc-hotwords-card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            key: const Key('hotwords-list'),
            spacing: 6,
            runSpacing: 6,
            children: [
              if (list.isEmpty)
                Text(
                  '暂无热词',
                  style: TextStyle(fontSize: 12.5, color: c.sec),
                )
              else
                for (var i = 0; i < list.length; i++)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: c.isDark
                          ? const Color(0xFF242428)
                          : const Color(0xFFF0F0EC),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          list[i],
                          style: TextStyle(fontSize: 12.5, color: c.label),
                        ),
                        const SizedBox(width: 5),
                        GestureDetector(
                          key: Key('hotword-del-$i'),
                          onTap: () => unawaited(cfg.removeHotwordAt(i)),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 2),
                            child: Text(
                              '×',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.sec,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  key: const Key('hotword-inp'),
                  controller: _hotwordCtrl,
                  style: TextStyle(fontSize: 13.5, color: c.label),
                  decoration: const InputDecoration(
                    hintText: '添加热词，逗号分隔',
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => unawaited(_submitHotword(cfg)),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                key: const Key('hotword-add-btn'),
                onPressed: () => unawaited(_submitHotword(cfg)),
                child: const Text('添加'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildEngineOptionRow(
    BuildContext context, {
    required Key key,
    required String title,
    required List<Widget> tags,
    required bool selected,
    required VoidCallback? onTap,
  }) {
    final c = context.rc;
    return InkWell(
      key: key,
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: c.label,
                    ),
                  ),
                  ...tags,
                ],
              ),
            ),
            const SizedBox(width: 10),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                selected ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 20,
                color: selected ? c.ok : c.ax,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tagPill(String label, {required Color bg, required Color fg}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(label, style: TextStyle(fontSize: 10.5, color: fg)),
    );
  }

  Widget _buildSpecCard(
    BuildContext context,
    ModelSpec spec,
    ModelManagerController? ctrl,
  ) {
    final c = context.rc;
    final status = ctrl?.statusFor(spec);
    final installed = status?.installed ?? false;
    final isTranscription = spec.id == senseVoiceSpec.id;
    final title = isTranscription ? '增强转写' : '区分说话人';
    final sizeText = _formatBytes(
      installed ? status?.presentBytes ?? 0 : spec.totalBytes,
    );
    final pillLabel = installed ? '已下载' : '未下载';
    final dlBtnKey = Key(isTranscription ? 'model-dl-asr' : 'model-dl-spk');
    final dlBtnLabel = isTranscription ? '下载并启用' : '下载';

    return Container(
      key: Key('model-row-${spec.id}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
              ),
              _tagPill(
                pillLabel,
                bg: installed
                    ? (c.isDark
                          ? c.ok.withValues(alpha: 0.16)
                          : const Color(0xFFE8F5EA))
                    : (c.isDark
                          ? const Color(0xFF242428)
                          : const Color(0xFFF0F0EC)),
                fg: installed ? c.okInk : c.sec,
              ),
              if (ctrl != null && installed && !spec.bundled) ...[
                const SizedBox(width: 4),
                IconButton(
                  key: Key('model-delete-${spec.id}'),
                  tooltip: '删除模型',
                  onPressed: ctrl.busy
                      ? null
                      : () =>
                            unawaited(_confirmDeleteModel(context, ctrl, spec)),
                  icon: Icon(Icons.delete_outline, size: 17, color: c.sec),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 26,
                    minHeight: 26,
                  ),
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ],
          ),
          if (sizeText != '—')
            Text(sizeText, style: TextStyle(fontSize: 12, color: c.sec)),
          if (ctrl != null && !installed && !spec.bundled) ...[
            const SizedBox(height: 10),
            OutlinedButton(
              key: dlBtnKey,
              onPressed: ctrl.busy || !ctrl.configured
                  ? null
                  : () => unawaited(ctrl.installSpec(spec)),
              child: Text(ctrl.busy ? '下载中…' : dlBtnLabel),
            ),
          ],
        ],
      ),
    );
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '—';
    final kb = bytes / 1024;
    if (kb < 1024) return '${kb.toStringAsFixed(0)}KB';
    final mb = bytes / (1024 * 1024);
    return mb >= 100
        ? '${mb.toStringAsFixed(0)}MB'
        : '${mb.toStringAsFixed(1)}MB';
  }
}

// ── 2) 云端模型设置 ──────────────────────────────────────────

class _CloudModelBody extends StatefulWidget {
  const _CloudModelBody({
    required this.config,
    required this.store,
    this.modelGateway,
    this.authService,
  });

  final AgentConfigStore config;
  final ModelProviderStore store;
  final ModelGateway? modelGateway;
  final AuthService? authService;

  @override
  State<_CloudModelBody> createState() => _CloudModelBodyState();
}

class _CloudModelBodyState extends State<_CloudModelBody> {
  ModelProviderStore get _store => widget.store;
  final _keyCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _manualModelCtrl = TextEditingController();
  ModelProvider? _editing;
  bool _advanced = false;
  bool _dirty = false;
  bool _busy = false;
  bool _connected = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_loadProfiles());
  }

  Future<void> _loadProfiles() async {
    try {
      await _store.load();
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Exception {
      if (mounted) setState(() => _error = '暂时无法读取服务设置');
    }
    await _maybeAutoRefreshWainaoCatalog();
  }

  bool get _hasWainaoSession {
    final gw = widget.modelGateway;
    if (gw != null) return gw.hasSession;
    return widget.authService?.isSignedIn ?? false;
  }

  Future<void> _maybeAutoRefreshWainaoCatalog() async {
    final gw = widget.modelGateway;
    if (gw == null || !_hasWainaoSession || gw.usesExternalProvider) return;
    if (gw.discoveredTextModels.isNotEmpty) return;
    await gw.ensureModelsDiscovered();
    if (!mounted) return;
    if (gw.discoveredTextModels.isNotEmpty) {
      widget.config.syncGatewayModels(
        gw.discoveredTextModels,
        primaryTextModel: gw.textModel,
      );
    }
  }

  @override
  void dispose() {
    _keyCtrl.dispose();
    _urlCtrl.dispose();
    _manualModelCtrl.dispose();
    super.dispose();
  }

  void _openProvider(ModelProvider provider) {
    final opening = _editing != provider;
    setState(() {
      _editing = _editing == provider ? null : provider;
      _advanced = false;
      _dirty = false;
      _connected = false;
      _error = null;
      _keyCtrl.clear();
      _manualModelCtrl.clear();
      _urlCtrl.text = _store.profileFor(provider).baseUrl;
    });
    if (opening && provider == ModelProvider.wainao) {
      unawaited(_maybeAutoRefreshWainaoCatalog());
    }
  }

  Future<void> _refreshWainaoCatalog() => _run(() async {
    final gw = widget.modelGateway;
    if (gw == null) {
      throw const ApiNotConfiguredException('当前界面未接入外脑网关实例');
    }
    if (!gw.hasSession) {
      throw const ApiUnauthorizedException('尚未登录外脑账号，请先登录后刷新模型列表');
    }
    await gw.ensureModelsDiscovered(force: true);
    if (gw.discoveredTextModels.isNotEmpty) {
      widget.config.syncGatewayModels(
        gw.discoveredTextModels,
        primaryTextModel: gw.textModel,
      );
    }
    final err = gw.catalogError?.trim() ?? '';
    if (err.isNotEmpty) {
      throw ApiHttpException(err, statusCode: 500);
    }
    if (mounted) {
      setState(() => _connected = true);
    }
  });

  List<String> _wainaoCandidateModels(ModelProviderProfile wainaoProfile) {
    final ordered = <String>[];
    void addAll(Iterable<String> items) {
      for (final raw in items) {
        final t = raw.trim();
        if (t.isNotEmpty && !ordered.contains(t)) ordered.add(t);
      }
    }

    final gw = widget.modelGateway;
    if (gw != null) {
      addAll(gw.discoveredTextModels);
      addAll(gw.discoveredModels.map((m) => m.id));
    }
    addAll(
      widget.config.availableCloudModels
          .where((m) => m.fromGateway)
          .map((m) => m.id),
    );
    if (wainaoProfile.summaryModel.trim().isNotEmpty) {
      addAll([wainaoProfile.summaryModel]);
    }
    addAll(wainaoProfile.sceneModels.values);
    return ordered;
  }

  Future<void> _pickWainaoModel(ModelScene scene) async {
    final profile = _store.profileFor(ModelProvider.wainao);
    final isSummary = scene == ModelScene.summary;
    final candidates = _wainaoCandidateModels(profile);
    final currentVal = isSummary
        ? profile.summaryModel
        : (profile.sceneModels[scene] ?? '');
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ProviderModelPicker(
        models: candidates,
        selected: currentVal,
        label: isSummary ? '外脑默认模型（总结 / 对话）' : '外脑 · ${scene.label}',
        emptyOptionLabel: isSummary ? '跟随后端默认' : '跟随后端默认',
      ),
    );
    if (!mounted || selected == null) return;
    await _run(() async {
      final latest = _store.profileFor(ModelProvider.wainao);
      if (isSummary) {
        await _store.saveWainaoOverrides(summaryModel: selected);
      } else {
        final overrides = Map<ModelScene, String>.of(latest.sceneModels);
        if (selected.isEmpty) {
          overrides.remove(scene);
        } else {
          overrides[scene] = selected;
        }
        await _store.saveWainaoOverrides(sceneModels: overrides);
      }
    });
  }

  void _markDirty(String _) {
    setState(() {
      _dirty = true;
      _connected = false;
      _error = null;
    });
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on ApiException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Exception {
      if (mounted) setState(() => _error = '暂时无法保存设置，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect(ModelProvider provider) => _run(() async {
    FocusScope.of(context).unfocus();
    await _store.connect(
      provider,
      apiKey: _keyCtrl.text,
      baseUrl: _urlCtrl.text,
      manualModel: _manualModelCtrl.text.trim().isEmpty
          ? null
          : _manualModelCtrl.text,
    );
    if (!mounted) return;
    setState(() {
      _keyCtrl.clear();
      _manualModelCtrl.clear();
      _urlCtrl.text = _store.profileFor(provider).baseUrl;
      _dirty = false;
      _connected = true;
    });
  });

  Future<void> _activate(ModelProvider provider) => _run(() async {
    await _store.selectProvider(provider);
    await widget.config.setCloudEnabled(true);
    if (mounted) setState(() => _editing = null);
  });

  Future<void> _pickModel(ModelProvider provider, ModelScene scene) async {
    final profile = _store.profileFor(provider);
    final isSummary = scene == ModelScene.summary;
    final selected = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => _ProviderModelPicker(
        models: profile.models,
        selected: isSummary
            ? profile.summaryModel
            : profile.sceneModels[scene] ?? '',
        label: scene.label,
        emptyOptionLabel: isSummary ? null : '跟随总结模型',
      ),
    );
    if (!mounted || selected == null) return;
    await _run(() async {
      final latest = _store.profileFor(provider);
      if (isSummary) {
        await _store.saveProfile(
          provider,
          latest.copyWith(summaryModel: selected),
        );
      } else {
        final overrides = Map<ModelScene, String>.of(latest.sceneModels);
        if (selected.isEmpty) {
          overrides.remove(scene);
        } else {
          overrides[scene] = selected;
        }
        await _store.saveProfile(
          provider,
          latest.copyWith(sceneModels: overrides),
        );
      }
    });
  }

  String _wainaoRowSubtitle() {
    final gw = widget.modelGateway;
    final wainaoProfile = _store.profileFor(ModelProvider.wainao);
    final override = wainaoProfile.summaryModel.trim();
    if (override.isNotEmpty) {
      return '默认模型：$override（自定义）';
    }
    if (gw == null) {
      final fallback = widget.config.cloudModel.trim();
      return fallback.isNotEmpty
          ? '后端默认：$fallback（按场景自动选择）'
          : '按场景自动选择后端默认模型';
    }
    if (!gw.hasSession) {
      return '需先登录外脑账号，登录后自动使用后端默认模型';
    }
    final defaultModel = gw.officialDefaultModelFor(ModelScene.summary).trim();
    if (defaultModel.isNotEmpty) {
      return '后端默认：$defaultModel（点击查看或自定义）';
    }
    final err = gw.catalogError?.trim() ?? '';
    if (err.isNotEmpty) {
      return '模型目录待刷新（点击查看与重试）';
    }
    return '点击查看网关与后端默认模型';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return ListenableBuilder(
      listenable: Listenable.merge([
        _store,
        widget.config,
        if (widget.modelGateway != null) widget.modelGateway!.catalogListenable,
        if (widget.authService != null) widget.authService!,
      ]),
      builder: (context, _) {
        final active = widget.config.cloudEnabled
            ? _store.activeProvider
            : null;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const _SubSectionLabel('模型服务'),
            const SizedBox(height: 8),
            Material(
              color: c.card,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(color: c.sep),
              ),
              clipBehavior: Clip.antiAlias,
              child: Column(
                children: [
                  for (final provider in ModelProvider.values) ...[
                    if (provider != ModelProvider.wainao)
                      Divider(height: 1, color: c.sep),
                    ListTile(
                      key: Key('cloud-provider-${provider.name}'),
                      title: Text(provider.label),
                      subtitle: provider == ModelProvider.wainao
                          ? Text(
                              _wainaoRowSubtitle(),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            )
                          : null,
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (active == provider) ...[
                            Icon(Icons.check_circle, color: c.ok, size: 20),
                            const SizedBox(width: 6),
                          ],
                          Icon(
                            provider == _editing
                                ? Icons.expand_less
                                : Icons.chevron_right,
                            color: c.ax,
                          ),
                        ],
                      ),
                      onTap: _busy ? null : () => _openProvider(provider),
                    ),
                    if (_editing == provider)
                      provider == ModelProvider.wainao
                          ? _wainaoForm(context, active == provider)
                          : _providerForm(context, provider, active == provider),
                  ],
                ],
              ),
            ),
            if (_editing == null && _error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: TextStyle(color: c.danger)),
              ),
          ],
        );
      },
    );
  }

  Widget _wainaoForm(BuildContext context, bool active) {
    final c = context.rc;
    final gw = widget.modelGateway;
    final profile = _store.profileFor(ModelProvider.wainao);
    final cfg = gw?.config ?? ModelGatewayConfig.fromEnvironment();
    final endpoint = cfg.gatewayBaseUrl.isNotEmpty
        ? cfg.gatewayBaseUrl
        : '未配置网关地址';
    final signedIn = gw != null
        ? gw.hasSession
        : (widget.authService?.isSignedIn ?? false);
    final candidates = _wainaoCandidateModels(profile);
    final defaultSummary = gw != null
        ? gw.officialDefaultModelFor(ModelScene.summary).trim()
        : widget.config.cloudModel.trim();
    final summaryOverride = profile.summaryModel.trim();
    final catalogErr = gw?.catalogError?.trim() ?? '';
    final appStore = StoreScope.maybeOf(context);

    String sceneSubtitle(ModelScene scene) {
      final override = profile.sceneModels[scene]?.trim() ?? '';
      if (override.isNotEmpty) return override;
      final base = gw != null
          ? gw.officialDefaultModelFor(scene).trim()
          : (summaryOverride.isNotEmpty ? summaryOverride : defaultSummary);
      final effective = summaryOverride.isNotEmpty ? summaryOverride : base;
      return effective.isNotEmpty ? '跟随后端默认（$effective）' : '跟随后端默认';
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: c.bg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.sep),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '外脑默认网关',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: c.sec,
                  ),
                ),
                const SizedBox(height: 3),
                SelectableText(
                  endpoint,
                  key: const Key('cloud-wainao-endpoint'),
                  style: TextStyle(fontSize: 12.5, color: c.label),
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Icon(
                      signedIn ? Icons.verified_user : Icons.lock_outline,
                      size: 15,
                      color: signedIn ? c.ok : c.warn,
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        signedIn ? '外脑账号已登录，默认端点自动鉴权' : '尚未登录外脑账号',
                        key: const Key('cloud-wainao-auth-status'),
                        style: TextStyle(
                          fontSize: 12.5,
                          color: signedIn ? c.okInk : c.warn,
                        ),
                      ),
                    ),
                    if (!signedIn && appStore != null)
                      TextButton(
                        key: const Key('cloud-wainao-login'),
                        onPressed: () => appStore.openSettingSub('login'),
                        child: const Text('前往登录'),
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: Text(
                  candidates.isNotEmpty
                      ? '已就绪 ${candidates.length} 个后端模型'
                      : (catalogErr.isNotEmpty
                            ? '模型目录：$catalogErr'
                            : (signedIn ? '尚未获取到模型目录，可点击刷新' : '登录后自动拉取可用模型')),
                  key: const Key('cloud-wainao-catalog-status'),
                  style: TextStyle(
                    fontSize: 12.5,
                    color: catalogErr.isNotEmpty && candidates.isEmpty
                        ? c.danger
                        : c.sec,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: const Key('cloud-wainao-refresh'),
                onPressed: _busy || gw == null
                    ? null
                    : () => unawaited(_refreshWainaoCatalog()),
                child: Text(_busy ? '刷新中…' : '刷新模型列表'),
              ),
            ],
          ),
          if (_error != null || (_connected && catalogErr.isEmpty))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _error ?? '外脑模型目录已更新',
                key: const Key('cloud-provider-feedback'),
                style: TextStyle(color: _error == null ? c.okInk : c.danger),
              ),
            ),
          const SizedBox(height: 4),
          ListTile(
            contentPadding: EdgeInsets.zero,
            key: const Key('cloud-wainao-summary'),
            title: const Text('默认模型（总结 / 对话）'),
            subtitle: Text(
              summaryOverride.isNotEmpty
                  ? summaryOverride
                  : (defaultSummary.isNotEmpty
                        ? '跟随后端默认（$defaultSummary）'
                        : '跟随后端默认'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: _busy ? null : () => unawaited(_pickWainaoModel(ModelScene.summary)),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('cloud-wainao-advanced'),
              onPressed: _busy
                  ? null
                  : () => setState(() => _advanced = !_advanced),
              child: Text(_advanced ? '收起分场景模型设置' : '按场景自定义模型（可选）'),
            ),
          ),
          if (_advanced)
            for (final scene in ModelScene.values.where(
              (scene) => scene != ModelScene.summary,
            ))
              ListTile(
                contentPadding: EdgeInsets.zero,
                key: Key('cloud-wainao-scene-${scene.name}'),
                title: Text(scene.label),
                subtitle: Text(
                  sceneSubtitle(scene),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: _busy ? null : () => unawaited(_pickWainaoModel(scene)),
              ),
          if (!active) ...[
            const SizedBox(height: 6),
            FilledButton(
              key: const Key('cloud-wainao-activate'),
              onPressed: _busy
                  ? null
                  : () => unawaited(_activate(ModelProvider.wainao)),
              child: const Text('使用外脑服务'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _providerForm(
    BuildContext context,
    ModelProvider provider,
    bool active,
  ) {
    final c = context.rc;
    final profile = _store.profileFor(provider);
    final custom = provider == ModelProvider.custom;
    final hasCatalog = profile.models.isNotEmpty;
    final selectedModel = profile.summaryModel;
    final canActivate =
        !_dirty &&
        hasCatalog &&
        selectedModel.isNotEmpty &&
        profile.models.contains(selectedModel);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (custom) _addressField(provider),
          if (custom) const SizedBox(height: 10),
          TextField(
            key: const Key('cloud-provider-key'),
            controller: _keyCtrl,
            enabled: !_busy,
            onChanged: _markDirty,
            onSubmitted: (_) => unawaited(_connect(provider)),
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: custom ? 'API Key（可选）' : 'API Key',
              hintText: hasCatalog && !custom ? '留空沿用已保存密钥' : null,
              isDense: true,
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              TextButton(
                key: const Key('cloud-provider-advanced'),
                onPressed: _busy
                    ? null
                    : () => setState(() => _advanced = !_advanced),
                child: Text(_advanced ? '收起高级设置' : '高级设置'),
              ),
              OutlinedButton(
                key: const Key('cloud-provider-connect'),
                onPressed: _busy ? null : () => unawaited(_connect(provider)),
                child: Text(_busy ? '处理中…' : '连接并获取模型'),
              ),
            ],
          ),
          if (_advanced) ...[
            const SizedBox(height: 8),
            if (!custom) _addressField(provider),
            if (!custom) const SizedBox(height: 10),
            TextField(
              key: const Key('cloud-provider-manual-model'),
              controller: _manualModelCtrl,
              enabled: !_busy,
              onChanged: _markDirty,
              onSubmitted: (_) => unawaited(_connect(provider)),
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: '手动填写模型 ID（可选）',
                isDense: true,
                border: OutlineInputBorder(),
              ),
            ),
          ],
          if (_error != null || _connected)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                _error ?? '连接正常',
                key: const Key('cloud-provider-feedback'),
                style: TextStyle(color: _error == null ? c.okInk : c.danger),
              ),
            ),
          if (!_dirty && hasCatalog) ...[
            const SizedBox(height: 8),
            ListTile(
              contentPadding: EdgeInsets.zero,
              key: const Key('cloud-provider-summary'),
              title: const Text('总结模型'),
              subtitle: Text(
                selectedModel.isEmpty ? '请选择' : selectedModel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _busy
                  ? null
                  : () => _pickModel(provider, ModelScene.summary),
            ),
            if (_advanced)
              for (final scene in ModelScene.values.where(
                (scene) => scene != ModelScene.summary,
              ))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  key: Key('cloud-provider-scene-${scene.name}'),
                  title: Text(scene.label),
                  subtitle: Text(
                    profile.sceneModels[scene] ??
                        (selectedModel.isNotEmpty
                            ? '跟随总结模型（$selectedModel）'
                            : '跟随总结模型'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _busy ? null : () => _pickModel(provider, scene),
                ),
            if (!active)
              FilledButton(
                key: const Key('cloud-provider-activate'),
                onPressed: _busy || !canActivate
                    ? null
                    : () => unawaited(_activate(provider)),
                child: const Text('使用此服务'),
              ),
          ],
        ],
      ),
    );
  }

  Widget _addressField(ModelProvider provider) => TextField(
    key: const Key('cloud-provider-url'),
    controller: _urlCtrl,
    enabled: !_busy,
    onChanged: _markDirty,
    onSubmitted: (_) => unawaited(_connect(provider)),
    keyboardType: TextInputType.url,
    autocorrect: false,
    enableSuggestions: false,
    decoration: InputDecoration(
      labelText: 'API 地址',
      hintText: provider == ModelProvider.custom
          ? 'https://api.example.com/v1'
          : provider.defaultBaseUrl,
      isDense: true,
      border: const OutlineInputBorder(),
    ),
  );
}

class _ProviderModelPicker extends StatefulWidget {
  const _ProviderModelPicker({
    required this.models,
    required this.selected,
    required this.label,
    this.emptyOptionLabel,
  });

  final List<String> models;
  final String selected;
  final String label;
  final String? emptyOptionLabel;

  @override
  State<_ProviderModelPicker> createState() => _ProviderModelPickerState();
}

class _ProviderModelPickerState extends State<_ProviderModelPicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final emptyLabel = widget.emptyOptionLabel;
    final options = [
      if (emptyLabel != null && _query.isEmpty) '',
      ...widget.models.where((model) => model.toLowerCase().contains(_query)),
    ];
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.6,
          child: Column(
            children: [
              ListTile(
                title: Text(widget.label),
                trailing: IconButton(
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  decoration: const InputDecoration(
                    hintText: '搜索模型',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (value) =>
                      setState(() => _query = value.trim().toLowerCase()),
                ),
              ),
              Expanded(
                child: options.isEmpty
                    ? Center(
                        child: Text(
                          widget.models.isEmpty ? '暂未发现可用模型，请先刷新或登录' : '没有匹配的模型',
                        ),
                      )
                    : ListView.builder(
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.onDrag,
                        itemCount: options.length,
                        itemBuilder: (_, i) {
                          final model = options[i];
                          return ListTile(
                            title: Text(model.isEmpty ? (emptyLabel ?? '') : model),
                            trailing: model == widget.selected
                                ? Icon(Icons.check, color: c.ok)
                                : null,
                            onTap: () => Navigator.of(context).pop(model),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── 3) Agent 预设风格与提示词 ─────────────────────────────────

class _AgentPromptsBody extends StatefulWidget {
  const _AgentPromptsBody({required this.config});

  final AgentConfigStore config;

  @override
  State<_AgentPromptsBody> createState() => _AgentPromptsBodyState();
}

class _AgentPromptsBodyState extends State<_AgentPromptsBody> {
  String _tab = 'summary'; // 'summary' | 'polish'
  late final TextEditingController _ctrl = TextEditingController(
    text: widget.config.promptFor(_tab),
  );
  late final TextEditingController _agentPromptCtrl = TextEditingController(
    text: widget.config.agentPrompt,
  );
  bool _savedToast = false;
  bool _agentSavedToast = false;

  @override
  void dispose() {
    _ctrl.dispose();
    _agentPromptCtrl.dispose();
    super.dispose();
  }

  void _switchTab(String next) {
    setState(() {
      _tab = next;
      _savedToast = false;
      _ctrl.text = widget.config.promptFor(next);
    });
  }

  Future<void> _pickPreset(String id) async {
    await widget.config.selectPreset(id);
    if (!mounted) return;
    setState(() {
      _savedToast = false;
      _ctrl.text = widget.config.promptFor(_tab);
    });
  }

  Future<void> _saveCurrent() async {
    await widget.config.savePrompt(_tab, _ctrl.text);
    if (!mounted) return;
    setState(() => _savedToast = true);
  }

  Future<void> _resetCurrent() async {
    await widget.config.resetPromptsToActivePreset();
    if (!mounted) return;
    setState(() {
      _savedToast = false;
      _ctrl.text = widget.config.promptFor(_tab);
    });
  }

  Future<String?> _askPresetName({
    required String title,
    String initial = '',
    String confirmLabel = '确定',
  }) async {
    final textCtrl = TextEditingController(text: initial);
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          key: const Key('preset-name-input'),
          controller: textCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '例如：产品评审 / 客户回访',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('preset-name-confirm'),
            onPressed: () => Navigator.of(ctx).pop(textCtrl.text.trim()),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    textCtrl.dispose();
    if (result == null || result.isEmpty) return null;
    return result;
  }

  Future<void> _addPreset() async {
    // 先把当前编辑框内容写入内存，再另存
    await widget.config.savePrompt(_tab, _ctrl.text);
    final name = await _askPresetName(
      title: '新增预设风格',
      confirmLabel: '新增',
    );
    if (name == null || !mounted) return;
    await widget.config.addUserPreset(label: name);
    if (!mounted) return;
    setState(() {
      _savedToast = true;
      _ctrl.text = widget.config.promptFor(_tab);
    });
  }

  Future<void> _renameSelectedPreset() async {
    final id = widget.config.presetId;
    final cur = widget.config.presetById(id);
    if (cur == null || cur.builtin) return;
    final name = await _askPresetName(
      title: '修改预设名称',
      initial: cur.label,
      confirmLabel: '保存',
    );
    if (name == null || !mounted) return;
    await widget.config.renameUserPreset(id, name);
    if (!mounted) return;
    setState(() => _savedToast = true);
  }

  Future<void> _deleteSelectedPreset() async {
    final id = widget.config.presetId;
    final cur = widget.config.presetById(id);
    if (cur == null || cur.builtin) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除该预设？'),
        content: Text('将删除「${cur.label}」，提示词不会再出现在预设列表中。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('preset-delete-confirm'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await widget.config.deleteUserPreset(id);
    if (!mounted) return;
    setState(() {
      _savedToast = false;
      _ctrl.text = widget.config.promptFor(_tab);
    });
  }

  Future<void> _saveAsNamedPreset() async {
    await widget.config.savePrompt(_tab, _ctrl.text);
    final active = widget.config.presetById(widget.config.presetId);
    if (active != null && !active.builtin) {
      await widget.config.saveCurrentAsPreset();
      if (!mounted) return;
      setState(() => _savedToast = true);
      return;
    }
    final name = await _askPresetName(
      title: '另存为新预设',
      initial: active == null ? '自定义风格' : '${active.label} 改',
      confirmLabel: '另存',
    );
    if (name == null || !mounted) return;
    await widget.config.saveCurrentAsPreset(newLabel: name);
    if (!mounted) return;
    setState(() {
      _savedToast = true;
      _ctrl.text = widget.config.promptFor(_tab);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return ListenableBuilder(
      listenable: widget.config,
      builder: (context, _) {
        final selected = widget.config.presetById(widget.config.presetId);
        final isUser = selected != null && !selected.builtin;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '预设风格可新增与修改：选中后编辑下方提示词并保存；内置风格改动可另存为你的命名预设。总结生成提示词已实时接入生成链路。',
              style: TextStyle(fontSize: 12.5, height: 1.55, color: c.sec),
            ),
            const SizedBox(height: 16),
            const _SubSectionLabel('预设风格'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final p in widget.config.allPresets)
                  _presetPill(context, p.id, p.label),
                if (widget.config.presetId == 'custom')
                  _presetPill(context, 'custom', '自定义', interactive: false),
                OutlinedButton(
                  key: const Key('preset-add-btn'),
                  onPressed: _addPreset,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: c.label,
                    side: BorderSide(color: c.sep),
                    shape: const StadiumBorder(),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('+ 新增'),
                ),
              ],
            ),
            if (isUser) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton(
                    key: const Key('preset-rename-btn'),
                    onPressed: _renameSelectedPreset,
                    style: _rcMiniChipBtnStyle(c),
                    child: const Text('修改名称'),
                  ),
                  OutlinedButton(
                    key: const Key('preset-delete-btn'),
                    onPressed: _deleteSelectedPreset,
                    style: _rcMiniChipBtnStyle(c, foreground: c.danger),
                    child: const Text('删除预设'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 18),
            const _SubSectionLabel('分环节系统提示词（System Prompt）'),
            const SizedBox(height: 8),
            Row(
              children: [
                _stageTab(context, 'summary', '总结生成'),
                const SizedBox(width: 8),
                _stageTab(context, 'polish', '口语清洗与分段'),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              padding: const EdgeInsets.all(12),
              child: TextField(
                key: const Key('prompt-editor'),
                controller: _ctrl,
                minLines: 5,
                maxLines: 9,
                style: TextStyle(fontSize: 13.5, height: 1.55, color: c.label),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: '输入该环节的整理提示词…',
                  hintStyle: TextStyle(color: c.ax, fontSize: 13),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _tab == 'summary'
                  ? '注：JSON 结构化字段契约由客户端自动追加在末尾，无需手动编写 JSON 格式说明。'
                  : '注：口语清洗提示词已接入本机清洗管线，保存后立即生效。',
              style: TextStyle(fontSize: 11.5, color: c.sec),
            ),
            if (_savedToast) ...[
              const SizedBox(height: 6),
              Text(
                '提示词已保存并立即生效',
                key: const Key('prompt-saved-hint'),
                style: TextStyle(fontSize: 12, color: c.okInk),
              ),
            ],
            const SizedBox(height: 14),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('prompt-reset'),
                    onPressed: _resetCurrent,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: c.ink,
                      side: BorderSide(color: c.ax),
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(vertical: 11),
                    ),
                    child: const Text('恢复预设默认'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('prompt-save'),
                    onPressed: _saveCurrent,
                    style: FilledButton.styleFrom(
                      backgroundColor: c.label,
                      foregroundColor: c.onLabel,
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(vertical: 11),
                    ),
                    child: const Text('保存提示词'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            OutlinedButton(
              key: const Key('preset-save-as-btn'),
              onPressed: _saveAsNamedPreset,
              style: OutlinedButton.styleFrom(
                foregroundColor: c.label,
                side: BorderSide(color: c.sep),
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(vertical: 11),
              ),
              child: Text(isUser ? '写回当前预设' : '另存为新预设'),
            ),
            const SizedBox(height: 22),
            const _SubSectionLabel('OS1 对话助手提示词'),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              padding: const EdgeInsets.all(12),
              child: TextField(
                key: const Key('agent-prompt-editor'),
                controller: _agentPromptCtrl,
                minLines: 4,
                maxLines: 7,
                style: TextStyle(fontSize: 13.5, height: 1.55, color: c.label),
                decoration: InputDecoration(
                  isDense: true,
                  border: InputBorder.none,
                  hintText: '输入 OS1 语音与轻聊对话的性格、语气和约束…',
                  hintStyle: TextStyle(color: c.ax, fontSize: 13),
                ),
              ),
            ),
            if (_agentSavedToast) ...[
              const SizedBox(height: 6),
              Text(
                'OS1 助手提示词已保存并生效',
                key: const Key('agent-prompt-saved-hint'),
                style: TextStyle(fontSize: 12, color: c.okInk),
              ),
            ],
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('agent-prompt-reset'),
                    onPressed: () async {
                      await widget.config.resetAgentPrompt();
                      if (!mounted) return;
                      setState(() {
                        _agentPromptCtrl.text = widget.config.agentPrompt;
                        _agentSavedToast = false;
                      });
                    },
                    style: OutlinedButton.styleFrom(
                      foregroundColor: c.ink,
                      side: BorderSide(color: c.ax),
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    child: const Text('恢复助手默认'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('agent-prompt-save'),
                    onPressed: () async {
                      await widget.config.setAgentPrompt(_agentPromptCtrl.text);
                      if (!mounted) return;
                      setState(() {
                        _agentPromptCtrl.text = widget.config.agentPrompt;
                        _agentSavedToast = true;
                      });
                    },
                    style: FilledButton.styleFrom(
                      backgroundColor: c.label,
                      foregroundColor: c.onLabel,
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(vertical: 10),
                    ),
                    child: const Text('保存助手提示词'),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _presetPill(
    BuildContext context,
    String id,
    String label, {
    bool interactive = true,
  }) {
    final c = context.rc;
    final active = widget.config.presetId == id;
    return OutlinedButton(
      key: Key('preset-$id'),
      onPressed: interactive ? () => _pickPreset(id) : null,
      style: OutlinedButton.styleFrom(
        backgroundColor: active ? c.label : c.card,
        foregroundColor: active ? c.onLabel : c.ink,
        disabledBackgroundColor: c.label,
        disabledForegroundColor: c.onLabel,
        side: BorderSide(color: active ? c.label : c.sep),
        shape: const StadiumBorder(),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
      child: Text(label),
    );
  }

  Widget _stageTab(BuildContext context, String id, String label) {
    final c = context.rc;
    final active = _tab == id;
    return Expanded(
      child: OutlinedButton(
        key: Key('ptab-$id'),
        onPressed: () => _switchTab(id),
        style: OutlinedButton.styleFrom(
          backgroundColor: active
              ? (c.isDark ? const Color(0xFF28282D) : const Color(0xFFEAEAE4))
              : c.card,
          foregroundColor: active ? c.label : c.sec,
          side: BorderSide(color: active ? c.label : c.sep),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          textStyle: TextStyle(
            fontSize: 12,
            fontWeight: active ? FontWeight.w700 : FontWeight.w500,
          ),
        ),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }
}

// ── 4) 扩展能力（Skills · Tools · MCP）────────────────────────

class _AgentExtensionsBody extends StatefulWidget {
  const _AgentExtensionsBody({required this.config});

  final AgentConfigStore config;

  @override
  State<_AgentExtensionsBody> createState() => _AgentExtensionsBodyState();
}

class _AgentExtensionsBodyState extends State<_AgentExtensionsBody> {
  late final TextEditingController _searchUrlCtrl = TextEditingController(
    text: widget.config.customSearchApiUrl,
  );
  late final TextEditingController _searchKeyCtrl = TextEditingController(
    text: widget.config.customSearchApiKey,
  );
  bool _searchSaved = false;

  AgentConfigStore get config => widget.config;

  @override
  void dispose() {
    _searchUrlCtrl.dispose();
    _searchKeyCtrl.dispose();
    super.dispose();
  }

  Future<void> _showAddMcpDialog(BuildContext context) async {
    final result = await showDialog<({String name, String endpoint})>(
      context: context,
      builder: (_) => const _AddMcpDialog(),
    );
    if (result != null) {
      await config.addCustomMcp(
        name: result.name,
        endpoint: result.endpoint,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return ListenableBuilder(
      listenable: config,
      builder: (context, _) {
        final skills = config.allExtensions
            .where((e) => e.kind == 'skill')
            .toList();
        final tools = config.allExtensions
            .where((e) => e.kind == 'tool')
            .toList();
        final mcps = config.allExtensions
            .where((e) => e.kind == 'mcp')
            .toList();

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Skills 会自动注入滚动清洗与总结指令；Tools 联动本机相册对齐；下方可添加自定义 HTTPS MCP 服务供 OS1 对话调用。',
              style: TextStyle(fontSize: 12.5, height: 1.55, color: c.sec),
            ),
            const SizedBox(height: 16),
            const _SubSectionLabel('Skills · 整理技能'),
            const SizedBox(height: 8),
            _extGroupCard(context, skills),
            const SizedBox(height: 18),
            const _SubSectionLabel('Tools · 本地工具能力'),
            const SizedBox(height: 8),
            _extGroupCard(context, tools),
            const SizedBox(height: 18),
            Row(
              children: [
                const Expanded(child: _SubSectionLabel('MCP · 外部上下文服务')),
                TextButton.icon(
                  key: const Key('mcp-add-btn'),
                  onPressed: () => _showAddMcpDialog(context),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('添加服务'),
                  style: TextButton.styleFrom(
                    foregroundColor: c.label,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            if (mcps.isEmpty)
              Container(
                decoration: BoxDecoration(
                  color: c.card,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.sep),
                ),
                padding: const EdgeInsets.all(14),
                child: Text(
                  '尚未添加自定义 MCP 服务，点击右上角「添加服务」可接入 HTTPS JSON-RPC 2.0 外部工具供 OS1 对话调用。',
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: c.sec),
                ),
              )
            else
              _extGroupCard(context, mcps),
            const SizedBox(height: 18),
            const _SubSectionLabel('OS1 对话工具权限'),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                children: [
                  _permRow(
                    context,
                    keyName: 'sw-agent-web',
                    title: '联网搜索与网页抓取',
                    subtitle: '默认内置免 Key 双路搜索，可选配自定义搜索 API',
                    value: config.agentWebSearchEnabled,
                    onTap: () => unawaited(
                      config.setAgentWebSearchEnabled(
                        !config.agentWebSearchEnabled,
                      ),
                    ),
                  ),
                  Divider(height: 1, thickness: 1, color: c.sep),
                  _permRow(
                    context,
                    keyName: 'sw-agent-records',
                    title: '历史录音与总结检索',
                    subtitle: '允许在后台索引并查阅历史转写、说话人与总结卡',
                    value: config.agentRecordSearchEnabled,
                    onTap: () => unawaited(
                      config.setAgentRecordSearchEnabled(
                        !config.agentRecordSearchEnabled,
                      ),
                    ),
                  ),
                  Divider(height: 1, thickness: 1, color: c.sep),
                  _permRow(
                    context,
                    keyName: 'sw-agent-health',
                    title: '本机健康与位置查询',
                    subtitle: '仅读取本机已采集样本（受总开关门控，不上传无关数据）',
                    value: config.agentHealthAccessEnabled,
                    onTap: () => unawaited(
                      config.setAgentHealthAccessEnabled(
                        !config.agentHealthAccessEnabled,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '自定义联网搜索接口（可选）',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: c.label,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '留空默认使用内置免 Key 搜索；填 HTTPS 地址后将 POST {query, limit}。',
                    style: TextStyle(fontSize: 12, color: c.sec),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    key: const Key('agent-search-url-input'),
                    controller: _searchUrlCtrl,
                    decoration: const InputDecoration(
                      isDense: true,
                      border: OutlineInputBorder(),
                      hintText: 'https://api.tavily.com/search（留空走内置）',
                    ),
                    style: TextStyle(fontSize: 13, color: c.label),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('agent-search-key-input'),
                    controller: _searchKeyCtrl,
                    obscureText: true,
                    decoration: const InputDecoration(
                      isDense: true,
                      border: OutlineInputBorder(),
                      hintText: 'Bearer API Key（可选）',
                    ),
                    style: TextStyle(fontSize: 13, color: c.label),
                  ),
                  if (_searchSaved) ...[
                    const SizedBox(height: 6),
                    Text(
                      '搜索接口配置已保存',
                      key: const Key('agent-search-saved-hint'),
                      style: TextStyle(fontSize: 12, color: c.okInk),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () async {
                            _searchUrlCtrl.clear();
                            _searchKeyCtrl.clear();
                            await config.setCustomSearchApi(url: '', apiKey: '');
                            if (!mounted) return;
                            setState(() => _searchSaved = false);
                          },
                          style: OutlinedButton.styleFrom(
                            foregroundColor: c.ink,
                            side: BorderSide(color: c.ax),
                            shape: const StadiumBorder(),
                          ),
                          child: const Text('恢复内置'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton(
                          key: const Key('agent-search-save'),
                          onPressed: () async {
                            await config.setCustomSearchApi(
                              url: _searchUrlCtrl.text,
                              apiKey: _searchKeyCtrl.text,
                            );
                            if (!mounted) return;
                            setState(() => _searchSaved = true);
                          },
                          style: FilledButton.styleFrom(
                            backgroundColor: c.label,
                            foregroundColor: Colors.white,
                            shape: const StadiumBorder(),
                          ),
                          child: const Text('保存搜索配置'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _permRow(
    BuildContext context, {
    required String keyName,
    required String title,
    required String subtitle,
    required bool value,
    required VoidCallback onTap,
  }) {
    final c = context.rc;
    return InkWell(
      key: Key(keyName),
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: c.label,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12, height: 1.4, color: c.sec),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            RCSwitch(on: value),
          ],
        ),
      ),
    );
  }

  Widget _extGroupCard(BuildContext context, List<AgentExtensionItem> items) {
    final c = context.rc;
    return Container(
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: c.sep),
            _extRow(context, items[i]),
          ],
        ],
      ),
    );
  }

  Widget _extRow(BuildContext context, AgentExtensionItem item) {
    final c = context.rc;
    final on = config.isExtensionOn(item.id);
    return InkWell(
      key: Key('sw-${item.id}'),
      onTap: () => unawaited(config.toggleExtension(item.id)),
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: c.label,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    item.subtitle,
                    style: TextStyle(fontSize: 12, height: 1.4, color: c.sec),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${item.wiringLabel} · ${item.wiringNote}',
                    key: Key('ext-wiring-${item.id}'),
                    style: TextStyle(fontSize: 11.5, height: 1.4, color: c.sec),
                  ),
                ],
              ),
            ),
            if (item.custom)
              IconButton(
                key: Key('mcp-del-${item.id}'),
                onPressed: () => unawaited(config.removeCustomMcp(item.id)),
                icon: Icon(Icons.delete_outline, size: 18, color: c.sec),
                visualDensity: VisualDensity.compact,
              ),
            const SizedBox(width: 8),
            RCSwitch(on: on),
          ],
        ),
      ),
    );
  }
}

class _AddMcpDialog extends StatefulWidget {
  const _AddMcpDialog();

  @override
  State<_AddMcpDialog> createState() => _AddMcpDialogState();
}

class _AddMcpDialogState extends State<_AddMcpDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('添加 MCP 服务'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            key: const Key('mcp-name-input'),
            controller: _nameCtrl,
            decoration: const InputDecoration(
              labelText: '服务名称',
              hintText: '例如：Notion 团队空间',
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            key: const Key('mcp-url-input'),
            controller: _urlCtrl,
            decoration: const InputDecoration(
              labelText: 'Endpoint / URI',
              hintText: 'https://mcp.example.com/sse',
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const Key('mcp-confirm-add'),
          onPressed: () => Navigator.of(context).pop((
            name: _nameCtrl.text,
            endpoint: _urlCtrl.text,
          )),
          child: const Text('添加'),
        ),
      ],
    );
  }
}

class _SubSectionLabel extends StatelessWidget {
  const _SubSectionLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: context.rc.sec,
      ),
    );
  }
}

// ── 0) 云端账号授权与第三方绑定 ──────────────────────────────

class _LoginAuthBody extends StatefulWidget {
  const _LoginAuthBody({required this.authService, this.device});

  final AuthService? authService;
  final DeviceStore? device;

  @override
  State<_LoginAuthBody> createState() => _LoginAuthBodyState();
}

class _LoginAuthBodyState extends State<_LoginAuthBody> {
  String? _statusMsg;
  bool _signingOut = false;

  Future<void> _handleSignOut(BuildContext context) async {
    final auth = widget.authService;
    if (auth == null || _signingOut) return;

    final device = widget.device;
    final appStore = StoreScope.maybeOf(context);
    final phoneRec = device?.isPhoneRecording ?? false;
    final hwRec = (device?.isConnected ?? false) && (device?.isRecording ?? false);

    if (!phoneRec && !hwRec) {
      auth.signOut();
      return;
    }

    final c = context.rc;
    final recDesc = phoneRec && hwRec
        ? '当前正在进行本机与硬件录音，退出登录将自动关闭录音并保存当前片段，避免不同账号间的数据归属混淆。'
        : phoneRec
            ? '当前正在进行本机录音，退出登录将自动关闭录音并保存当前片段，避免不同账号间的数据归属混淆。'
            : '当前录音卡正在录音，退出登录将自动关闭录音并保存当前片段，避免不同账号间的数据归属混淆。';

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('signout-recording-confirm-dialog'),
        title: const Text('退出登录并关闭录音？'),
        content: Text(recDesc),
        actions: <Widget>[
          TextButton(
            key: const Key('signout-recording-cancel'),
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('signout-recording-confirm'),
            style: FilledButton.styleFrom(
              backgroundColor: c.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('关闭录音并退出'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _signingOut = true);
    try {
      await device?.stopAllRecordingsForSignOut();
      // 让 PhoneMicRecorder 广播流在同一登录态微任务中把尾片投递给 AppShell._phoneSliceSub
      await Future<void>.value();
      await Future<void>.value();
      if (appStore != null) {
        await appStore
            .finishLiveRecording()
            .timeout(const Duration(seconds: 5), onTimeout: () => 0);
      }
      auth.signOut();
    } finally {
      if (mounted) {
        setState(() => _signingOut = false);
      }
    }
  }

  Future<void> _triggerOAuth({String? provider}) async {
    final auth = widget.authService;
    if (auth == null) {
      setState(() => _statusMsg = '当前页面未连接鉴权服务');
      return;
    }
    final validLoginType =
        (provider != null && OAuthConfig.supportedLoginTypes.contains(provider))
            ? provider
            : null;
    final err = (provider == 'wechat' && auth.shouldShowWechatSignIn)
        ? await auth.signInWithWechat()
        : await auth.signInWithOAuth(loginType: validLoginType);
    if (!mounted) return;
    setState(() {
      _statusMsg = err ?? (auth.isSignedIn ? '外脑账号已授权' : '已取消授权');
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final auth = widget.authService;

    Widget buildBody() {
      final signedIn = auth?.isSignedIn ?? false;
      final session = auth?.session;
      final bindingRows = <Widget>[
        if (auth == null || auth.shouldShowWechatSignIn)
          _providerRow(
            context,
            keyName: 'auth-bind-wechat',
            title: '微信绑定',
            subtitle: '通过外脑鉴权关联微信身份',
            onTap: () => unawaited(_triggerOAuth(provider: 'wechat')),
          ),
        if (auth == null || auth.isAppleSignInEnabled)
          _providerRow(
            context,
            keyName: 'auth-bind-apple',
            title: 'Apple 绑定',
            subtitle: '通过外脑认证关联 Apple ID',
            onTap: () => unawaited(_triggerOAuth(provider: 'apple')),
          ),
        if (auth == null || auth.isGoogleSignInEnabled)
          _providerRow(
            context,
            keyName: 'auth-bind-google',
            title: 'Google 绑定',
            subtitle: '关联 Google 账号用于跨端会话',
            onTap: () => unawaited(_triggerOAuth(provider: 'google')),
          ),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '统一由外脑（Wainao）账号鉴权；第三方登录方式绑定均基于外脑账号体系完成授权。',
            style: TextStyle(fontSize: 12.5, height: 1.5, color: c.sec),
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.sep),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: signedIn ? c.ok : c.ax,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        signedIn
                            ? (session?.account ?? '外脑账号已授权')
                            : '未授权外脑账号',
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: c.label,
                        ),
                      ),
                    ),
                    if (signedIn)
                      TextButton(
                        key: const Key('auth-signout-btn'),
                        onPressed: _signingOut
                            ? null
                            : () => unawaited(_handleSignOut(context)),
                        style: TextButton.styleFrom(
                          foregroundColor: c.danger,
                          minimumSize: Size.zero,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                        ),
                        child: Text(_signingOut ? '正在关闭录音…' : '退出登录'),
                      )
                    else
                      FilledButton(
                        key: const Key('auth-wainao-login-btn'),
                        onPressed: auth?.isBusy == true
                            ? null
                            : () => unawaited(_triggerOAuth()),
                        style: FilledButton.styleFrom(
                          backgroundColor: c.label,
                          foregroundColor: Colors.white,
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 8,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: Text(
                          auth?.isBusy == true ? '授权中…' : '外脑授权登录',
                          style: const TextStyle(fontSize: 12.5),
                        ),
                      ),
                  ],
                ),
                if (session?.email != null && session!.email!.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    session.email!,
                    style: TextStyle(fontSize: 12, color: c.sec),
                  ),
                ],
                if (_statusMsg != null || auth?.lastError != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    auth?.lastError ?? _statusMsg ?? '',
                    key: const Key('auth-status-msg'),
                    style: TextStyle(fontSize: 12, color: c.sec),
                  ),
                ],
              ],
            ),
          ),
          if (bindingRows.isNotEmpty) ...[
            const SizedBox(height: 18),
            const _SubSectionLabel('第三方账号绑定'),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                children: [
                  for (var i = 0; i < bindingRows.length; i++) ...[
                    if (i > 0) Divider(height: 1, thickness: 1, color: c.sep),
                    bindingRows[i],
                  ],
                ],
              ),
            ),
          ],
        ],
      );
    }

    if (auth == null) return buildBody();
    return ListenableBuilder(
      listenable: auth,
      builder: (context, _) => buildBody(),
    );
  }

  Widget _providerRow(
    BuildContext context, {
    required String keyName,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    final c = context.rc;
    return InkWell(
      key: Key(keyName),
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: c.label,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12, color: c.sec),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, size: 18, color: c.ax),
          ],
        ),
      ),
    );
  }
}

// ── 5) 声纹识别说明与 5 常用槽位 / 人物库管理 ─────────────────

class _VoiceprintBody extends StatefulWidget {
  const _VoiceprintBody({required this.controller});

  final ModelManagerController? controller;

  @override
  State<_VoiceprintBody> createState() => _VoiceprintBodyState();
}

class _VoiceprintBodyState extends State<_VoiceprintBody> {
  VoiceprintLibraryStore? _fallbackStore;
  String? _recordingTargetKey;
  String? _vpHint;
  bool _vpError = false;
  String? _playingSampleId;
  AudioPlayer? _samplePlayer;

  @override
  void initState() {
    super.initState();
    final ctrl = widget.controller;
    if (ctrl != null && !ctrl.hasStatuses) {
      unawaited(ctrl.refresh());
    }
  }

  @override
  void dispose() {
    unawaited(_samplePlayer?.dispose() ?? Future<void>.value());
    _fallbackStore?.dispose();
    super.dispose();
  }

  VoiceprintLibraryStore _resolveStore(BuildContext context) {
    final scoped = StoreScope.maybeOf(context)?.voiceprintStore;
    if (scoped != null) return scoped;
    return _fallbackStore ??= VoiceprintLibraryStore();
  }

  Future<void> _recordVoiceSample(
    VoiceprintLibraryStore vpStore, {
    required String targetKey,
    required String targetName,
    required bool isSelf,
    int? slot,
  }) async {
    if (_recordingTargetKey != null) return;
    setState(() {
      _recordingTargetKey = targetKey;
      _vpHint = null;
      _vpError = false;
    });

    final countdown = ValueNotifier<int>(3);
    final dialogOpen = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => PopScope(
        canPop: false,
        child: AlertDialog(
          key: const Key('vp-record-countdown-dialog'),
          content: ValueListenableBuilder<int>(
            valueListenable: countdown,
            builder: (_, remain, _) {
              final label = remain > 0 ? '$remain' : '处理中…';
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    remain > 0 ? '正在录音' : '正在提取声纹',
                    style: const TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '请对着麦克风清晰朗读一句话',
                    style: TextStyle(fontSize: 12.5, color: context.rc.sec),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    key: const Key('vp-record-countdown-num'),
                    label,
                    style: TextStyle(
                      fontSize: remain > 0 ? 48 : 22,
                      fontWeight: FontWeight.w800,
                      color: context.rc.label,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );

    try {
      final driver = VoiceSampleCaptureDriver(
        installer: widget.controller?.installer,
        onTick: (remain) {
          countdown.value = remain;
        },
      );
      final res = await driver.captureAndEmbed(
        targetName: targetName,
        deviceLabel: '本机麦克风',
        sceneLabel: isSelf ? '单独录音' : '补充录音',
      );
      if (!mounted) return;
      if (!res.ok || res.embedding.isEmpty) {
        setState(() {
          _vpError = true;
          _vpHint = res.error ?? '采集声纹样本失败，请确认麦克风权限与声纹模型状态';
        });
        return;
      }
      if (isSelf) {
        vpStore.recordSelfSample(
          embedding: res.embedding,
          deviceLabel: '本机麦克风',
          sceneLabel: '单独录音',
          audioPath: res.audioPath,
        );
      } else {
        vpStore.upsertPersonAndSample(
          name: targetName,
          embedding: res.embedding,
          deviceLabel: '本机麦克风',
          sceneLabel: '补充录音',
          audioPath: res.audioPath,
          explicitSlot: slot,
        );
      }
      setState(() {
        _vpError = false;
        _vpHint = '已为「$targetName」录入 1 组声纹样本';
      });
    } finally {
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
      await dialogOpen;
      countdown.dispose();
      if (mounted) {
        setState(() => _recordingTargetKey = null);
      }
    }
  }

  Future<void> _playSample(VoiceSampleRecord sample) async {
    final path = sample.audioPath;
    if (path == null || path.isEmpty) {
      setState(() {
        _vpError = true;
        _vpHint = '该样本没有可回放的录音文件（可能是旧版本录入）';
      });
      return;
    }
    final file = File(path);
    if (!file.existsSync()) {
      setState(() {
        _vpError = true;
        _vpHint = '录音文件已丢失，请重新录制样本';
      });
      return;
    }
    try {
      final player = _samplePlayer ??= AudioPlayer();
      if (_playingSampleId == sample.id) {
        await player.stop();
        setState(() => _playingSampleId = null);
        return;
      }
      await player.stop();
      await player.play(DeviceFileSource(path));
      setState(() => _playingSampleId = sample.id);
      player.onPlayerComplete.first.then((_) {
        if (mounted && _playingSampleId == sample.id) {
          setState(() => _playingSampleId = null);
        }
      });
    } on Object catch (e) {
      setState(() {
        _vpError = true;
        _vpHint = '播放失败：$e';
      });
    }
  }

  Future<void> _confirmDeleteSample(
    VoiceprintLibraryStore vpStore, {
    required String personId,
    required VoiceSampleRecord sample,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const Key('vp-sample-delete-confirm'),
        title: const Text('删除声纹样本？'),
        content: Text(
          '将删除「${sample.deviceLabel} · ${sample.sceneLabel}」这条录音与声纹特征，此操作不可恢复。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('vp-sample-delete-confirm-btn'),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (_playingSampleId == sample.id) {
      await _samplePlayer?.stop();
      _playingSampleId = null;
    }
    final removed = vpStore.removeSample(
      personId: personId,
      sampleId: sample.id,
    );
    final path = removed?.audioPath;
    if (path != null && path.isNotEmpty) {
      try {
        final f = File(path);
        if (f.existsSync()) await f.delete();
      } on Object {
        // 文件清理失败不影响库状态
      }
    }
    setState(() {
      _vpError = false;
      _vpHint = '已删除 1 组声纹样本';
    });
  }

  Future<void> _showAddPersonDialog(
    BuildContext context,
    VoiceprintLibraryStore vpStore,
  ) async {
    final textCtrl = TextEditingController();
    final created = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新增人物档案'),
        content: TextField(
          key: const Key('vp-add-person-input'),
          controller: textCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '输入姓名或常用称呼（例如：张总）',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const Key('vp-add-person-confirm-btn'),
            onPressed: () => Navigator.of(ctx).pop(textCtrl.text.trim()),
            child: const Text('添加到人物库'),
          ),
        ],
      ),
    );
    textCtrl.dispose();
    if (!mounted || created == null || created.isEmpty) return;
    vpStore.upsertPersonAndSample(name: created, preferFrequentSlot: false);
    setState(() {
      _vpError = false;
      _vpHint = '已将「$created」加入人物库（默认仅手动选用，不占用常用识别槽位）';
    });
  }

  Widget _buildSampleChips(
    RCColorScheme c,
    VoiceprintLibraryStore vpStore,
    String personId,
    List<VoiceSampleRecord> samples, {
    String emptyLabel = '暂无音频样本，仅名称记录',
  }) {
    if (samples.isEmpty) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: c.bg,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: c.sep),
        ),
        child: Text(emptyLabel, style: TextStyle(fontSize: 11, color: c.sec)),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final s in samples) ...[
          Material(
            color: Colors.transparent,
            child: InkWell(
              key: Key('vp-sample-${s.id}'),
              borderRadius: BorderRadius.circular(999),
              onTap: () => unawaited(_playSample(s)),
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                decoration: BoxDecoration(
                  color: c.card,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: c.sep),
                ),
                child: Row(
                  children: [
                    Icon(
                      _playingSampleId == s.id
                          ? Icons.pause_circle_filled_rounded
                          : Icons.play_circle_fill_rounded,
                      size: 22,
                      color: s.audioPath == null || s.audioPath!.isEmpty
                          ? c.ax
                          : c.label,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${s.deviceLabel} · ${s.sceneLabel}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.ink,
                        ),
                      ),
                    ),
                    IconButton(
                      key: Key('vp-sample-del-${s.id}'),
                      tooltip: '删除样本',
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 36,
                      ),
                      onPressed: () => unawaited(
                        _confirmDeleteSample(
                          vpStore,
                          personId: personId,
                          sample: s,
                        ),
                      ),
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: c.sec,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
      ],
    );
  }

  Widget _buildFrequentSlotCard(
    RCColorScheme c,
    VoiceprintLibraryStore vpStore,
    int slot,
  ) {
    final isSelfSlot = slot == 1;
    final p = isSelfSlot
        ? (vpStore.profileAtSlot(1) ?? vpStore.selfProfile)
        : vpStore.profileAtSlot(slot);

    if (p == null) {
      return Container(
        key: Key('vp-slot-$slot'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: c.bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: c.sep),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '槽位 $slot · 空槽位（可从下方人物库设入）',
                style: TextStyle(fontSize: 12.5, color: c.sec),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: c.sep),
              ),
              child: Text('未占用', style: TextStyle(fontSize: 11, color: c.sec)),
            ),
          ],
        ),
      );
    }

    final targetKey = isSelfSlot ? 'self' : 'slot-$slot';
    final capturingThis = _recordingTargetKey == targetKey;
    final badgeText = isSelfSlot
        ? '本人声纹（${p.samples.length} 组样本）'
        : '自动识别 · 含 ${p.samples.length} 组样本';

    return Container(
      key: Key('vp-slot-$slot'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: isSelfSlot ? c.okInk.withValues(alpha: 0.08) : c.bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isSelfSlot ? c.okInk.withValues(alpha: 0.35) : c.sep,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                isSelfSlot ? '槽位 1 · 本人' : '槽位 $slot',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: isSelfSlot ? c.okInk : c.sec,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  p.name,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: c.card,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: c.sep),
                ),
                child: Text(
                  badgeText,
                  style: TextStyle(
                    fontSize: 11,
                    color: isSelfSlot ? c.okInk : c.sec,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _buildSampleChips(
            c,
            vpStore,
            p.id,
            p.samples,
            emptyLabel: isSelfSlot ? '尚未单独录制我的声音样本，建议点击下方按钮录入' : '暂无音频样本',
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                key: Key(
                  isSelfSlot ? 'vp-record-self-btn' : 'vp-record-slot-$slot',
                ),
                style: _rcMiniChipBtnStyle(c),
                onPressed: _recordingTargetKey != null
                    ? null
                    : () => unawaited(
                        _recordVoiceSample(
                          vpStore,
                          targetKey: targetKey,
                          targetName: p.name,
                          isSelf: isSelfSlot,
                          slot: slot,
                        ),
                      ),
                child: Text(
                  capturingThis
                      ? '录音中…'
                      : (isSelfSlot ? '单独录音增加' : '+ 补充录音样本'),
                ),
              ),
              if (!isSelfSlot)
                OutlinedButton(
                  key: Key('vp-remove-slot-$slot'),
                  style: _rcMiniChipBtnStyle(c),
                  onPressed: () {
                    vpStore.demoteFromFrequentSlot(p.id);
                    setState(() {
                      _vpError = false;
                      _vpHint = '已将「${p.name}」移出常用';
                    });
                  },
                  child: const Text('移出常用'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLibraryPersonCard(
    RCColorScheme c,
    VoiceprintLibraryStore vpStore,
    PersonVoiceProfile p,
    int index,
  ) {
    final targetKey = 'lib-${p.id}';
    final capturingThis = _recordingTargetKey == targetKey;
    final inFrequent = p.isInFrequentSlot;
    return Container(
      key: Key('vp-lib-person-$index'),
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  p.name,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: inFrequent ? c.okInk.withValues(alpha: 0.08) : c.card,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: inFrequent
                        ? c.okInk.withValues(alpha: 0.35)
                        : c.sep,
                  ),
                ),
                child: Text(
                  inFrequent ? '常用自动识别' : '手动选用',
                  style: TextStyle(
                    fontSize: 11,
                    color: inFrequent ? c.okInk : c.sec,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          _buildSampleChips(c, vpStore, p.id, p.samples),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton(
                key: Key('vp-lib-sample-$index'),
                style: _rcMiniChipBtnStyle(c),
                onPressed: _recordingTargetKey != null
                    ? null
                    : () => unawaited(
                        _recordVoiceSample(
                          vpStore,
                          targetKey: targetKey,
                          targetName: p.name,
                          isSelf: false,
                          slot: p.frequentSlot,
                        ),
                      ),
                child: Text(capturingThis ? '录音中…' : '+ 补充录音样本'),
              ),
              OutlinedButton(
                key: Key('vp-lib-toggle-$index'),
                style: _rcMiniChipBtnStyle(c),
                onPressed: () {
                  if (inFrequent) {
                    vpStore.demoteFromFrequentSlot(p.id);
                    setState(() {
                      _vpError = false;
                      _vpHint = '已将「${p.name}」移出常用';
                    });
                  } else {
                    final ok = vpStore.promoteToFrequentSlot(p.id);
                    setState(() {
                      _vpError = !ok;
                      _vpHint = ok
                          ? '已将「${p.name}」设为常用（槽位 ${vpStore.findByName(p.name)?.frequentSlot ?? ''}）'
                          : '常用槽位已满（上限 5 个），请先移出其他人物';
                    });
                  }
                },
                child: Text(
                  inFrequent ? '常用槽位 ${p.frequentSlot}（点击移出）' : '设为常用',
                ),
              ),
              OutlinedButton(
                key: Key('vp-lib-del-$index'),
                style: _rcMiniChipBtnStyle(c, foreground: c.danger),
                onPressed: () {
                  vpStore.deletePerson(p.id);
                  setState(() {
                    _vpError = false;
                    _vpHint = '已移除「${p.name}」';
                  });
                },
                child: const Text('删除'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final ctrl = widget.controller;
    final vpStore = _resolveStore(context);
    final listenable = ctrl == null
        ? vpStore
        : Listenable.merge([ctrl, vpStore]);

    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final installed =
            ctrl?.statusFor(campplusEmbeddingSpec)?.installed ?? false;
        final libPersons = vpStore.allPersons.where((p) => !p.isSelf).toList();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '说话人聚类（推测）',
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w700,
                            color: c.label,
                          ),
                        ),
                      ),
                      Text(
                        installed ? '已就绪' : '待下载',
                        style: TextStyle(
                          fontSize: 12,
                          color: installed ? c.okInk : c.sec,
                        ),
                      ),
                      if (ctrl != null && !installed) ...[
                        const SizedBox(width: 10),
                        OutlinedButton(
                          key: const Key('voiceprint-install-btn'),
                          style: _rcMiniChipBtnStyle(c),
                          onPressed: ctrl.busy || !ctrl.configured
                              ? null
                              : () => unawaited(
                                  ctrl.installSpec(campplusEmbeddingSpec),
                                ),
                          child: Text(
                            ctrl.busy
                                ? '下载中…'
                                : (ctrl.error != null ? '重试' : '下载'),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '本机离线区分不同说话人，声纹仅保存在本机。',
                    style: TextStyle(fontSize: 12.5, height: 1.5, color: c.sec),
                  ),
                  if (ctrl != null && ctrl.busy) ...[
                    const SizedBox(height: 10),
                    LinearProgressIndicator(
                      value: ctrl.progress > 0 ? ctrl.progress : null,
                      minHeight: 4,
                      backgroundColor: c.sep,
                    ),
                    if (ctrl.text.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        ctrl.text,
                        key: const Key('voiceprint-progress-text'),
                        style: TextStyle(fontSize: 12, color: c.sec),
                      ),
                    ],
                  ],
                  if (ctrl != null && !installed && ctrl.error != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      ctrl.error!,
                      key: const Key('voiceprint-error'),
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.4,
                        color: c.danger,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_vpHint != null) ...[
              const SizedBox(height: 10),
              Text(
                _vpHint!,
                key: const Key('vp-hint-text'),
                style: TextStyle(
                  fontSize: 12,
                  color: _vpError ? c.danger : c.okInk,
                ),
              ),
            ],
            const SizedBox(height: 16),
            Container(
              key: const Key('vp-frequent-section'),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '核心关注声纹（5 个置顶槽位）',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: c.label,
                          ),
                        ),
                      ),
                      Text(
                        '槽位 1 固定为本人',
                        style: TextStyle(fontSize: 11.5, color: c.sec),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '全部已入库声纹均会自动识别（跨设备通道自适应）；前 5 槽位仅作界面置顶与语义名录优先参考。',
                    style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
                  ),
                  for (
                    var slot = 1;
                    slot <= VoiceprintLibraryStore.maxFrequentSlots;
                    slot++
                  )
                    _buildFrequentSlotCard(c, vpStore, slot),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Container(
              key: const Key('vp-library-section'),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '全部人物库',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            color: c.label,
                          ),
                        ),
                      ),
                      Text(
                        '共 ${libPersons.length} 人',
                        style: TextStyle(fontSize: 11.5, color: c.sec),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton(
                        key: const Key('vp-add-person-btn'),
                        style: _rcMiniChipBtnStyle(c),
                        onPressed: () =>
                            unawaited(_showAddPersonDialog(context, vpStore)),
                        child: const Text('+ 新增人物'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '所有已命名的说话人都会参与端侧声纹自动匹配与语义校验，多设备样本自动归并到同一人物。',
                    style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
                  ),
                  if (libPersons.isEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Text(
                        '暂无其他人物，可在对话详情点击说话人命名，或点击「+ 新增人物」。',
                        style: TextStyle(fontSize: 12, color: c.sec),
                      ),
                    )
                  else
                    for (var i = 0; i < libPersons.length; i++)
                      _buildLibraryPersonCard(c, vpStore, libPersons[i], i),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

// ── 6) 灵动岛与操作按钮 ───────────────────────────────────────

class _DynamicIslandBody extends StatelessWidget {
  const _DynamicIslandBody({required this.config});

  final AgentConfigStore config;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return ListenableBuilder(
      listenable: config,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.sep),
            ),
            child: InkWell(
              key: const Key('island-enable-switch'),
              borderRadius: BorderRadius.circular(12),
              onTap: () =>
                  unawaited(config.setIslandEnabled(!config.islandEnabled)),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 13,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '开启录音灵动岛与锁屏实况',
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              color: c.label,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '录音期间在灵动岛和锁屏显示录音状态与时长。',
                            style: TextStyle(fontSize: 12, color: c.sec),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    RCSwitch(on: config.islandEnabled),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const _SubSectionLabel('iPhone 操作按钮'),
          const SizedBox(height: 8),
          Container(
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.sep),
            ),
            child: Column(
              children: [
                InkWell(
                  key: const Key('action-btn-mode-record'),
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(12),
                  ),
                  onTap: () => unawaited(
                    config.setIphoneActionButtonBehavior(
                      IphoneActionButtonBehavior.recordToggle,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '切换录音',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: c.label,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '按一次开始或停止硬件 / 本机持续录音',
                                style: TextStyle(fontSize: 12, color: c.sec),
                              ),
                            ],
                          ),
                        ),
                        if (config.iphoneActionButtonBehavior ==
                            IphoneActionButtonBehavior.recordToggle)
                          Icon(Icons.check_rounded, size: 18, color: c.label),
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 0.6, color: c.sep),
                InkWell(
                  key: const Key('action-btn-mode-agent'),
                  borderRadius: const BorderRadius.vertical(
                    bottom: Radius.circular(12),
                  ),
                  onTap: () => unawaited(
                    config.setIphoneActionButtonBehavior(
                      IphoneActionButtonBehavior.agentVoice,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '语音任务（发给 Agent）',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: c.label,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '抓取按压期间的语音转写后发给 Agent 并播报回复（未录音自动开启临时录音）',
                                style: TextStyle(fontSize: 12, color: c.sec),
                              ),
                            ],
                          ),
                        ),
                        if (config.iphoneActionButtonBehavior ==
                            IphoneActionButtonBehavior.agentVoice)
                          Icon(Icons.check_rounded, size: 18, color: c.label),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.sep),
            ),
            child: Text(
              '前往系统「设置 → 操作按钮 → 快捷指令」，选择「录音卡 · 切换录音」（可在上方切换触发录音或发语音任务给 Agent），或直接绑定专用快捷指令「录音卡 · 向 Agent 发送语音任务」。',
              style: TextStyle(fontSize: 12.5, height: 1.55, color: c.sec),
            ),
          ),
        ],
      ),
    );
  }
}

// ── 设计规范统一按钮样式（对齐原型 .btn / .btn.ghost / .mini-chip）──

ButtonStyle _rcPrimaryBtnStyle(RCColorScheme c) => FilledButton.styleFrom(
  backgroundColor: c.label,
  foregroundColor: Colors.white,
  disabledBackgroundColor: c.label.withValues(alpha: 0.35),
  disabledForegroundColor: Colors.white,
  elevation: 0,
  minimumSize: const Size(0, 38),
  maximumSize: const Size(double.infinity, 38),
  padding: const EdgeInsets.symmetric(horizontal: 12),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
  textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
);

ButtonStyle _rcGhostBtnStyle(RCColorScheme c) => ButtonStyle(
  backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
  foregroundColor: WidgetStateProperty.resolveWith(
    (s) => s.contains(WidgetState.disabled)
        ? c.label.withValues(alpha: 0.35)
        : c.label,
  ),
  overlayColor: WidgetStatePropertyAll(c.label.withValues(alpha: 0.05)),
  elevation: const WidgetStatePropertyAll(0),
  minimumSize: const WidgetStatePropertyAll(Size(0, 38)),
  maximumSize: const WidgetStatePropertyAll(Size(double.infinity, 38)),
  padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  shape: WidgetStatePropertyAll(
    RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
  ),
  side: WidgetStateBorderSide.resolveWith(
    (s) => BorderSide(
      color: s.contains(WidgetState.disabled)
          ? c.sep.withValues(alpha: 0.5)
          : c.sep,
    ),
  ),
  textStyle: const WidgetStatePropertyAll(
    TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
  ),
);

ButtonStyle _rcMiniChipBtnStyle(RCColorScheme c, {Color? foreground}) {
  final fg = foreground ?? c.ink;
  return ButtonStyle(
    backgroundColor: WidgetStatePropertyAll(c.card),
    foregroundColor: WidgetStateProperty.resolveWith(
      (s) => s.contains(WidgetState.disabled) ? fg.withValues(alpha: 0.35) : fg,
    ),
    overlayColor: WidgetStatePropertyAll(fg.withValues(alpha: 0.06)),
    elevation: const WidgetStatePropertyAll(0),
    minimumSize: const WidgetStatePropertyAll(Size(0, 30)),
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 10, vertical: 4),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
    ),
    side: WidgetStatePropertyAll(BorderSide(color: c.sep)),
    textStyle: const WidgetStatePropertyAll(
      TextStyle(fontSize: 11.5, fontWeight: FontWeight.w500),
    ),
  );
}

// ── 7) Apple Watch 联动 ──────────────────────────────────────

class _AppleWatchLinkBody extends StatefulWidget {
  const _AppleWatchLinkBody({required this.config, required this.device});

  final AgentConfigStore config;
  final DeviceStore? device;

  @override
  State<_AppleWatchLinkBody> createState() => _AppleWatchLinkBodyState();
}

class _AppleWatchLinkBodyState extends State<_AppleWatchLinkBody> {
  String? _hint;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final wh = widget.device?.watchHardware;
    if (wh != null) {
      unawaited(wh.refreshStatus());
    }
  }

  static String _batteryTierText(WatchBridgeStatus s) {
    if (s.isCharging) return '充电中';
    if (s.batteryLevel <= 0) return '未知';
    if (s.batteryLevel < 20) return '电量低';
    if (s.batteryLevel < 40) return '电量中';
    return '电量高';
  }

  Future<void> _toggleLink(bool next) async {
    await widget.config.setWatchLinkEnabled(next);
    final dev = widget.device;
    if (dev != null) {
      await dev.setWatchLinkEnabled(next);
    }
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启手表联动' : '已关闭手表联动';
    });
  }

  Future<void> _connectOrDisconnect() async {
    final dev = widget.device;
    if (dev == null) return;
    setState(() {
      _busy = true;
      _hint = null;
    });
    try {
      final isWatchConnected =
          dev.isConnected && dev.activeKind == DeviceKind.appleWatch;
      if (isWatchConnected) {
        await dev.disconnectSafely();
        if (mounted) {
          setState(() => _hint = '已断开手表连接');
        }
        return;
      }
      if (!widget.config.watchLinkEnabled) {
        await widget.config.setWatchLinkEnabled(true);
        await dev.setWatchLinkEnabled(true);
      } else {
        await dev.watchHardware.refreshStatus();
      }
      final cardDev = dev.watchHardware.asCardDevice;
      if (cardDev == null) {
        if (mounted) {
          setState(() => _hint = '未检测到已配对的 Apple Watch');
        }
        return;
      }
      await dev.connectTo(cardDev);
      if (mounted) {
        setState(() {
          _hint = dev.isConnected && dev.activeKind == DeviceKind.appleWatch
              ? '已连接 Apple Watch'
              : (dev.linkError ?? '请先确认手表已安装「录音卡」');
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _flushPending() async {
    final dev = widget.device;
    if (dev == null) return;
    setState(() {
      _busy = true;
      _hint = null;
    });
    try {
      final count = await dev.watchHardware.flushAndDrain();
      if (mounted) {
        setState(
          () => _hint = count > 0 ? '已同步 $count 段手表录音' : '暂无待传录音',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final dev = widget.device;
    final listenable = dev == null
        ? widget.config
        : Listenable.merge([widget.config, dev, dev.watchHardware]);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final on = widget.config.watchLinkEnabled;
        final status = dev?.watchHardware.currentStatus;
        final isWatchConnected =
            dev?.isConnected == true &&
            dev?.activeKind == DeviceKind.appleWatch;
        final pairedText = status == null
            ? '待检测'
            : (!status.supported ? '不支持' : (status.paired ? '已配对' : '未配对'));
        final watchAppVer = status?.watchAppVersion.trim() ?? '';
        final installedText = status == null
            ? '—'
            : (status.watchAppInstalled
                ? (watchAppVer.isNotEmpty
                    ? '已安装 · $watchAppVer'
                    : '已安装')
                : '未安装');
        final linkText = isWatchConnected
            ? '已连接'
            : (status?.reachable == true
                ? '在线'
                : (status?.paired == true && status?.watchAppInstalled == true
                    ? '待机就绪'
                    : '离线'));
        final battText = status == null ? '未知' : _batteryTierText(status);
        final pendingText = '${status?.pendingCount ?? 0} 段';

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: InkWell(
                key: const Key('watch-link-toggle-row'),
                borderRadius: BorderRadius.circular(12),
                onTap: () => unawaited(_toggleLink(!on)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 13,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '启用 Apple Watch 录音',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                color: c.label,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '开启后可在右上角设备列表中选择手表录音',
                              style: TextStyle(fontSize: 12, color: c.sec),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      KeyedSubtree(
                        key: const Key('watch-link-switch'),
                        child: RCSwitch(on: on),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 16),
            const _SubSectionLabel('配对与协同状态'),
            const SizedBox(height: 8),
            Container(
              key: const Key('watch-link-status-card'),
              padding: const EdgeInsets.fromLTRB(16, 2, 16, 14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _WatchKvRow(label: '配对状态', value: pairedText),
                  _WatchKvRow(label: '手表应用', value: installedText),
                  _WatchKvRow(label: '连接状态', value: linkText),
                  _WatchKvRow(label: '手表电量', value: battText),
                  _WatchKvRow(label: '待传录音', value: pendingText, last: true),
                  if (status != null &&
                      status.paired &&
                      !status.watchAppInstalled) ...[
                    const SizedBox(height: 8),
                    Container(
                      key: const Key('watch-install-guide-banner'),
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: c.bg,
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: c.sep),
                      ),
                      child: Text(
                        '未安装手表应用：请在 iPhone「Watch」App 底部「可用 App」中点击安装。',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.5,
                          color: c.sec,
                        ),
                      ),
                    ),
                  ],
                  if (_hint != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _hint!,
                      key: const Key('watch-link-hint'),
                      style: TextStyle(fontSize: 12, color: c.okInk),
                    ),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton(
                          key: const Key('watch-connect-btn'),
                          style: _rcPrimaryBtnStyle(c),
                          onPressed: (_busy || dev == null)
                              ? null
                              : _connectOrDisconnect,
                          child: Text(
                            isWatchConnected ? '断开连接' : '连接手表',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: OutlinedButton(
                          key: const Key('watch-flush-btn'),
                          style: _rcGhostBtnStyle(c),
                          onPressed: (_busy || dev == null || !on)
                              ? null
                              : _flushPending,
                          child: const Text(
                            '同步待传录音',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            const _SubSectionLabel('表盘快捷录音'),
            const SizedBox(height: 8),
            Container(
              key: const Key('watch-complication-guide'),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '1. 长按表盘点击「编辑」，添加「录音卡」组件；',
                    style: TextStyle(fontSize: 13, height: 1.5, color: c.label),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '2. 抬腕轻点组件即可开始录音；',
                    style: TextStyle(fontSize: 13, height: 1.5, color: c.label),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '3. 脱离手机也可独立录音，靠近手机自动同步。',
                    style: TextStyle(fontSize: 13, height: 1.5, color: c.sec),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _WatchKvRow extends StatelessWidget {
  const _WatchKvRow({
    required this.label,
    required this.value,
    this.last = false,
  });

  final String label;
  final String value;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 11),
      decoration: BoxDecoration(
        border: last ? null : Border(bottom: BorderSide(color: c.sep)),
      ),
      child: Row(
        children: [
          Text(label, style: TextStyle(fontSize: 13.5, color: c.label)),
          const Spacer(),
          Flexible(
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: c.label,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── 8) 第三方硬件联动（ReAI 独立 SDK 包裹层） ───────────────────────

class _ExtHardwareLinkBody extends StatefulWidget {
  const _ExtHardwareLinkBody({required this.config, required this.device});

  final AgentConfigStore config;
  final DeviceStore? device;

  @override
  State<_ExtHardwareLinkBody> createState() => _ExtHardwareLinkBodyState();
}

class _ExtHardwareLinkBodyState extends State<_ExtHardwareLinkBody> {
  String? _hint;

  Future<void> _toggleOmi(bool next) async {
    await widget.config.setOmiLinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(omi: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启 Omi 量产版录音器扫描联动' : '已关闭 Omi 量产版录音器联动';
    });
  }

  Future<void> _toggleFeishu(bool next) async {
    await widget.config.setFeishuLinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(feishu: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启飞书录音豆扫描联动' : '已关闭飞书录音豆联动';
    });
  }

  Future<void> _toggleIflytekA1(bool next) async {
    await widget.config.setIflytekA1LinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(iflytekA1: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启讯飞智能录音笔 A1 扫描联动' : '已关闭讯飞智能录音笔 A1 联动';
    });
  }

  Future<void> _toggleAe20(bool next) async {
    await widget.config.setAe20LinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(ae20: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启公模开放协议录音卡（CB08/QS668）扫描联动' : '已关闭公模开放协议录音卡联动';
    });
  }

  Future<void> _toggleRecpoint(bool next) async {
    await widget.config.setRecpointLinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(recpoint: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启 RECPOINT NOTE扫描联动' : '已关闭 RECPOINT NOTE联动';
    });
  }

  Future<void> _togglePocket(bool next) async {
    await widget.config.setPocketLinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(pocket: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启 Pocket AI 录音卡（PKT01）扫描联动' : '已关闭 Pocket AI 录音卡联动';
    });
  }

  Future<void> _toggleLimitless(bool next) async {
    await widget.config.setLimitlessLinkEnabled(next);
    await widget.device?.setExtHardwareEnabled(limitless: next);
    if (!mounted) return;
    setState(() {
      _hint = next ? '已开启 Limitless Pendant 扫描联动' : '已关闭 Limitless Pendant 联动';
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final dev = widget.device;
    final listenable = dev == null
        ? widget.config
        : Listenable.merge([widget.config, dev]);
    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final omiOn = widget.config.omiLinkEnabled;
        final feishuOn = widget.config.feishuLinkEnabled;
        final iflytekOn = widget.config.iflytekA1LinkEnabled;
        final ae20On = widget.config.ae20LinkEnabled;
        final recpointOn = widget.config.recpointLinkEnabled;
        final pocketOn = widget.config.pocketLinkEnabled;
        final limitlessOn = widget.config.limitlessLinkEnabled;
        final omiConn =
            dev?.isConnected == true && dev?.activeKind == DeviceKind.omiCv1;
        final feishuConn =
            dev?.isConnected == true &&
            dev?.activeKind == DeviceKind.feishuD3200;
        final iflytekConn =
            dev?.isConnected == true &&
            dev?.activeKind == DeviceKind.iflytekA1;
        final ae20Conn =
            dev?.isConnected == true && dev?.activeKind == DeviceKind.ae20Card;
        final recpointConn =
            dev?.isConnected == true &&
            dev?.activeKind == DeviceKind.recpointNote;
        final pocketConn =
            dev?.isConnected == true &&
            dev?.activeKind == DeviceKind.pocketPkt01;
        final limitlessConn =
            dev?.isConnected == true &&
            dev?.activeKind == DeviceKind.limitlessPendant;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                children: [
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-omi-card'),
                    switchKey: const Key('ext-omi-switch'),
                    title: 'Omi 随身录音器',
                    modelTag: 'Friend',
                    subtitle: '蓝牙实时拾音与板载存储同步，支持单击/双击按键（长按 3 秒为硬件关机）',
                    enabled: omiOn,
                    connected: omiConn,
                    topRadius: 12,
                    onChanged: () => unawaited(_toggleOmi(!omiOn)),
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.sep,
                  ),
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-feishu-card'),
                    switchKey: const Key('ext-feishu-switch'),
                    title: '飞书录音豆',
                    modelTag: 'D3200',
                    statusTag: 'Beta',
                    statusKey: const Key('ext-feishu-beta'),
                    subtitle: 'BLE 同步板载录音，支持远程启停；尚未真机验证，固件走官方 App',
                    enabled: feishuOn,
                    connected: feishuConn,
                    onChanged: () => unawaited(_toggleFeishu(!feishuOn)),
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.sep,
                  ),
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-iflytek-card'),
                    switchKey: const Key('ext-iflytek-switch'),
                    title: '讯飞智能录音笔',
                    modelTag: 'A1',
                    subtitle: '蓝牙实时拾音、远程启停与板载录音同步（本机 SBC 解码），固件走官方 App',
                    enabled: iflytekOn,
                    connected: iflytekConn,
                    onChanged: () => unawaited(_toggleIflytekA1(!iflytekOn)),
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.sep,
                  ),
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-ae20-card'),
                    switchKey: const Key('ext-ae20-switch'),
                    title: '公模开放协议录音卡',
                    modelTag: 'CB08/QS668',
                    subtitle: '支持声云 Pnote / CB08 / QS668 等 0xAE20 开放协议卡片，免密钥直连、实时 Opus 流与断点续传',
                    enabled: ae20On,
                    connected: ae20Conn,
                    onChanged: () => unawaited(_toggleAe20(!ae20On)),
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.sep,
                  ),
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-recpoint-card'),
                    switchKey: const Key('ext-recpoint-switch'),
                    title: 'RECPOINT NOTE',
                    modelTag: 'REC-NOTE9',
                    statusTag: '待实测',
                    statusKey: const Key('ext-recpoint-nt'),
                    subtitle: '机身按键录音，停录保存后可通过蓝牙同步',
                    enabled: recpointOn,
                    connected: recpointConn,
                    onChanged: () => unawaited(_toggleRecpoint(!recpointOn)),
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.sep,
                  ),
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-pocket-card'),
                    switchKey: const Key('ext-pocket-switch'),
                    title: 'Pocket AI 录音卡',
                    modelTag: 'PKT01',
                    statusTag: 'Beta',
                    statusKey: const Key('ext-pocket-beta'),
                    subtitle: '硬件重置后一键接管，机身侧键控录，支持 BLE 拉取 16kHz MP3 与实时流监听',
                    enabled: pocketOn,
                    connected: pocketConn,
                    onChanged: () => unawaited(_togglePocket(!pocketOn)),
                  ),
                  Divider(
                    height: 1,
                    thickness: 1,
                    indent: 16,
                    endIndent: 16,
                    color: c.sep,
                  ),
                  _extHardwareRow(
                    context,
                    cardKey: const Key('ext-limitless-card'),
                    switchKey: const Key('ext-limitless-switch'),
                    title: 'Limitless Pendant',
                    modelTag: 'LSPT01',
                    statusTag: 'Beta',
                    statusKey: const Key('ext-limitless-beta'),
                    subtitle: '重置后经系统蓝牙配对同步板载 Opus 录音，支持远程启停与按键打点',
                    enabled: limitlessOn,
                    connected: limitlessConn,
                    bottomRadius: 12,
                    onChanged: () => unawaited(_toggleLimitless(!limitlessOn)),
                  ),
                ],
              ),
            ),
            if (_hint != null) ...[
              const SizedBox(height: 10),
              Text(
                _hint!,
                key: const Key('ext-hw-hint'),
                style: TextStyle(fontSize: 12, color: c.sec),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _extHardwareRow(
    BuildContext context, {
    required Key cardKey,
    required Key switchKey,
    required String title,
    required String modelTag,
    String? statusTag,
    Key? statusKey,
    required String subtitle,
    required bool enabled,
    required bool connected,
    double topRadius = 0,
    double bottomRadius = 0,
    required VoidCallback onChanged,
  }) {
    final c = context.rc;
    final radius = BorderRadius.vertical(
      top: Radius.circular(topRadius),
      bottom: Radius.circular(bottomRadius),
    );
    return Container(
      key: cardKey,
      child: InkWell(
        key: switchKey,
        borderRadius: radius,
        onTap: onChanged,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          title,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: FontWeight.w600,
                            color: c.label,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: c.bg,
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            modelTag,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: c.sec,
                            ),
                          ),
                        ),
                        if (statusTag != null)
                          Container(
                            key: statusKey,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFF7E6),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              statusTag,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFFAD6800),
                              ),
                            ),
                          ),
                        if (connected)
                          Text(
                            '· 已连接',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: c.okInk,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 12,
                        height: 1.45,
                        color: c.sec,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 14),
              RCSwitch(on: enabled),
            ],
          ),
        ),
      ),
    );
  }
}

/// 开发者设置 —— 语义清洗周期、上轮重叠上下文窗口、静音停顿触发与全量重洗。
class _DeveloperCleanBody extends StatelessWidget {
  const _DeveloperCleanBody({
    required this.config,
    this.membership,
    this.device,
  });

  final AgentConfigStore config;
  final MembershipStore? membership;
  final DeviceStore? device;

  static const _slicePresets = [60, 120, 300, 600, 900];
  static const _cyclePresets = [2, 5, 10, 15, 30, 60, 120];
  static const _paraPresets = [0, 1, 3, 5, 8];
  static const _minutePresets = [1, 2, 3, 5, 10, 15];

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final primary = Theme.of(context).colorScheme.primary;
    final store = StoreScope.maybeOf(context);
    return ListenableBuilder(
      listenable: config,
      builder: (context, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
        DeveloperModelSection(config: config),
        const SizedBox(height: 16),
        _SubSectionLabel('实时录音切片窗口'),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.sep),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '切片生成间隔',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: c.label,
                      ),
                    ),
                  ),
                  Text(
                    AgentConfigStore.formatSampleWindow(
                      config.recordingSliceSeconds,
                    ),
                    key: const Key('dev-slice-seconds-value'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '默认 1 分钟。切换为 5 分钟或其他时长后，对蓝牙实时音频流（含 Omi / 录音卡）与手机本机麦克风切片立即生效。',
                style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final s in _slicePresets)
                    ChoiceChip(
                      key: Key('dev-slice-preset-$s'),
                      label: Text(AgentConfigStore.formatSampleWindow(s)),
                      selected: config.recordingSliceSeconds == s,
                      onSelected: (_) =>
                          unawaited(config.setRecordingSliceSeconds(s)),
                    ),
                ],
              ),
              Slider(
                key: const Key('dev-slice-slider'),
                min: 60,
                max: 1800,
                divisions: 58,
                value: config.recordingSliceSeconds.toDouble().clamp(60, 1800),
                label: AgentConfigStore.formatSampleWindow(
                  config.recordingSliceSeconds,
                ),
                onChanged: (v) =>
                    unawaited(config.setRecordingSliceSeconds(v.round())),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        _SubSectionLabel('增量清洗与逻辑分段周期'),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.sep),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '清洗整理周期',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: c.label,
                      ),
                    ),
                  ),
                  Text(
                    AgentConfigStore.formatCleanCycle(config.cleanCycleMinutes),
                    key: const Key('dev-cycle-value'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: primary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                '录音切片先静默存盘，累计到该时长阈值后批量转写并结合声纹与语义归拢成沉浸记录；切回查看、下拉刷新或停录时立即补齐。',
                style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final m in _cyclePresets)
                    ChoiceChip(
                      key: Key('dev-cycle-preset-$m'),
                      label: Text(AgentConfigStore.formatCleanCycle(m)),
                      selected: config.cleanCycleMinutes == m,
                      onSelected: (_) =>
                          unawaited(config.setCleanCycleMinutes(m)),
                    ),
                ],
              ),
              Slider(
                key: const Key('dev-cycle-slider'),
                min: 1,
                max: 180,
                divisions: 179,
                value: config.cleanCycleMinutes.toDouble().clamp(1, 180),
                label: AgentConfigStore.formatCleanCycle(config.cleanCycleMinutes),
                onChanged: (v) =>
                    unawaited(config.setCleanCycleMinutes(v.round())),
              ),
              Divider(height: 18, color: c.sep),
              InkWell(
                key: const Key('dev-silence-trigger'),
                borderRadius: BorderRadius.circular(8),
                onTap: () => unawaited(
                  config.setCleanOnSilenceGap(!config.cleanOnSilenceGap),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '停顿达到阈值自动触发清洗',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.label,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '未满周期但检测到较长沉默空白或停止录音时提前整理',
                              style: TextStyle(fontSize: 11.5, color: c.sec),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 10),
                      RCSwitch(on: config.cleanOnSilenceGap),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        _SubSectionLabel('层叠连续上下文（Overlap）'),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.sep),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '重叠依据',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: c.label,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('dev-overlap-mode-paragraphs'),
                      style: OutlinedButton.styleFrom(
                        backgroundColor: config.cleanOverlapMode == 'paragraphs'
                            ? primary.withValues(alpha: 0.12)
                            : null,
                        side: BorderSide(
                          color: config.cleanOverlapMode == 'paragraphs'
                              ? primary
                              : c.sep,
                        ),
                      ),
                      onPressed: () =>
                          unawaited(config.setCleanOverlapMode('paragraphs')),
                      child: const Text('按上一轮已整理段落'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('dev-overlap-mode-minutes'),
                      style: OutlinedButton.styleFrom(
                        backgroundColor: config.cleanOverlapMode == 'minutes'
                            ? primary.withValues(alpha: 0.12)
                            : null,
                        side: BorderSide(
                          color: config.cleanOverlapMode == 'minutes'
                              ? primary
                              : c.sep,
                        ),
                      ),
                      onPressed: () =>
                          unawaited(config.setCleanOverlapMode('minutes')),
                      child: const Text('按上一轮尾部时长'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (config.cleanOverlapMode == 'paragraphs') ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '携带上一轮末尾已整理段落数',
                        style: TextStyle(fontSize: 13, color: c.label),
                      ),
                    ),
                    Text(
                      '${config.cleanOverlapParagraphs} 段',
                      key: const Key('dev-overlap-value'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: primary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final n in _paraPresets)
                      ChoiceChip(
                        key: Key('dev-overlap-para-$n'),
                        label: Text('$n 段'),
                        selected: config.cleanOverlapParagraphs == n,
                        onSelected: (_) =>
                            unawaited(config.setCleanOverlapParagraphs(n)),
                      ),
                  ],
                ),
                Slider(
                  key: const Key('dev-overlap-para-slider'),
                  min: 0,
                  max: 10,
                  divisions: 10,
                  value: config.cleanOverlapParagraphs.toDouble().clamp(0, 10),
                  label: '${config.cleanOverlapParagraphs} 段',
                  onChanged: (v) =>
                      unawaited(config.setCleanOverlapParagraphs(v.round())),
                ),
              ] else ...[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '携带上一轮尾部时间窗',
                        style: TextStyle(fontSize: 13, color: c.label),
                      ),
                    ),
                    Text(
                      '${config.cleanOverlapMinutes} 分钟',
                      key: const Key('dev-overlap-value'),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: primary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final m in _minutePresets)
                      ChoiceChip(
                        key: Key('dev-overlap-min-$m'),
                        label: Text('$m 分钟'),
                        selected: config.cleanOverlapMinutes == m,
                        onSelected: (_) =>
                            unawaited(config.setCleanOverlapMinutes(m)),
                      ),
                  ],
                ),
                Slider(
                  key: const Key('dev-overlap-min-slider'),
                  min: 1,
                  max: 30,
                  divisions: 29,
                  value: config.cleanOverlapMinutes.toDouble().clamp(1, 30),
                  label: '${config.cleanOverlapMinutes} 分钟',
                  onChanged: (v) =>
                      unawaited(config.setCleanOverlapMinutes(v.round())),
                ),
              ],
              Text(
                '下一轮整理会自动承接上文标题、概述及末尾重叠段，确保跨周期讨论被平滑接续、不断章取义。',
                style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        const DeveloperTaskSection(),
        const SizedBox(height: 16),
        const DeveloperReplaySection(),
        const SizedBox(height: 16),
        _SubSectionLabel('存量清洗与验证'),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.sep),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '清理历史仅含句号/孤立标点的误判切片，并按上方周期与层叠参数重新梳理所有已保存录音的阶段标题、概述与合并段落。',
                style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
              ),
              const SizedBox(height: 12),
              if (store == null)
                Text(
                  '当前为独立预览环境，无法操作本地录音库。',
                  style: TextStyle(fontSize: 12, color: c.sec),
                )
              else
                ListenableBuilder(
                  listenable: store,
                  builder: (context, _) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _RecleanByDayControls(store: store),
                      FilledButton.icon(
                        key: const Key('dev-reclean-btn'),
                        onPressed: store.isRecleaning
                            ? null
                            : () => unawaited(store.recleanAllRecordings()),
                        icon: store.isRecleaning
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.auto_fix_high_outlined, size: 18),
                        label: Text(
                          store.isRecleaning
                              ? '正在清洗整理…'
                              : '立即重新清洗整理本地记录',
                        ),
                      ),
                      if (store.recleanStatus.trim().isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          store.recleanStatus,
                          key: const Key('dev-reclean-status'),
                          style: TextStyle(
                            fontSize: 12,
                            height: 1.4,
                            color: c.sec,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
        if (config.developerMode) ...[
          if (membership != null) ...[
            const SizedBox(height: 16),
            _SubSectionLabel('会员与月度本地转写额度调试'),
            ListenableBuilder(
              listenable: membership!,
              builder: (context, _) {
                final cur = membership!.devQuotaOverrideMinutes;
                Widget quotaChip({
                  required Key key,
                  required String label,
                  required int? value,
                }) => ChoiceChip(
                  key: key,
                  label: Text(label),
                  selected: cur == value,
                  onSelected: (_) =>
                      unawaited(membership!.setDevQuotaOverrideMinutes(value)),
                );
                return Container(
                  key: const Key('dev-membership-quota-debug'),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.card,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: c.sep),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '当前显示：已用 ${membership!.effectiveUsedMinutes} / ${MembershipStore.freeMonthlyLimitMinutes} 分钟'
                        '${cur == null ? '（真实统计）' : '（开发者调试覆盖）'}',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: c.label,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '切换调试覆盖可立即在 Timeline 顶部与「设置 → 会员与订阅」验收 90% 预警条及 100% 队列保护效果；点「真实统计」即刻恢复。',
                        style: TextStyle(
                          fontSize: 12,
                          height: 1.45,
                          color: c.sec,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          quotaChip(
                            key: const Key('dev-quota-real'),
                            label: '真实统计',
                            value: null,
                          ),
                          quotaChip(
                            key: const Key('dev-quota-420'),
                            label: '正常 420分',
                            value: 420,
                          ),
                          quotaChip(
                            key: const Key('dev-quota-3360'),
                            label: '预警 3360分',
                            value: 3360,
                          ),
                          quotaChip(
                            key: const Key('dev-quota-3600'),
                            label: '满额 3600分',
                            value: 3600,
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          ],
          const SizedBox(height: 16),
          HealthSamplingDevSection(config: config),
          const SizedBox(height: 16),
          DyjHfpCallTestDevSection(config: config, device: device),
        ],
      ],
      ),
    );
  }
}

/// 数据管理 —— 清空本机全部数据（保留模型）全流程入口。
class _DataManagementSubBody extends StatefulWidget {
  const _DataManagementSubBody({
    this.device,
    this.healthSignals,
    this.onClearAllLocalData,
  });

  final DeviceStore? device;
  final HealthSignalController? healthSignals;
  final Future<void> Function()? onClearAllLocalData;

  @override
  State<_DataManagementSubBody> createState() => _DataManagementSubBodyState();
}

class _DataManagementSubBodyState extends State<_DataManagementSubBody> {
  bool _busy = false;
  bool _dialogOpen = false;

  void _setBusy(bool value) {
    if (mounted && _busy != value) {
      setState(() => _busy = value);
    }
  }

  Future<void> _handleClearLocalData() async {
    if (_busy || _dialogOpen) return;
    _dialogOpen = true;
    try {
      await runClearLocalDataFlow(
        context,
        onClearAllLocalData: widget.onClearAllLocalData,
        device: widget.device,
        healthSignals: widget.healthSignals,
        onBusyChanged: _setBusy,
      );
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '录音文件、转写文本、总结文档及健康/位置记录默认仅存于本机。你可以在此随时清空本机数据；如需退出云端账号，请前往「设置 → 云端账号授权 → 退出登录」。',
          style: TextStyle(fontSize: 12.5, height: 1.5, color: c.sec),
        ),
        const SizedBox(height: 18),
        const _SubSectionLabel('本机存储'),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.sep),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '清空本机全部数据',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w700,
                  color: c.label,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '立即删除本机全部录音文件、转写文本、总结结果、照片关联、声纹标记、健康与位置样本及记忆检索索引；已下载的离线语音模型将保留。',
                style: TextStyle(fontSize: 12, height: 1.45, color: c.sec),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('clear-local-data-btn'),
                onPressed: _busy ? null : () => unawaited(_handleClearLocalData()),
                style: OutlinedButton.styleFrom(
                  foregroundColor: c.danger,
                  side: BorderSide(color: c.danger.withValues(alpha: 0.45)),
                  minimumSize: const Size.fromHeight(44),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                icon: _busy
                    ? SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: c.danger,
                        ),
                      )
                    : const Icon(Icons.delete_sweep_outlined, size: 18),
                label: const Text('清空本机全部数据'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ICloudSyncSubBody extends StatefulWidget {
  const _ICloudSyncSubBody({
    required this.config,
    this.mediaBackup,
  });

  final AgentConfigStore config;
  final MediaBackupService? mediaBackup;

  @override
  State<_ICloudSyncSubBody> createState() => _ICloudSyncSubBodyState();
}

class _ICloudSyncSubBodyState extends State<_ICloudSyncSubBody> {
  static const ICloudSyncService _fallbackICloud = ICloudSyncService();

  bool _checking = false;
  bool _syncing = false;
  ICloudStatus? _status;
  ICloudStats? _stats;
  String? _hint;
  bool _isError = false;

  MediaBackupService? get _backup =>
      widget.mediaBackup ?? StoreScope.maybeOf(context)?.mediaBackup;

  ICloudSyncService get _icloud => _backup?.icloudSync ?? _fallbackICloud;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshStatus());
  }

  Future<void> _refreshStatus() async {
    if (_checking) return;
    setState(() => _checking = true);
    try {
      await _backup?.ensureLoaded();
      final status = await _icloud.checkStatus();
      final stats = status.available ? await _icloud.listStats() : null;
      if (!mounted) return;
      setState(() {
        _status = status;
        _stats = stats;
        _checking = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _checking = false);
    }
  }

  Future<void> _toggleICloud() async {
    if (_checking || _syncing) return;
    if (widget.config.icloudSyncEnabled) {
      await widget.config.setICloudSyncEnabled(false);
      if (!mounted) return;
      setState(() {
        _hint = '已关闭 iCloud 同步，仅照片与视频保留自动存入系统相册，转录文本仍保存在本机「文件」';
        _isError = false;
      });
      return;
    }

    setState(() {
      _checking = true;
      _hint = null;
      _isError = false;
    });
    final status = await _icloud.checkStatus();
    if (!mounted) return;
    setState(() {
      _status = status;
      _checking = false;
    });
    if (!status.available) {
      setState(() {
        _hint =
            status.error ??
            '请先在系统「设置 → Apple 账户 → iCloud → iCloud 云盘」中登录并开启权限';
        _isError = true;
      });
      return;
    }

    await widget.config.setICloudSyncEnabled(true);
    if (!mounted) return;
    await _runSyncNow();
  }

  Future<void> _selectScope(ICloudSyncScope scope) async {
    await widget.config.setICloudSyncScope(scope);
    if (!mounted) return;
    if (widget.config.icloudSyncEnabled && !widget.config.localOnlyMode) {
      await _runSyncNow();
    }
  }

  Future<void> _runSyncNow() async {
    if (_syncing) return;
    final backup = _backup;
    if (backup == null) {
      setState(() {
        _hint = '同步服务未就绪，请返回主页后重试';
        _isError = true;
      });
      return;
    }
    if (widget.config.localOnlyMode) {
      setState(() {
        _hint = '已开启「仅本机模式」，iCloud 同步已暂停';
        _isError = false;
      });
      return;
    }
    setState(() {
      _syncing = true;
      _hint = '正在整理本机文本并同步至 iCloud…';
      _isError = false;
    });
    try {
      final store = StoreScope.maybeOf(context);
      final recordings = store?.recordingFiles ?? const [];
      final photos = [
        if (store != null)
          for (final list in store.eventPhotos.values) ...list,
      ];
      final report = await backup.syncAllNow(
        recordings: recordings,
        hardwarePhotos: photos,
      );
      final stats = widget.config.icloudSyncEnabled
          ? await _icloud.listStats()
          : null;
      if (!mounted) return;
      setState(() {
        if (stats != null) _stats = stats;
        if (report.icloudError != null && report.icloudError!.isNotEmpty) {
          _hint = report.icloudError;
          _isError = true;
        } else if (widget.config.icloudSyncEnabled) {
          _hint =
              '同步完成：新导出文本 ${report.localTranscriptsWritten} 篇 · '
              '入相册 ${report.albumSavedCount} 项 · 上传 iCloud ${report.icloudUploadedCount} 项';
          _isError = false;
        } else {
          _hint =
              '本机整理完成：新导出文本 ${report.localTranscriptsWritten} 篇 · '
              '入相册 ${report.albumSavedCount} 项';
          _isError = false;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _hint = '同步失败：$e';
        _isError = true;
      });
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
      }
    }
  }

  String _formatClock(int? ms) {
    if (ms == null || ms <= 0) return '尚未同步';
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '${dt.month}/${dt.day} $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.config,
        ?_backup,
      ]),
      builder: (context, _) {
        final on = widget.config.icloudSyncEnabled;
        final scope = widget.config.icloudSyncScope;
        final backup = _backup;
        final localCount = backup?.localTranscriptCount ?? 0;
        final stats = _stats ?? backup?.lastICloudStats;
        final statusLabel = on
            ? (widget.config.localOnlyMode
                  ? '已暂停（仅本机模式开启中）'
                  : (_status?.available == false
                        ? (_status?.error ?? 'iCloud 云盘不可用')
                        : '已开启 · ${scope.label}'))
            : '已关闭（默认）';

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '未开启 iCloud 时：点一机等硬件拍摄的照片与视频按开关自动存入系统相册；音频保存在 App 内；转录文本自动保存到系统「文件 → 我的 iPhone → 录音卡」。\n'
              '手动开启 iCloud 后：按所选范围将录音音频、转录文本及硬件照片视频备份至「iCloud 云盘 → 录音卡」。',
              style: TextStyle(fontSize: 12.5, height: 1.5, color: c.sec),
            ),
            const SizedBox(height: 16),
            if (on && widget.config.localOnlyMode)
              Container(
                margin: const EdgeInsets.only(bottom: 12),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: c.warn.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: c.warn.withValues(alpha: 0.35)),
                ),
                child: Text(
                  '当前已开启「仅本机模式」，iCloud 云盘上传已自动暂停；关闭仅本机模式后将恢复同步。',
                  style: TextStyle(fontSize: 12.5, height: 1.4, color: c.label),
                ),
              ),
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: c.sep),
              ),
              child: InkWell(
                key: const Key('icloud-sync-toggle'),
                borderRadius: BorderRadius.circular(14),
                onTap: () => unawaited(_toggleICloud()),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 14,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'iCloud 云盘同步',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: c.label,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              statusLabel,
                              key: const Key('icloud-status-text'),
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.35,
                                color: c.sec,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 12),
                      KeyedSubtree(
                        key: const Key('sw-icloud-sync'),
                        child: RCSwitch(on: on),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 18),
            const _SubSectionLabel('iCloud 同步内容（同时包含硬件照片与视频）'),
            const SizedBox(height: 8),
            Container(
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                children: [
                  _scopeTile(
                    context,
                    keyName: 'icloud-scope-audio-text',
                    item: ICloudSyncScope.audioAndText,
                    subtitle: '同步录音音频、Markdown 转录文本，以及硬件拍摄的照片与视频',
                    selected: scope == ICloudSyncScope.audioAndText,
                    onTap: () =>
                        unawaited(_selectScope(ICloudSyncScope.audioAndText)),
                  ),
                  Divider(height: 1, thickness: 1, color: c.sep),
                  _scopeTile(
                    context,
                    keyName: 'icloud-scope-audio',
                    item: ICloudSyncScope.audioOnly,
                    subtitle: '同步录音音频与硬件照片视频；转录文本保留在本机「文件」',
                    selected: scope == ICloudSyncScope.audioOnly,
                    onTap: () =>
                        unawaited(_selectScope(ICloudSyncScope.audioOnly)),
                  ),
                  Divider(height: 1, thickness: 1, color: c.sep),
                  _scopeTile(
                    context,
                    keyName: 'icloud-scope-text',
                    item: ICloudSyncScope.textOnly,
                    subtitle: '同步 Markdown 转录文本与硬件照片视频；音频仅留在 App 内',
                    selected: scope == ICloudSyncScope.textOnly,
                    onTap: () =>
                        unawaited(_selectScope(ICloudSyncScope.textOnly)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            const _SubSectionLabel('存储与同步概览'),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: c.card,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: c.sep),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '本机「文件 → 录音卡」转录文本',
                        style: TextStyle(fontSize: 13.5, color: c.label),
                      ),
                      Text(
                        '$localCount 篇',
                        key: const Key('local-transcript-count'),
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.sec,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '最近 iCloud 同步',
                        style: TextStyle(fontSize: 13.5, color: c.label),
                      ),
                      Text(
                        _formatClock(backup?.lastICloudSyncAtMs),
                        style: TextStyle(fontSize: 13, color: c.sec),
                      ),
                    ],
                  ),
                  if (stats != null && stats.available) ...[
                    const SizedBox(height: 8),
                    Text(
                      'iCloud 云盘已存：音频 ${stats.audio} · 文本 ${stats.transcripts} · 照片 ${stats.photos} · 视频 ${stats.videos}',
                      style: TextStyle(fontSize: 12, color: c.sec),
                    ),
                  ],
                  if (_hint != null && _hint!.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      _hint!,
                      key: const Key('icloud-sync-result'),
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.4,
                        color: _isError ? c.danger : c.ok,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    key: const Key('icloud-sync-now-btn'),
                    onPressed: _syncing ? null : () => unawaited(_runSyncNow()),
                    icon: _syncing
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded, size: 18),
                    label: Text(_syncing ? '正在同步…' : '立即同步本机文本与 iCloud'),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _scopeTile(
    BuildContext context, {
    required String keyName,
    required ICloudSyncScope item,
    required String subtitle,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final c = context.rc;
    return InkWell(
      key: Key(keyName),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item.label,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                      color: c.label,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12, height: 1.35, color: c.sec),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            Icon(
              selected
                  ? Icons.radio_button_checked
                  : Icons.radio_button_unchecked,
              size: 20,
              color: selected ? c.ok : c.ax,
            ),
          ],
        ),
      ),
    );
  }
}

class _RecleanByDayControls extends StatefulWidget {
  const _RecleanByDayControls({required this.store});

  final AppStore store;

  @override
  State<_RecleanByDayControls> createState() => _RecleanByDayControlsState();
}

class _RecleanByDayControlsState extends State<_RecleanByDayControls> {
  DateTime? _selectedDay;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final days = widget.store.availableLocalRecordingDays(limit: 7);
    if (days.isEmpty) return const SizedBox.shrink();
    final active = (_selectedDay != null && days.contains(_selectedDay))
        ? _selectedDay!
        : days.first;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '按日期单独重洗（不动其他日期）',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: c.sec,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            for (final d in days)
              ChoiceChip(
                key: Key('dev-reclean-day-chip-${d.year}-${d.month}-${d.day}'),
                label: Text('${d.month}月${d.day}日'),
                selected: d == active,
                onSelected: widget.store.isRecleaning
                    ? null
                    : (_) => setState(() => _selectedDay = d),
              ),
          ],
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          key: const Key('dev-reclean-day-btn'),
          onPressed: widget.store.isRecleaning
              ? null
              : () => unawaited(widget.store.recleanDay(active)),
          icon: const Icon(Icons.calendar_today_outlined, size: 16),
          label: Text('仅重洗 ${active.month}月${active.day}日'),
        ),
        const SizedBox(height: 10),
      ],
    );
  }
}
