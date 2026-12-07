/// 官方已审核 Agent-App 安装目录弹窗 —— 从时间轴「+ 应用」或设置打开。
///
/// 展示逻辑：
/// - 列表视图：只列官方已审核应用包（如「销售助手」「客户沟通与会议纪要」）；
/// - 详情检查视图：分三层明示 `manifest.json` 数据渠道范围、`cloud` 处理方式与 `ui/index.html` 沙箱权限，
///   确认安装后自动挂载到时间轴「总结」右侧并立即切入使用。
library;

import 'package:flutter/material.dart';

import '../../core/store/app_store.dart';
import '../../core/theme/tokens.dart';
import '../../services/agent_apps/agent_app_data_channel.dart';
import '../../services/agent_apps/agent_app_models.dart';
import '../../services/agent_apps/agent_app_store.dart';

Future<void> showAgentAppStoreSheet(
  BuildContext context, {
  required AppStore appStore,
  required AgentAppStore pkgStore,
  String? initialPkgId,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _AgentAppStoreSheetBody(
      appStore: appStore,
      pkgStore: pkgStore,
      initialPkgId: initialPkgId,
    ),
  );
}

class _AgentAppStoreSheetBody extends StatefulWidget {
  const _AgentAppStoreSheetBody({
    required this.appStore,
    required this.pkgStore,
    this.initialPkgId,
  });

  final AppStore appStore;
  final AgentAppStore pkgStore;
  final String? initialPkgId;

  @override
  State<_AgentAppStoreSheetBody> createState() =>
      _AgentAppStoreSheetBodyState();
}

class _AgentAppStoreSheetBodyState extends State<_AgentAppStoreSheetBody> {
  String? _inspectId;
  final AgentAppDataChannel _channel = AgentAppDataChannel();

  @override
  void initState() {
    super.initState();
    _inspectId = widget.initialPkgId;
  }

  Future<void> _installAndOpen(AgentAppPackage pkg) async {
    final pushed = _channel
        .buildAuthorizedRecords(widget.appStore, pkg)
        .length;
    await widget.pkgStore.authorizeAndInstall(pkg.id, pushedCount: pushed);
    if (!mounted) return;
    Navigator.of(context).pop();
    widget.appStore.selectAgentApp(pkg.id);
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text('已安装「${pkg.manifest.name}」到时间轴')),
      );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final bottomPad = MediaQuery.paddingOf(context).bottom;
    final catalog = widget.pkgStore.catalogPackages;
    final inspectPkg = _inspectId != null
        ? widget.pkgStore.packageById(_inspectId!)
        : null;

    return Container(
      key: const Key('proapp-store-sheet'),
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.84,
      ),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      ),
      padding: EdgeInsets.fromLTRB(20, 10, 20, 20 + bottomPad),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: c.ax,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      inspectPkg != null
                          ? '安装包详情 · ${inspectPkg.manifest.name}'
                          : '官方已审核 Agent App',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: c.label,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      inspectPkg != null
                          ? 'v${inspectPkg.manifest.version} · ${inspectPkg.manifest.author}'
                          : '每个安装包内含数据渠道配置、云端/AI 规则与本地沙箱界面；安装后挂在「总结」右侧',
                      style: TextStyle(fontSize: 12, color: c.sec),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: Icon(Icons.close, color: c.sec),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Flexible(
            child: SingleChildScrollView(
              child: inspectPkg != null
                  ? _buildInspect(context, inspectPkg)
                  : Column(
                      children: [
                        for (final pkg in catalog) _buildCard(context, pkg),
                      ],
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCard(BuildContext context, AgentAppPackage pkg) {
    final c = context.rc;
    final installed = widget.pkgStore.isInstalled(pkg.id);
    return Container(
      key: Key('store-pkg-${pkg.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: c.sep),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      pkg.manifest.name,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: c.label,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEEF5FF),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: const Color(0xFFC2DBFF)),
                      ),
                      child: const Text(
                        '官方已审核',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF0F4C81),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Text(
                  pkg.manifest.tagline,
                  style: TextStyle(fontSize: 12.5, height: 1.45, color: c.sec),
                ),
              ],
            ),
          ),
          const SizedBox(width: 10),
          installed
              ? OutlinedButton(
                  key: Key('store-open-${pkg.id}'),
                  onPressed: () {
                    Navigator.of(context).pop();
                    widget.appStore.selectAgentApp(pkg.id);
                  },
                  style: OutlinedButton.styleFrom(
                    foregroundColor: c.label,
                    side: BorderSide(color: c.sep),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  child: const Text('打开'),
                )
              : FilledButton(
                  key: Key('store-inspect-${pkg.id}'),
                  onPressed: () => setState(() => _inspectId = pkg.id),
                  style: FilledButton.styleFrom(
                    backgroundColor: c.label,
                    foregroundColor: c.onLabel,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
                  child: const Text('查看安装'),
                ),
        ],
      ),
    );
  }

  Widget _buildInspect(BuildContext context, AgentAppPackage pkg) {
    final c = context.rc;
    final installed = widget.pkgStore.isInstalled(pkg.id);

    Widget layerBox(String title, String body) => Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(11),
      decoration: BoxDecoration(
        color: c.bg,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w700,
              color: c.label,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            body,
            style: TextStyle(fontSize: 12, height: 1.5, color: c.sec),
          ),
        ],
      ),
    );

    return Column(
      key: const Key('proapp-pkg-inspect'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        layerBox(
          '① 宿主数据渠道配置（manifest.json）',
          '· 包 ID：${pkg.manifest.packageId}\n'
              '· 读取范围：${pkg.manifest.dataChannel.scope == 'all_valid' ? '全部有效非媒体对话' : pkg.manifest.dataChannel.scope}\n'
              '· 允许字段：${pkg.manifest.dataChannel.fields.join(', ')}',
        ),
        layerBox(
          '② 云端 / 模型处理声明（cloud）',
          pkg.manifest.cloud.displayEndpoint,
        ),
        layerBox(
          '③ 本地离线沙箱界面（ui/index.html）',
          '· 资源入口：${pkg.manifest.uiBundle}\n'
              '· 白名单 Bridge：${pkg.manifest.bridgePermissions.join(' · ')}',
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: () => setState(() => _inspectId = null),
                style: OutlinedButton.styleFrom(
                  foregroundColor: c.label,
                  side: BorderSide(color: c.sep),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                child: const Text('‹ 返回目录'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              flex: 2,
              child: FilledButton(
                key: const Key('proapp-store-install-btn'),
                onPressed: () => installed
                    ? () {
                        Navigator.of(context).pop();
                        widget.appStore.selectAgentApp(pkg.id);
                      }()
                    : _installAndOpen(pkg),
                style: FilledButton.styleFrom(
                  backgroundColor: c.label,
                  foregroundColor: c.onLabel,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                ),
                child: Text(installed ? '已安装 · 直接打开 ›' : '同意授权并安装'),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
