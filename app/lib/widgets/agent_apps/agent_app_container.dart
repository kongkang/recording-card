/// Agent-App 离线沙箱 H5 容器 —— 隔离加载包内 `ui/index.html` 并执行白名单 JS Bridge。
///
/// 职责边界：
/// - 未授权 / 已暂停状态：展示声明式安装包权限说明与一键授权启用卡片；
/// - 运行状态：通过 `webview_flutter` 沙箱加载本地 HTML（屏蔽外部导航与网络直连），
///   并通过 `RCBridge` 与宿主数据渠道、原生秒级回听、系统分享、持久化存储双向通信；
/// - 提供可注入的 [webViewBuilder]，保证真机全链路运行且支持 headless 单元测试。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../core/models/record.dart';
import '../../core/store/app_store.dart';
import '../../core/theme/tokens.dart';
import '../../services/agent_apps/agent_app_bridge.dart';
import '../../services/agent_apps/agent_app_data_channel.dart';
import '../../services/agent_apps/agent_app_models.dart';
import '../../services/agent_apps/agent_app_store.dart';
import '../../services/net/model_gateway.dart';
import 'agent_app_audio_sheet.dart';
import 'agent_app_drawer_sheet.dart';

typedef AgentAppWebViewBuilder =
    Widget Function(
      BuildContext context, {
      required AgentAppPackage pkg,
      required AgentAppBridgeHandler bridge,
      required void Function(Future<void> Function(Map<String, dynamic>) pushFn)
      onBindPushPayload,
      void Function(Future<void> Function(Map<String, dynamic>) pushFn)?
      onBindPushDrawerResult,
    });

class AgentAppContainer extends StatefulWidget {
  const AgentAppContainer({
    super.key,
    required this.appId,
    required this.appStore,
    required this.pkgStore,
    this.modelGateway,
    this.dataChannel,
    this.webViewBuilder,
    this.autoExtractOnActive = true,
  });

  final String appId;
  final AppStore appStore;
  final AgentAppStore pkgStore;
  final ModelGateway? modelGateway;
  final AgentAppDataChannel? dataChannel;
  final AgentAppWebViewBuilder? webViewBuilder;
  final bool autoExtractOnActive;

  @override
  State<AgentAppContainer> createState() => _AgentAppContainerState();
}

class _AgentAppContainerState extends State<AgentAppContainer> {
  late final AgentAppDataChannel _channel =
      widget.dataChannel ?? AgentAppDataChannel();
  Future<void> Function(Map<String, dynamic>)? _pushPayloadFn;
  Future<void> Function(Map<String, dynamic>)? _pushDrawerResultFn;
  bool _didInitialAutoExtract = false;
  bool _drawerOpen = false;

  @override
  void initState() {
    super.initState();
    widget.appStore.addListener(_onStoresChanged);
    widget.pkgStore.addListener(_onStoresChanged);
  }

