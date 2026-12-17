/// 外部应用深链拉起抽象（用于微信小程序 URL Scheme 等系统级跳转）。
///
/// 生产实现 [MethodChannelExternalUrlLauncher] 走原生 `com.reai.recordingcard/oauth`
/// 通道的 `openExternalUrl` 方法（iOS `UIApplication.shared.open`、
/// Android `Intent.ACTION_VIEW`）；单测注入 [FakeExternalUrlLauncher]。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 拉起外部应用 URL（如 `weixin://dl/business/?t=...`）。
abstract interface class ExternalUrlLauncher {
  /// 当前平台是否支持拉起外部 URL。
  bool get isSupported;

  /// 尝试拉起外部 URL；系统成功交给目标应用返回 `true`，无法打开或失败返回 `false`。
  Future<bool> launch(Uri url);
}

/// 真实实现：通过原生通道调用系统 URL 打开能力。
class MethodChannelExternalUrlLauncher implements ExternalUrlLauncher {
  const MethodChannelExternalUrlLauncher();

  static const MethodChannel _channel =
      MethodChannel('com.reai.recordingcard/oauth');

  @override
  bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.android);

  @override
  Future<bool> launch(Uri url) async {
    if (!isSupported) return false;
    try {
      final ok = await _channel.invokeMethod<bool>(
        'openExternalUrl',
        {'url': url.toString()},
      );
      return ok ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException catch (e) {
      debugPrint('[auth] 打开外部链接失败: ${e.code} ${e.message}');
      return false;
    }
  }
}

/// 空实现：始终不支持外部拉起（触发降级）。
class UnavailableExternalUrlLauncher implements ExternalUrlLauncher {
  const UnavailableExternalUrlLauncher();

  @override
  bool get isSupported => false;

  @override
  Future<bool> launch(Uri url) async => false;
}

/// 测试实现：记录拉起的 URL 并返回预设结果。
class FakeExternalUrlLauncher implements ExternalUrlLauncher {
  FakeExternalUrlLauncher({
    this.supported = true,
    this.launchResult = true,
    this.onLaunch,
  });

  final bool supported;
  final bool launchResult;
  final Future<bool> Function(Uri url)? onLaunch;

  Uri? lastLaunchedUrl;
  int launchCount = 0;

  @override
  bool get isSupported => supported;

  @override
  Future<bool> launch(Uri url) async {
    launchCount++;
    lastLaunchedUrl = url;
    final handler = onLaunch;
    if (handler != null) {
      return handler(url);
    }
    return launchResult;
  }
}
