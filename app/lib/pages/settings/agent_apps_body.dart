/// Setting → 专业应用管理页 —— 统一管理已安装独立应用包、数据渠道授权、默认首页与包内用户配置。
library;

import 'package:flutter/material.dart';

import '../../core/store/app_store.dart';
import '../../core/theme/tokens.dart';
import '../../services/agent_apps/agent_app_models.dart';
import '../../services/agent_apps/agent_app_store.dart';
import '../../widgets/agent_apps/agent_app_store_sheet.dart';
import '../../widgets/store_scope.dart';

class AgentAppsSettingsBody extends StatefulWidget {
  const AgentAppsSettingsBody({
    super.key,
    required this.pkgStore,
    this.appStore,
  });

  final AgentAppStore pkgStore;
  final AppStore? appStore;

  @override
  State<AgentAppsSettingsBody> createState() => _AgentAppsSettingsBodyState();
}

class _AgentAppsSettingsBodyState extends State<AgentAppsSettingsBody> {
  final Map<String, TextEditingController> _fieldControllers =
      <String, TextEditingController>{};

  @override
  void initState() {
    super.initState();
    widget.pkgStore.ensureLoaded();
    widget.pkgStore.addListener(_onChanged);
  }

  @override
  void dispose() {
    widget.pkgStore.removeListener(_onChanged);
    for (final ctrl in _fieldControllers.values) {
      ctrl.dispose();
    }
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  TextEditingController _controllerFor(
    AgentAppPackage pkg,
    AgentAppUserConfigField field,
    AgentAppInstallState st,
  ) {
    final mapKey = '${pkg.id}::${field.key}';
    final curVal = st.userConfig[field.key] ?? field.defaultValue;
    return _fieldControllers.putIfAbsent(
      mapKey,
      () => TextEditingController(text: curVal),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final appStore = widget.appStore ?? StoreScope.maybeOf(context);
    final installed = widget.pkgStore.installedPackages;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (installed.isEmpty)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: c.card,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: c.sep),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '尚未安装专业应用包',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '安装「销售助手」等官方已审核安装包后，会在时间轴「总结」右侧自动出现独立工作区，宿主只通过受控数据渠道推送合法记录。',
                  style: TextStyle(fontSize: 13, height: 1.5, color: c.sec),
                ),
              ],
            ),
          )
        else
          for (final pkg in installed)
            _buildInstalledCard(context, pkg, appStore),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: c.sep),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '官方已审核应用目录',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: c.label,
                ),
              ),
              const SizedBox(height: 5),
              Text(
                '每个应用包均包含配置清单、云端/AI 提取规则与离线沙箱 H5 本地界面，宿主不硬编码具体行业逻辑。',
                style: TextStyle(fontSize: 12.5, height: 1.5, color: c.sec),
              ),
              const SizedBox(height: 12),
              FilledButton(
                key: const Key('set-proapp-store-btn'),
                onPressed: appStore == null
                    ? null
                    : () => showAgentAppStoreSheet(
                        context,
                        appStore: appStore,
                        pkgStore: widget.pkgStore,
                      ),
                style: FilledButton.styleFrom(
                  backgroundColor: c.label,
                  foregroundColor: c.onLabel,
                  padding: const EdgeInsets.symmetric(vertical: 11),
                ),
                child: const Text('浏览并安装官方应用 ›'),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildInstalledCard(
    BuildContext context,
    AgentAppPackage pkg,
    AppStore? appStore,
  ) {
    final c = context.rc;
    final st = widget.pkgStore.stateFor(pkg.id);
    final isDefault = widget.pkgStore.defaultTimelineAppId == pkg.id;

    return Container(
      key: Key('set-proapp-card-${pkg.id}'),
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(15),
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
                  pkg.manifest.name,
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                    color: c.label,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: st.isActive
                      ? const Color(0xFFECFDF3)
                      : const Color(0xFFFFF7ED),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  st.isActive
                      ? '渠道运行中（已推 ${st.pushedCount} 条）'
                      : (st.authorized ? '已暂停' : '未授权'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: st.isActive
                        ? const Color(0xFF15803D)
                        : const Color(0xFFC2410C),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 5),
          Text(
            '云端处理：${pkg.manifest.cloud.displayEndpoint}\n'
            '本地界面：${pkg.manifest.uiBundle}',
            style: TextStyle(fontSize: 12, height: 1.5, color: c.sec),
          ),
          for (final field in pkg.manifest.userConfigSchema) ...[
            const SizedBox(height: 10),
            Text(
              field.label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: c.label,
              ),
            ),
            const SizedBox(height: 4),
            TextField(
              controller: _controllerFor(pkg, field, st),
              maxLines: field.multiline ? 3 : 1,
              maxLength: field.maxLength,
              style: TextStyle(fontSize: 12.5, color: c.label),
              decoration: InputDecoration(
                hintText: field.hint,
                filled: true,
                fillColor: c.bg,
                contentPadding: const EdgeInsets.all(10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: c.sep),
                ),
              ),
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () {
                  final text = _controllerFor(pkg, field, st).text.trim();
                  if (text.isEmpty) return;
                  widget.pkgStore.saveUserConfig(pkg.id, field.key, text);
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('已保存「${field.label}」')),
                  );
                },
                child: const Text('保存参数'),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (appStore != null)
                FilledButton(
                  onPressed: () {
                    appStore.go(RootTab.timeline);
                    appStore.selectAgentApp(pkg.id);
                  },
                  style: FilledButton.styleFrom(
                    backgroundColor: c.label,
                    foregroundColor: c.onLabel,
                  ),
                  child: const Text('打开应用页 ›'),
                ),
              OutlinedButton(
                onPressed: () =>
                    widget.pkgStore.setDefaultTimelineApp(isDefault ? null : pkg.id),
                child: Text(isDefault ? '已设默认首页 ✓' : '设为默认首页'),
              ),
              OutlinedButton(
                onPressed: () => st.isActive
                    ? widget.pkgStore.setEnabled(pkg.id, false)
                    : widget.pkgStore.authorizeAndInstall(pkg.id),
                child: Text(st.isActive ? '暂停推送' : '恢复推送'),
              ),
              OutlinedButton(
                onPressed: () => widget.pkgStore.uninstall(pkg.id),
                style: OutlinedButton.styleFrom(foregroundColor: c.danger),
                child: const Text('卸载'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
