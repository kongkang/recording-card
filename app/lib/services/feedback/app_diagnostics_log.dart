/// 全应用使用与报错日志采集器（内存环形缓冲 + 本地轮转落盘 + 自动脱敏）。
///
/// 设计要点：
/// - `install()` 接管 `debugPrint`，自动收集既有的 `[crash]`、`[ble]`、`[card]`、
///   `[device]`、`[watchdog]`、`[asr]`、`[pipeline]` 等关键运行与报错日志；
/// - `logAction()` / `logError()` 供核心交互与异常兜底主动埋点；
/// - 输出前自动脱敏（Bearer Token / access_token / refresh_token / api_key / secret）；
/// - 异步写入 `<AppSupport>/logs/app_diagnostics.log`（超过 512 KB 保留最新 256 KB），
///   重启或崩溃后仍可完整带上历史诊断日志。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/platform/app_info.dart';
import '../../core/platform/crash_guard.dart';
import '../../core/storage/key_value_store.dart';
import '../../core/store/device_store.dart';
import '../auth_service.dart';
import '../transcribe/model_manager_controller.dart';

enum DiagnosticsLogLevel { info, warn, error }

class DiagnosticsLogEntry {
  const DiagnosticsLogEntry({
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
  });

  final DateTime timestamp;
  final DiagnosticsLogLevel level;
  final String tag;
  final String message;

  String formatLine() {
    final ts = timestamp.toIso8601String();
    final lvl = switch (level) {
      DiagnosticsLogLevel.error => 'ERROR',
      DiagnosticsLogLevel.warn => 'WARN',
      DiagnosticsLogLevel.info => 'INFO',
    };
    return '$ts [$lvl] [$tag] $message';
  }
}

class DiagnosticReportSnapshot {
  const DiagnosticReportSnapshot({
    required this.text,
    required this.totalLines,
    required this.errorCount,
    required this.bytes,
    this.lastCrashSummary,
  });

  final String text;
  final int totalLines;
  final int errorCount;
  final int bytes;
  final String? lastCrashSummary;
}

class AppDiagnosticsLog {
  AppDiagnosticsLog({
    Directory? logDirOverride,
    this.maxEntries = 800,
    this.maxDiskBytes = 512 * 1024,
  }) : _logDirOverride = logDirOverride;

  static final AppDiagnosticsLog instance = AppDiagnosticsLog();

  static const String _logFileName = 'app_diagnostics.log';
  final Directory? _logDirOverride;
  final int maxEntries;
  final int maxDiskBytes;

  final ListQueue<DiagnosticsLogEntry> _entries = ListQueue<DiagnosticsLogEntry>();
  final List<String> _pendingDiskLines = <String>[];

  bool _installed = false;
  DebugPrintCallback? _previousDebugPrint;
  bool _inDebugPrintHook = false;
  bool _flushScheduled = false;
  Future<void> _diskChain = Future<void>.value();
  Directory? _resolvedDir;

  static final RegExp _bearerRe = RegExp(
    r'(Bearer\s+)[A-Za-z0-9._\-~+/=]+',
    caseSensitive: false,
  );
  static final RegExp _kvSecretRe = RegExp(
    r'((?:access_token|refresh_token|id_token|api_key|apikey|secret|password|token)["\s:=]+)([^\s,"\}&]+)',
    caseSensitive: false,
  );
  static final RegExp _leadingTagRe = RegExp(r'^\[([a-zA-Z0-9_.-]+)\]\s*(.*)$');

  /// 脱敏敏感凭据，避免日志上传泄露密钥或令牌。
  static String redact(String raw) {
    var out = raw.replaceAll(_bearerRe, r'$1[REDACTED]');
    out = out.replaceAll(_kvSecretRe, r'$1[REDACTED]');
    return out;
  }

  /// 接管全局 `debugPrint` 并预加载持久化历史日志（幂等）。
  void install() {
    if (_installed) return;
    _installed = true;
    _previousDebugPrint = debugPrint;
    debugPrint = _handleDebugPrint;
    if (!Platform.environment.containsKey('FLUTTER_TEST') ||
        _logDirOverride != null) {
      unawaited(loadPersistedTail());
    }
  }

  void _handleDebugPrint(String? message, {int? wrapWidth}) {
    final prev = _previousDebugPrint ?? debugPrintSynchronously;
    prev(message, wrapWidth: wrapWidth);

    if (_inDebugPrintHook || message == null || message.trim().isEmpty) {
      return;
    }
    _inDebugPrintHook = true;
    try {
      _ingestRawDebugMessage(message);
    } finally {
      _inDebugPrintHook = false;
    }
  }

  void _ingestRawDebugMessage(String raw) {
    final clean = redact(raw.trim());
    if (clean.isEmpty) return;

    var tag = 'app';
    var msg = clean;
    final m = _leadingTagRe.firstMatch(clean);
    if (m != null) {
      tag = m.group(1)!.toLowerCase();
      msg = m.group(2)!.trim();
      if (msg.isEmpty) msg = clean;
    }

    final level = _inferLevel(tag, msg);
    _appendEntry(
      DiagnosticsLogEntry(
        timestamp: DateTime.now(),
        level: level,
        tag: tag,
        message: msg,
      ),
    );
  }