  @override
  void didUpdateWidget(covariant AgentAppContainer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.appId != widget.appId) {
      _didInitialAutoExtract = false;
      _pushPayloadFn = null;
      _pushDrawerResultFn = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => _pushCurrentPayload());
    }
  }

  @override
  void dispose() {
    widget.appStore.removeListener(_onStoresChanged);
    widget.pkgStore.removeListener(_onStoresChanged);
    super.dispose();
  }

  void _onStoresChanged() {
    if (!mounted) return;
    _pushCurrentPayload();
    setState(() {});
  }

  AgentAppPackage? get _pkg => widget.pkgStore.packageById(widget.appId);

  String _cssHex(Color color) =>
      '#${(color.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

  Map<String, String> _hostThemeTokens(BuildContext ctx) {
    final rc = ctx.rc;
    return {
      'bg': _cssHex(rc.bg),
      'card': _cssHex(rc.card),
      'label': _cssHex(rc.label),
      'ink': _cssHex(rc.ink),
      'sec': _cssHex(rc.sec),
      'sep': _cssHex(rc.sep),
    };
  }

  Future<void> _pushCurrentPayload() async {
    final pkg = _pkg;
    final pushFn = _pushPayloadFn;
    if (pkg == null || pushFn == null || !mounted) return;
    if (!widget.pkgStore.stateFor(pkg.id).isActive) return;
    final payload = _channel.buildUiPayload(
      appStore: widget.appStore,
      pkgStore: widget.pkgStore,
      pkg: pkg,
      themeTokens: _hostThemeTokens(context),
    );
    await pushFn(payload);
  }

  Future<void> _triggerExtract({bool force = false}) async {
    final pkg = _pkg;
    if (pkg == null) return;
    await _channel.processRecords(
      appStore: widget.appStore,
      pkgStore: widget.pkgStore,
      pkg: pkg,
      modelGateway: widget.modelGateway,
      force: force,
    );
    await _pushCurrentPayload();
  }

  void _showSnack(String msg) {
    if (!mounted || msg.trim().isEmpty) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  RecordEvent? _findEvent(String recordingId) {
    for (final e in widget.appStore.events) {
      if (e.id == recordingId) return e;
    }
    return null;
  }

  AgentAppBridgeHandler _buildBridge(AgentAppPackage pkg) =>
      AgentAppBridgeHandler(
        pkg: pkg,
        onReady: () async {
          await _pushCurrentPayload();
          if (widget.autoExtractOnActive &&
              !_didInitialAutoExtract &&
              widget.modelGateway != null &&
              widget.modelGateway!.isCloudEnabled) {
            _didInitialAutoExtract = true;
            unawaited(_triggerExtract(force: false));
          }
        },
        onOpenRecording: (recordingId, startSec) {
          widget.appStore.openDetail(
            recordingId,
            fresh: true,
            initialSeekSec: startSec,
          );
        },
        onPlayAudio: (recordingId, startSec, title) async {
          final event = _findEvent(recordingId);
          if (event == null) {
            _showSnack('未找到对应录音（可能已被删除）');
            return;
          }
          if (!mounted) return;
          final lastSec = await showAgentAppAudioSheet(
            context,
            appStore: widget.appStore,
            event: event,
            startSec: startSec,
            onOpenDetail: () => widget.appStore.openDetail(
              event.id,
              fresh: true,
              initialSeekSec: startSec,
            ),
          );
          if (lastSec != null && mounted) {
            final prev = widget.pkgStore.stateFor(pkg.id).localState;
            final next = Map<String, dynamic>.from(prev);
            next['recent'] = {'id': event.id, 'second': lastSec};
            await widget.pkgStore.saveLocalState(pkg.id, next);
            await _pushCurrentPayload();
          }
        },
        onCopyText: (text) async {
          await Clipboard.setData(ClipboardData(text: text));
          _showSnack('已复制内容到剪贴板');
        },
        onShareText: (text) async {
          await SharePlus.instance.share(ShareParams(text: text));
        },
        onSaveState: (state) async {
          await widget.pkgStore.saveLocalState(pkg.id, state);
        },
        onSaveUserConfig: (key, value) async {
          await widget.pkgStore.saveUserConfig(pkg.id, key, value);
        },
        onRequestExtract: (force) async {
          await _triggerExtract(force: force);
        },
        onToast: _showSnack,
        onOpenDrawer: (rawSpec) async {
          if (!mounted) return;
          final parsed = AgentAppDrawerSpec.fromJson(rawSpec);
          _drawerOpen = true;
          try {
            final res = await showAgentAppDrawerSheet(context, parsed);
            await _pushDrawerResultFn?.call(res.toJson());
          } finally {
            _drawerOpen = false;
          }
        },
        onCloseDrawer: () {
          if (_drawerOpen && mounted) {
            Navigator.of(context, rootNavigator: true).maybePop();
          }
        },
      );

  @override
  Widget build(BuildContext context) {
    final pkg = _pkg;
    final c = context.rc;
    if (pkg == null) {
      return Center(
        child: Text('未找到应用安装包', style: TextStyle(color: c.sec)),
      );
    }

    final installState = widget.pkgStore.stateFor(pkg.id);
    if (!installState.isActive) {
      return _LockedAuthCard(
        pkg: pkg,
        installState: installState,
        onAuthorize: () async {
          final count = _channel
              .buildAuthorizedRecords(widget.appStore, pkg)
              .length;
          await widget.pkgStore.authorizeAndInstall(
            pkg.id,
            pushedCount: count,
          );
          _showSnack('已授权「${pkg.manifest.name}」接入数据渠道');
        },
      );
    }

    final bridge = _buildBridge(pkg);
    if (widget.webViewBuilder != null) {
      return widget.webViewBuilder!(
        context,
        pkg: pkg,
        bridge: bridge,
        onBindPushPayload: (fn) => _pushPayloadFn = fn,
        onBindPushDrawerResult: (fn) => _pushDrawerResultFn = fn,
      );
    }

    return _SandboxedH5WebView(
      key: ValueKey('sandbox-${pkg.id}'),
      pkg: pkg,
      bridge: bridge,
      initialPayload: _channel.buildUiPayload(
        appStore: widget.appStore,
        pkgStore: widget.pkgStore,
        pkg: pkg,
        themeTokens: _hostThemeTokens(context),
      ),
      onBindPushPayload: (fn) => _pushPayloadFn = fn,
      onBindPushDrawerResult: (fn) => _pushDrawerResultFn = fn,
    );
  }
}

class _LockedAuthCard extends StatelessWidget {
  const _LockedAuthCard({
    required this.pkg,
    required this.installState,
    required this.onAuthorize,
  });

