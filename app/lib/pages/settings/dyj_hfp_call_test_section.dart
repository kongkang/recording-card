/// 开发者设置 → 额外测试功能：点一机 V1 蓝牙接听电话与离线语音应答实测面板。
///
/// 双重门控：仅在「版本」连点 7 次进入开发者设置，且手动开启本默认关闭的开关后才展示与响应操作；
/// 日常使用保持关闭，不主动下发任何 HFP 激活指令，也不改动现有硬件蓝牙角色。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/device/card_gateway.dart';
import '../../core/store/agent_config_store.dart';
import '../../core/store/device_store.dart';
import '../../core/theme/tokens.dart';
import '../../widgets/rc_switch.dart';

class DyjHfpCallTestDevSection extends StatefulWidget {
  const DyjHfpCallTestDevSection({
    super.key,
    required this.config,
    this.device,
  });

  final AgentConfigStore config;
  final DeviceStore? device;

  @override
  State<DyjHfpCallTestDevSection> createState() =>
      _DyjHfpCallTestDevSectionState();
}

class _DyjHfpCallTestDevSectionState extends State<DyjHfpCallTestDevSection> {
  bool _busy = false;
  Map<String, dynamic>? _status;
  String? _notice;
  bool _isError = false;

  bool get _isDyjConnected {
    final dev = widget.device;
    return dev != null && dev.isConnected && dev.activeKind == DeviceKind.dyjV1;
  }

  String _friendlyError(Object err) {
    final raw = err.toString();
    if (raw.contains('unknown') || raw.contains('1001')) {
      return '当前点一机固件版本暂不支持 HFP 实验命令，请升级至 ≥ 0.8.16 后重试。';
    }
    return raw.replaceFirst(RegExp(r'^Exception:\s*'), '');
  }

  Future<void> _toggleFeature(bool next) async {
    if (_busy) return;
    await widget.config.setDyjHfpCallTestEnabled(next);
    if (!next) {
      if (_isDyjConnected) {
        setState(() => _busy = true);
        try {
          final res = await widget.device!.gateway.dyjHfpDisable();
          if (!mounted) return;
          setState(() {
            _status = res;
            _notice = '已关闭测试功能并恢复设备默认蓝牙';
            _isError = false;
          });
        } catch (e) {
          if (!mounted) return;
          setState(() {
            _notice = '测试功能已关闭；恢复设备默认蓝牙失败：${_friendlyError(e)}';
            _isError = true;
          });
        } finally {
          if (mounted) setState(() => _busy = false);
        }
      } else if (mounted) {
        setState(() {
          _status = null;
          _notice = null;
          _isError = false;
        });
      }
    }
  }

