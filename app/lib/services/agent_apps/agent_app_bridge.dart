/// 沙箱 H5 与宿主容器之间的白名单 JS Bridge 校验与分发器。
///
/// 安全约束：
/// - 仅接收来自 `RCBridge` 的合法 JSON 字符串消息；
/// - 每条动作必须命中安装包 `manifest.bridgePermissions` 白名单，越权调用直接拒绝；
/// - 不暴露本地文件路径、OAuth token 或数据库句柄。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'agent_app_models.dart';

class AgentAppBridgeHandler {
  const AgentAppBridgeHandler({
    required this.pkg,
    this.onReady,
    this.onOpenRecording,
    this.onPlayAudio,
    this.onCopyText,
    this.onShareText,
    this.onSaveState,
    this.onSaveUserConfig,
    this.onRequestExtract,
    this.onToast,
    this.onOpenDrawer,
    this.onCloseDrawer,
  });

  final AgentAppPackage pkg;
  final FutureOr<void> Function()? onReady;
  final FutureOr<void> Function(String recordingId, int? startSec)?
  onOpenRecording;
  final FutureOr<void> Function(
    String recordingId,
    int startSec,
    String title,
  )?
  onPlayAudio;
  final FutureOr<void> Function(String text)? onCopyText;
  final FutureOr<void> Function(String text)? onShareText;
  final FutureOr<void> Function(Map<String, dynamic> state)? onSaveState;
  final FutureOr<void> Function(String key, String value)? onSaveUserConfig;
  final FutureOr<void> Function(bool force)? onRequestExtract;
  final FutureOr<void> Function(String text)? onToast;
  final FutureOr<void> Function(Map<String, dynamic> spec)? onOpenDrawer;
  final FutureOr<void> Function()? onCloseDrawer;

  /// 解析并校验单条 Bridge 消息；返回是否成功通过白名单并被分发处理。
  Future<bool> handleMessage(String rawJson) async {
    Map<String, dynamic> msg;
    try {
      final decoded = jsonDecode(rawJson);
      if (decoded is! Map) return false;
      msg = decoded.cast<String, dynamic>();
    } catch (_) {
      return false;
    }

    final type = '${msg['type'] ?? ''}'.trim();
    if (type.isEmpty || !pkg.manifest.bridgePermissions.contains(type)) {
      debugPrint('[AgentAppBridge] blocked unauthorized call: $type');
      return false;
    }

    switch (type) {
      case 'rc:ready':
        await onReady?.call();
        return true;
      case 'rc:openRecording':
        final rid = '${msg['recordingId'] ?? ''}'.trim();
        if (rid.isEmpty) return false;
        final sec = (msg['startSec'] as num?)?.toInt();
        await onOpenRecording?.call(rid, sec);
        return true;
      case 'rc:playAudio':
        final rid = '${msg['recordingId'] ?? ''}'.trim();
        if (rid.isEmpty) return false;
        final sec = (msg['startSec'] as num?)?.toInt() ?? 0;
        final title = '${msg['title'] ?? ''}'.trim();
        await onPlayAudio?.call(rid, sec < 0 ? 0 : sec, title);
        return true;
      case 'rc:copyText':
        final text = '${msg['text'] ?? ''}';
        if (text.isEmpty) return false;
        await onCopyText?.call(text);
        return true;
      case 'rc:shareText':
        final text = '${msg['text'] ?? ''}';
        if (text.isEmpty) return false;
        await onShareText?.call(text);
        return true;
      case 'rc:saveState':
        final rawState = msg['state'];
        if (rawState is! Map) return false;
        await onSaveState?.call(rawState.cast<String, dynamic>());
        return true;
      case 'rc:saveUserConfig':
        final key = '${msg['key'] ?? ''}'.trim();
        if (key.isEmpty) return false;
        final val = '${msg['value'] ?? ''}';
        await onSaveUserConfig?.call(key, val);
        return true;
      case 'rc:requestExtract':
        await onRequestExtract?.call(msg['force'] == true);
        return true;
      case 'rc:toast':
        final text = '${msg['text'] ?? ''}'.trim();
        if (text.isEmpty) return false;
        await onToast?.call(text);
        return true;
      case 'rc:openDrawer':
        final title = '${msg['title'] ?? ''}'.trim();
        final drawerId = '${msg['drawerId'] ?? ''}'.trim();
        if (title.isEmpty && drawerId.isEmpty) return false;
        await onOpenDrawer?.call(msg);
        return true;
      case 'rc:closeDrawer':
        await onCloseDrawer?.call();
        return true;
      default:
        return false;
    }
  }
}
