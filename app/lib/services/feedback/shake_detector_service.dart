/// 摇一摇快速反馈监听服务（跨平台桥接 + 单测可注入）。
library;

import 'dart:async';

import 'package:flutter/services.dart';

abstract interface class ShakeBackend {
  Future<bool> start(VoidCallback onShake);
  Future<void> stop();
  void dispose();
}

class PlatformShakeBackend implements ShakeBackend {
  PlatformShakeBackend({
    MethodChannel channel = const MethodChannel('com.reai.recordingcard/shake'),
  }) : _channel = channel;

  final MethodChannel _channel;
  VoidCallback? _onShake;

  @override
  Future<bool> start(VoidCallback onShake) async {
    _onShake = onShake;
    _channel.setMethodCallHandler(_handleIncoming);
    try {
      final available = await _channel.invokeMethod<bool>('start');
      return available ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> _handleIncoming(MethodCall call) async {
    if (call.method == 'onShake') {
      _onShake?.call();
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // ignore in test/desktop
    } on PlatformException {
      // ignore
    }
  }

  @override
  void dispose() {
    _onShake = null;
    _channel.setMethodCallHandler(null);
  }
}

class ShakeDetectorService {
  ShakeDetectorService({ShakeBackend? backend})
    : _backend = backend ?? PlatformShakeBackend();

  final ShakeBackend _backend;
  bool _started = false;
  bool _disposed = false;

  bool get isRunning => _started && !_disposed;

  Future<bool> start(VoidCallback onShake) async {
    if (_disposed) return false;
    _started = true;
    return _backend.start(() {
      if (!_disposed && _started) {
        onShake();
      }
    });
  }

  Future<void> stop() async {
    _started = false;
    await _backend.stop();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _started = false;
    _backend.dispose();
  }
}