  Future<void> _runCommand(
    String successNotice,
    Future<Map<String, dynamic>> Function(CardGateway gw) op, {
    bool refreshAfter = false,
  }) async {
    if (!_isDyjConnected || _busy) return;
    setState(() {
      _busy = true;
      _notice = null;
      _isError = false;
    });
    try {
      final gw = widget.device!.gateway;
      final res = await op(gw);
      final latest = refreshAfter ? await gw.dyjHfpStatus() : res;
      if (!mounted) return;
      setState(() {
        _status = latest;
        _notice = successNotice;
        _isError = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _notice = _friendlyError(e);
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final listenable = widget.device == null
        ? widget.config
        : Listenable.merge([widget.config, widget.device!]);

    return ListenableBuilder(
      listenable: listenable,
      builder: (context, _) {
        final enabled = widget.config.dyjHfpCallTestEnabled;
        final dev = widget.device;
        final dyjReady = _isDyjConnected;
        final hwLabel = dev == null
            ? '未挂载设备管理'
            : !dev.isConnected
            ? '未连接硬件'
            : dev.activeKind == DeviceKind.dyjV1
            ? '已连接点一机 V1：${dev.connectedDisplayName}'
            : '当前连接设备为 ${dev.activeModelLabel}（仅点一机 V1 支持）';

        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 8),
              child: Text(
                '额外测试功能 · 点一机 V1 蓝牙接听电话（实验）',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.sec,
                ),
              ),
            ),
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
                  InkWell(
                    key: const Key('dev-dyj-hfp-test-switch'),
                    borderRadius: BorderRadius.circular(8),
                    onTap: _busy ? null : () => unawaited(_toggleFeature(!enabled)),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '开启点一机 V1 蓝牙接听电话测试',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: c.label,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  '默认关闭，平时请勿开启；仅用于点一机 V1（固件 ≥ 0.8.16）蓝牙免提接听与离线语音应答实测。',
                                  style: TextStyle(
                                    fontSize: 12,
                                    height: 1.45,
                                    color: c.sec,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          RCSwitch(on: enabled, busy: _busy),
                        ],
                      ),
                    ),
                  ),
                  if (enabled) ...[
                    const SizedBox(height: 12),
                    Divider(height: 1, color: c.sep),
                    const SizedBox(height: 12),
                    Container(
                      key: const Key('dev-dyj-hfp-test-panel'),
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: c.bg,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: c.sep),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            hwLabel,
                            key: const Key('dev-dyj-hfp-hw-label'),
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: dyjReady ? c.okInk : c.warn,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              FilledButton(
                                key: const Key('dev-dyj-hfp-enable-btn'),
                                onPressed: dyjReady && !_busy
                                    ? () => unawaited(
                                        _runCommand(
                                          '已开启设备 HFP 接听模式（开放经典蓝牙配对 5 分钟）',
                                          (gw) => gw.dyjHfpEnable(
                                            autoAnswer: true,
                                            discoverableSec: 300,
                                          ),
                                        ),
                                      )
                                    : null,
                                child: const Text('开启设备 HFP 接听模式（开放配对 5 分钟）'),
                              ),
                              OutlinedButton(
                                key: const Key('dev-dyj-hfp-disable-btn'),
                                onPressed: dyjReady && !_busy
                                    ? () => unawaited(
                                        _runCommand(
                                          '已关闭 HFP 测试模式并恢复设备默认蓝牙',
                                          (gw) => gw.dyjHfpDisable(),
                                        ),
                                      )
                                    : null,
                                child: const Text('关闭并恢复默认蓝牙'),
                              ),
                              OutlinedButton(
                                key: const Key('dev-dyj-hfp-refresh-btn'),
                                onPressed: dyjReady && !_busy
                                    ? () => unawaited(
                                        _runCommand(
                                          '状态已刷新',
                                          (gw) => gw.dyjHfpStatus(),
                                        ),
                                      )
                                    : null,
                                child: const Text('刷新状态'),
                              ),
                              OutlinedButton(
                                key: const Key('dev-dyj-hfp-discoverable-btn'),
                                onPressed: dyjReady && !_busy
                                    ? () => unawaited(
                                        _runCommand(
                                          '已延长经典蓝牙可发现 5 分钟',
                                          (gw) => gw.dyjHfpDiscoverable(
                                            durationSec: 300,
                                          ),
                                          refreshAfter: true,
                                        ),
                                      )
                                    : null,
                                child: const Text('延长配对可发现 5 分钟'),
                              ),
                              OutlinedButton(
                                key: const Key('dev-dyj-hfp-speak-btn'),
                                onPressed: dyjReady && !_busy
                                    ? () => unawaited(
                                        _runCommand(
                                          '已下发测试语音播报指令',
                                          (gw) => gw.dyjHfpSpeak(
                                            '你好，点一机蓝牙通话通道正常',
                                          ),
                                        ),
                                      )
                                    : null,
                                child: const Text('播报测试语音'),
                              ),
                            ],
                          ),
                          if (_notice != null) ...[
                            const SizedBox(height: 10),
                            Text(
                              _notice!,
                              key: const Key('dev-dyj-hfp-notice'),
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.4,
                                color: _isError ? c.danger : c.okInk,
                              ),
                            ),
                          ],
                          if (_status != null) ...[
                            const SizedBox(height: 10),
                            _HfpStatusReadout(status: _status!),
                          ],
                          const SizedBox(height: 10),
                          Text(
                            '明日实测步骤：\n'
                            '1. 在首页连接点一机 V1（固件 ≥ 0.8.16）；\n'
                            '2. 点击「开启设备 HFP 接听模式（开放配对 5 分钟）」；\n'
                            '3. 在手机「设置 → 蓝牙」中搜索并配对点一机经典蓝牙（DYJ_xxx）；\n'
                            '4. 用另一部手机拨打该手机来电，点一机将自动接听并将对方语音回读「我听到了xxx内容」；\n'
                            '5. 测试完成后点击「关闭并恢复默认蓝牙」，或关闭上方开关。',
                            style: TextStyle(
                              fontSize: 11.5,
                              height: 1.45,
                              color: c.sec,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _HfpStatusReadout extends StatelessWidget {
  const _HfpStatusReadout({required this.status});

  final Map<String, dynamic> status;

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final enabled = status['enabled'] == true;
    final scoActive = status['scoActive'] == true;
    final ttsReady = status['ttsModelReady'] == true;
    final asrReady = status['asrModelReady'] == true;
    final btName = (status['btName'] as String?) ?? '';
    final btAddr = (status['btAddress'] as String?) ?? '';
    final devs = (status['connectedDevices'] as List?)
            ?.map((e) => e.toString())
            .toList() ??
        const <String>[];
    final lastHeard = (status['lastHeard'] as String?) ?? '';
    final lastReply = (status['lastReply'] as String?) ?? '';
    final lastError = (status['lastError'] as String?) ?? '';

    return Container(
      key: const Key('dev-dyj-hfp-status-box'),
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.sep),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'HFP 模式：${enabled ? '已开启' : '已关闭'} · SCO 通话音频：${scoActive ? '连接中' : '未建链'}',
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: c.label,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '经典蓝牙：${btName.isEmpty ? '未知' : btName}${btAddr.isEmpty ? '' : ' ($btAddr)'}\n'
            '已连接手机：${devs.isEmpty ? '暂无' : devs.join('、')}\n'
            '离线模型：ASR ${asrReady ? '就绪' : '未加载'} / TTS ${ttsReady ? '就绪' : '未就绪（需预置模型或仅记录识别文本）'}'
            '${lastHeard.isEmpty ? '' : '\n最近识别：$lastHeard'}'
            '${lastReply.isEmpty ? '' : '\n最近应答：$lastReply'}'
            '${lastError.isEmpty ? '' : '\n异常：$lastError'}',
            style: TextStyle(fontSize: 11.5, height: 1.45, color: c.sec),
          ),
        ],
      ),
    );
  }
}