  final AgentAppPackage pkg;
  final AgentAppInstallState installState;
  final VoidCallback onAuthorize;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final paused = installState.authorized && !installState.enabled;
    final scopeLabel = pkg.manifest.dataChannel.scope == 'all_valid'
        ? '全部有效非媒体对话'
        : '指定起停会话';

    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 16, 22, RCDims.pageBottomPad),
      child: Container(
        key: const Key('proapp-locked-box'),
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: c.card,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: c.sep),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    pkg.manifest.name,
                    style: TextStyle(
                      fontSize: 16.5,
                      fontWeight: FontWeight.w700,
                      color: c.label,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEEF5FF),
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: const Color(0xFFC2DBFF)),
                  ),
                  child: const Text(
                    '官方已审核',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF0F4C81),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              pkg.manifest.tagline,
              style: TextStyle(fontSize: 13, height: 1.5, color: c.sec),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: c.bg,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: c.sep),
              ),
              child: Text(
                paused
                    ? '当前已在「Setting → 专业应用管理」暂停数据渠道推送，恢复后即可继续使用包内本地界面。'
                    : '· 数据渠道：仅推送$scopeLabel（不含静音、短视频与音频文件路径）\n'
                          '· 云端处理：${pkg.manifest.cloud.displayEndpoint}\n'
                          '· 本地界面：${pkg.manifest.uiBundle} 沙箱运行，白名单跨端通信',
                style: TextStyle(fontSize: 12.5, height: 1.55, color: c.ink),
              ),
            ),
            const SizedBox(height: 14),
            FilledButton(
              key: const Key('proapp-enable-btn'),
              onPressed: onAuthorize,
              style: FilledButton.styleFrom(
                backgroundColor: c.label,
                foregroundColor: c.onLabel,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(11),
                ),
              ),
              child: Text(
                paused ? '恢复数据推送' : '授权数据渠道并启用',
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SandboxedH5WebView extends StatefulWidget {
  const _SandboxedH5WebView({
    super.key,
    required this.pkg,
    required this.bridge,
    required this.initialPayload,
    required this.onBindPushPayload,
    this.onBindPushDrawerResult,
  });

  final AgentAppPackage pkg;
  final AgentAppBridgeHandler bridge;
  final Map<String, dynamic> initialPayload;
  final void Function(Future<void> Function(Map<String, dynamic>) pushFn)
  onBindPushPayload;
  final void Function(Future<void> Function(Map<String, dynamic>) pushFn)?
  onBindPushDrawerResult;

  @override
  State<_SandboxedH5WebView> createState() => _SandboxedH5WebViewState();
}

class _SandboxedH5WebViewState extends State<_SandboxedH5WebView> {
  WebViewController? _controller;
  bool _unavailable = false;

  @override
  void initState() {
    super.initState();
    _initController();
  }

  void _initController() {
    try {
      final ctrl = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..setBackgroundColor(Colors.transparent)
        ..setNavigationDelegate(
          NavigationDelegate(
            onNavigationRequest: (request) {
              if (request.isMainFrame &&
                  request.url != 'about:blank' &&
                  !request.url.startsWith('data:')) {
                // 离线沙箱严禁主框架跳出到任意外部网页
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
            onPageFinished: (_) {
              unawaited(_pushPayload(widget.initialPayload));
            },
          ),
        )
        ..addJavaScriptChannel(
          'RCBridge',
          onMessageReceived: (message) {
            unawaited(widget.bridge.handleMessage(message.message));
          },
        );
      unawaited(ctrl.loadHtmlString(widget.pkg.uiHtml));
      _controller = ctrl;
      widget.onBindPushPayload(_pushPayload);
      widget.onBindPushDrawerResult?.call(_pushDrawerResult);
    } on AssertionError {
      _unavailable = true;
    } catch (_) {
      _unavailable = true;
    }
  }

  Future<void> _pushPayload(Map<String, dynamic> payload) async {
    final ctrl = _controller;
    if (ctrl == null || !mounted) return;
    final encoded = jsonEncode(payload);
    try {
      await ctrl.runJavaScript(
        'if(window.__rcReceive){window.__rcReceive($encoded);}',
      );
    } catch (_) {}
  }

  Future<void> _pushDrawerResult(Map<String, dynamic> result) async {
    final ctrl = _controller;
    if (ctrl == null || !mounted) return;
    final encoded = jsonEncode(result);
    try {
      await ctrl.runJavaScript(
        'if(window.__rcDrawerResult){window.__rcDrawerResult($encoded);}',
      );
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final ctrl = _controller;
    if (_unavailable || ctrl == null) {
      return Center(
        key: Key('agent-app-fallback-${widget.pkg.id}'),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            '${widget.pkg.manifest.name}\n（当前无系统 WebView 平台实现，包体已就绪：${widget.pkg.manifest.uiBundle}）',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: c.sec, height: 1.6),
          ),
        ),
      );
    }
    return WebViewWidget(
      key: Key('proapp-sandbox-frame-${widget.pkg.id}'),
      controller: ctrl,
    );
  }
}