  static DiagnosticsLogLevel _inferLevel(String tag, String msg) {
    final low = '$tag $msg'.toLowerCase();
    if (tag == 'crash' ||
        low.contains('exception') ||
        low.contains('error') ||
        low.contains('failed') ||
        low.contains('失败') ||
        low.contains('崩溃') ||
        low.contains('闪退') ||
        low.contains('异常') ||
        low.contains('错误')) {
      return DiagnosticsLogLevel.error;
    }
    if (low.contains('warn') ||
        low.contains('timeout') ||
        low.contains('超时') ||
        low.contains('断连') ||
        low.contains('重试') ||
        low.contains('未授权')) {
      return DiagnosticsLogLevel.warn;
    }
    return DiagnosticsLogLevel.info;
  }

  void logAction(String tag, String message) {
    final clean = redact(message.replaceAll(RegExp(r'\s+'), ' ').trim());
    if (clean.isEmpty) return;
    _appendEntry(
      DiagnosticsLogEntry(
        timestamp: DateTime.now(),
        level: DiagnosticsLogLevel.info,
        tag: tag,
        message: clean,
      ),
    );
  }

  void logWarn(String tag, String message) {
    final clean = redact(message.replaceAll(RegExp(r'\s+'), ' ').trim());
    if (clean.isEmpty) return;
    _appendEntry(
      DiagnosticsLogEntry(
        timestamp: DateTime.now(),
        level: DiagnosticsLogLevel.warn,
        tag: tag,
        message: clean,
      ),
    );
  }

  void logError(
    String tag,
    String message, {
    Object? error,
    StackTrace? stack,
  }) {
    final parts = <String>[message.trim()];
    if (error != null) parts.add('err=$error');
    if (stack != null) {
      final topLines = stack
          .toString()
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .take(6)
          .join(' | ');
      if (topLines.isNotEmpty) parts.add('stack=[$topLines]');
    }
    final clean = redact(parts.join(' ').replaceAll(RegExp(r'\s+'), ' ').trim());
    _appendEntry(
      DiagnosticsLogEntry(
        timestamp: DateTime.now(),
        level: DiagnosticsLogLevel.error,
        tag: tag,
        message: clean,
      ),
    );
  }

  void _appendEntry(DiagnosticsLogEntry entry) {
    _entries.addLast(entry);
    while (_entries.length > maxEntries) {
      _entries.removeFirst();
    }
    if (_logDirOverride != null || !Platform.environment.containsKey('FLUTTER_TEST')) {
      _pendingDiskLines.add(entry.formatLine());
      _scheduleFlush();
    }
  }

  void _scheduleFlush() {
    if (_flushScheduled) return;
    _flushScheduled = true;
    scheduleMicrotask(() {
      _flushScheduled = false;
      final batch = List<String>.from(_pendingDiskLines);
      _pendingDiskLines.clear();
      if (batch.isEmpty) return;
      _diskChain = _diskChain.then((_) => _writeBatch(batch));
    });
  }

