/// Timeline 顶部固件更新 / 旧版关键修复提醒条。
///
/// 与 [QuotaSoftBanner] 保持一致的柔和视觉密度与语义色：
/// - 旧版关键固件（如主控 `< 0.3.20` 或 Wi-Fi `< 0.1.7`）：醒目提醒并显示「一键修复」，不可永久忽略；
/// - 常规新固件：中性卡片提示并显示「立即更新」，可临时忽略至下次新版本出现。
library;

import 'package:flutter/material.dart';

import '../core/store/device_store.dart';
import '../core/theme/tokens.dart';

class FirmwareUpdateBanner extends StatelessWidget {
  const FirmwareUpdateBanner({
    super.key,
    required this.device,
    this.margin = const EdgeInsets.only(bottom: 12),
  });

  final DeviceStore? device;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final dev = device;
    if (dev == null) return const SizedBox.shrink();

    return ListenableBuilder(
      listenable: dev,
      builder: (context, _) {
        if (!dev.showHomeFwBanner) return const SizedBox.shrink();

        final c = context.rc;
        final critical = dev.fwNeedsCriticalRepair;
        final bg = critical
            ? (c.isDark
                  ? c.warn.withValues(alpha: 0.14)
                  : const Color(0xFFFFF8EB))
            : c.card;
        final border = critical
            ? (c.isDark
                  ? c.warn.withValues(alpha: 0.45)
                  : const Color(0xFFF2C97D))
            : c.sep;
        final fg = critical
            ? (c.isDark ? c.warn : const Color(0xFF7A3E00))
            : c.label;

        final summary = dev.fwUpdateSummary;
        final message = critical
            ? '检测到旧版录音卡固件（$summary），建议立即修复以保障上传与原件安全。'
            : '发现新固件可用（$summary），升级前自动只读备份未同步录音。';

        return Padding(
          padding: margin,
          child: Container(
            key: const Key('fw-update-banner'),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: border),
            ),
            child: Row(
              children: [
                Icon(
                  critical
                      ? Icons.warning_amber_rounded
                      : Icons.system_update_rounded,
                  size: 18,
                  color: fg,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    message,
                    style: TextStyle(fontSize: 12, height: 1.45, color: fg),
                  ),
                ),
                const SizedBox(width: 8),
                Material(
                  color: c.label,
                  borderRadius: BorderRadius.circular(999),
                  child: InkWell(
                    key: const Key('fw-banner-action'),
                    borderRadius: BorderRadius.circular(999),
                    onTap: () {
                      dev.openSheet();
                      dev.showView(DeviceView.upg);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      child: Text(
                        critical ? '一键修复' : '立即更新',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: c.onLabel,
                        ),
                      ),
                    ),
                  ),
                ),
                if (!critical) ...[
                  const SizedBox(width: 4),
                  IconButton(
                    key: const Key('fw-banner-dismiss'),
                    tooltip: '暂时忽略',
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 28,
                      minHeight: 28,
                    ),
                    icon: Icon(Icons.close_rounded, size: 16, color: c.sec),
                    onPressed: dev.dismissHomeFwBanner,
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