  Future<Directory?> _resolveLogDir() async {
    if (_resolvedDir != null) return _resolvedDir;
    if (_logDirOverride != null) {
      if (!_logDirOverride.existsSync()) {
        await _logDirOverride.create(recursive: true);
      }
      _resolvedDir = _logDirOverride;
      return _resolvedDir;
    }
    if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
    try {
      final support = await getApplicationSupportDirectory();
      final dir = Directory('${support.path}/logs');
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
      _resolvedDir = dir;
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeBatch(List<String> lines) async {
    try {
      final dir = await _resolveLogDir();
      if (dir == null) return;
      final file = File('${dir.path}/$_logFileName');
      final payload = '${lines.join('\n')}\n';
      await file.writeAsString(payload, mode: FileMode.append, flush: false);
      final size = await file.length();
      if (size > maxDiskBytes) {
        final bytes = await file.readAsBytes();
        final keepFrom = (bytes.length - (maxDiskBytes ~/ 2)).clamp(0, bytes.length);
        var sliceStart = keepFrom;
        while (sliceStart < bytes.length && bytes[sliceStart] != 0x0A) {
          sliceStart++;
        }
        if (sliceStart < bytes.length) sliceStart++;
        await file.writeAsBytes(bytes.sublist(sliceStart), flush: true);
      }
    } catch (_) {
      // 写盘失败绝不影响主业务
    }
  }

  Future<void> flush() async {
    if (_pendingDiskLines.isNotEmpty) {
      final batch = List<String>.from(_pendingDiskLines);
      _pendingDiskLines.clear();
      _diskChain = _diskChain.then((_) => _writeBatch(batch));
    }
    await _diskChain;
  }

  Future<void> loadPersistedTail() async {
    try {
      final dir = await _resolveLogDir();
      if (dir == null) return;
      final file = File('${dir.path}/$_logFileName');
      if (!file.existsSync()) return;
      final text = await file.readAsString();
      final lines = text
          .split('\n')
          .map((l) => l.trimRight())
          .where((l) => l.isNotEmpty)
          .toList();
      final tail = lines.length > maxEntries
          ? lines.sublist(lines.length - maxEntries)
          : lines;
      final parsed = <DiagnosticsLogEntry>[];
      for (final line in tail) {
        final m = RegExp(
          r'^(\S+)\s+\[(INFO|WARN|ERROR)\]\s+\[([^\]]+)\]\s*(.*)$',
        ).firstMatch(line);
        if (m == null) continue;
        final ts = DateTime.tryParse(m.group(1)!) ?? DateTime.now();
        final lvl = switch (m.group(2)) {
          'ERROR' => DiagnosticsLogLevel.error,
          'WARN' => DiagnosticsLogLevel.warn,
          _ => DiagnosticsLogLevel.info,
        };
        parsed.add(
          DiagnosticsLogEntry(
            timestamp: ts,
            level: lvl,
            tag: m.group(3)!,
            message: m.group(4)!,
          ),
        );
      }
      if (parsed.isNotEmpty) {
        final existing = List<DiagnosticsLogEntry>.from(_entries);
        _entries.clear();
        for (final e in [...parsed, ...existing]) {
          _entries.addLast(e);
          while (_entries.length > maxEntries) {
            _entries.removeFirst();
          }
        }
      }
    } catch (_) {
      // 忽略损坏日志
    }
  }

  List<DiagnosticsLogEntry> get entries => List.unmodifiable(_entries);

  int get errorCount =>
      _entries.where((e) => e.level == DiagnosticsLogLevel.error).length;

  Future<DiagnosticReportSnapshot> buildDiagnosticReport({
    DeviceStore? device,
    AuthService? auth,
    ModelManagerController? modelManager,
    KeyValueStore? crashStore,
  }) async {
    if (_entries.isEmpty &&
        (_logDirOverride != null || !Platform.environment.containsKey('FLUTTER_TEST'))) {
      await loadPersistedTail();
    }

    final version = await appVersion();
    CrashRecord? lastCrash;
    try {
      lastCrash = await readLastCrash(store: crashStore);
    } catch (_) {
      lastCrash = null;
    }

    final buf = StringBuffer();
    buf.writeln('=== 录音卡诊断报告 ===');
    buf.writeln('生成时间: ${DateTime.now().toIso8601String()}');
    buf.writeln('应用版本: $version');
    buf.writeln(
      '系统平台: ${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
    );
    if (auth != null) {
      final acct = auth.isSignedIn
          ? (auth.session?.account ?? '已登录')
          : '未登录';
      buf.writeln('登录状态: $acct');
    }
    if (device != null) {
      final devName = device.connectedDisplayName.trim();
      final connected = device.isConnected
          ? '${device.activeKind.displayModel}${devName.isEmpty ? "" : " ($devName)"}'
          : '未连接';
      buf.writeln('硬件连接: $connected');
      final bat = device.batteryKnown ? '${device.battery}%' : '-';
      final fw = device.fwVersion.isEmpty ? '-' : device.fwVersion;
      buf.writeln(
        '设备状态: 电量=$bat 固件=$fw 录音中=${device.isRecording}',
      );
    }
    if (modelManager != null) {
      buf.writeln('转写引擎: ${modelManager.effectiveAsrMode}');
    }
    if (lastCrash != null) {
      buf.writeln('');
      buf.writeln('--- 最近异常记录 ---');
      buf.writeln(
        '${lastCrash.time.toIso8601String()} ${redact(lastCrash.summary)}',
      );
      if (lastCrash.stack != null && lastCrash.stack!.isNotEmpty) {
        buf.writeln(redact(lastCrash.stack!));
      }
    }

    final snapshot = List<DiagnosticsLogEntry>.from(_entries);
    final errors = snapshot
        .where((e) => e.level == DiagnosticsLogLevel.error)
        .toList();
    if (errors.isNotEmpty) {
      buf.writeln('');
      buf.writeln('--- 最近报错摘要 (${errors.length} 条) ---');
      final recentErrs = errors.length > 30
          ? errors.sublist(errors.length - 30)
          : errors;
      for (final e in recentErrs) {
        buf.writeln(e.formatLine());
      }
    }

    buf.writeln('');
    buf.writeln('--- 最近运行与操作日志 (${snapshot.length} 条) ---');
    if (snapshot.isEmpty) {
      buf.writeln('(暂无操作或报错日志)');
    } else {
      for (final e in snapshot) {
        buf.writeln(e.formatLine());
      }
    }

    final text = buf.toString();
    final bytes = utf8.encode(text).length;
    return DiagnosticReportSnapshot(
      text: text,
      totalLines: snapshot.length,
      errorCount: errors.length + (lastCrash != null ? 1 : 0),
      bytes: bytes,
      lastCrashSummary: lastCrash == null ? null : redact(lastCrash.summary),
    );
  }

  @visibleForTesting
  Future<void> resetForTest() async {
    _entries.clear();
    _pendingDiskLines.clear();
    _resolvedDir = null;
    if (_installed && _previousDebugPrint != null) {
      debugPrint = _previousDebugPrint!;
    }
    _installed = false;
    _previousDebugPrint = null;
  }
}
