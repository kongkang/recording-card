/// 固件升级 / 备份 / 同步异常自动脱敏诊断上报器。
///
/// 设计约束：
/// - 尊重用户开关 `autoUploadDiagnostics` 与隐私硬边界 `localOnlyMode`（任一阻断即静默跳过）；
/// - 仅上报脱敏运行日志、固件版本、设备品类与错误摘要，绝不上传原始音频或转写文本；
/// - 24 小时内同指纹去重，单设备 24 小时上限 5 条，避免刷屏与耗电。
library;

import 'dart:convert';
import 'dart:io';

import '../../core/platform/app_info.dart';
import '../../core/storage/key_value_store.dart';
import '../../core/store/agent_config_store.dart';
import '../../core/store/device_store.dart';
import '../auth_service.dart';
import '../net/model_gateway.dart';
import '../transcribe/model_manager_controller.dart';
import 'app_diagnostics_log.dart';
import 'feedback_api_client.dart';

class AutoDiagnosticsReporter {
  AutoDiagnosticsReporter({
    FeedbackApiClient? apiClient,
    AppDiagnosticsLog? diagnosticsLog,
    KeyValueStore? prefs,
    DateTime Function()? clock,
    bool? enabledInTestOverride,
  }) : _apiClient = apiClient,
       _diagnosticsLog = diagnosticsLog ?? AppDiagnosticsLog.instance,
       _prefs = prefs,
       _clock = clock ?? DateTime.now,
       _enabledInTestOverride = enabledInTestOverride;

  static const Duration dedupWindow = Duration(hours: 24);
  static const int maxReportsPerDay = 5;
  static const String historyStorageKey = 'rc_auto_diag_history_v1';

  final FeedbackApiClient? _apiClient;
  final AppDiagnosticsLog _diagnosticsLog;
  final KeyValueStore? _prefs;
  final DateTime Function() _clock;
  final bool? _enabledInTestOverride;

  final List<({String fingerprint, int epochMs})> _memHistory = [];

  static String _normalizeErrorKey(String raw) {
    final redacted = AppDiagnosticsLog.redact(raw).toLowerCase();
    final collapsed = redacted
        .replaceAll(RegExp(r'\b\d+\b'), '#')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return collapsed.length > 120 ? collapsed.substring(0, 120) : collapsed;
  }

  Future<List<({String fingerprint, int epochMs})>> _loadHistory(
    DateTime now,
  ) async {
    final cutoffMs = now.subtract(dedupWindow).millisecondsSinceEpoch;
    List<({String fingerprint, int epochMs})> loaded;
    if (_prefs != null) {
      loaded = [];
      try {
        final raw = await _prefs.getString(historyStorageKey);
        if (raw != null && raw.isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is List) {
            for (final item in decoded) {
              if (item is Map<String, dynamic>) {
                final fp = item['fp'];
                final ts = item['ts'];
                if (fp is String && ts is num) {
                  loaded.add((fingerprint: fp, epochMs: ts.toInt()));
                }
              }
            }
          }
        }
      } on Object {
        loaded = List.from(_memHistory);
      }
    } else {
      loaded = List.from(_memHistory);
    }
    return loaded.where((e) => e.epochMs >= cutoffMs).toList();
  }

  Future<void> _saveHistory(
    List<({String fingerprint, int epochMs})> items,
  ) async {
    _memHistory
      ..clear()
      ..addAll(items);
    if (_prefs != null) {
      try {
        final encoded = jsonEncode([
          for (final item in items) {'fp': item.fingerprint, 'ts': item.epochMs},
        ]);
        await _prefs.setString(historyStorageKey, encoded);
      } on Object {
        // 落盘失败仍保留内存去重，不抛异常
      }
    }
  }

  Future<bool> reportFailure({
    required String category,
    required String errorSummary,
    required AgentConfigStore? agentConfig,
    DeviceStore? device,
    AuthService? auth,
    ModelManagerController? modelManager,
    ModelGateway? modelGateway,
    KeyValueStore? crashStore,
    int? elapsedMs,
    Map<String, Object?> extra = const {},
  }) async {
    if (agentConfig?.autoUploadDiagnostics == false) return false;
    if (agentConfig?.localOnlyMode == true) return false;
    if (Platform.environment.containsKey('FLUTTER_TEST') &&
        _enabledInTestOverride != true &&
        _apiClient == null) {
      return false;
    }

    final now = _clock();
    final kindCode = device?.activeKind.code ?? 'none';
    final fwCode = device?.fwVersionCode ?? 0;
    final wifiCode = device?.wifiVersionCode ?? 0;
    final fingerprint =
        '$category|$kindCode|$fwCode|$wifiCode|${_normalizeErrorKey(errorSummary)}';

    final history = await _loadHistory(now);
    if (history.length >= maxReportsPerDay) return false;
    if (history.any((e) => e.fingerprint == fingerprint)) return false;

    final safeSummary = AppDiagnosticsLog.redact(errorSummary.trim());
    final snapshot = await _diagnosticsLog.buildDiagnosticReport(
      device: device,
      auth: auth,
      modelManager: modelManager,
      crashStore: crashStore,
    );
    final header = StringBuffer()
      ..writeln('[auto_diag] category=$category')
      ..writeln('[auto_diag] error=$safeSummary')
      ..writeln('[auto_diag] fwCode=$fwCode wifiCode=$wifiCode');
    if (elapsedMs != null) {
      header.writeln('[auto_diag] elapsedMs=$elapsedMs');
    }
    if (extra.isNotEmpty) {
      header.writeln(
        '[auto_diag] extra=${AppDiagnosticsLog.redact(jsonEncode(extra))}',
      );
    }
    final logsText = '$header\n${snapshot.text}';

    final version = await appVersion();
    final hardwareInfo = [
      'kind=$kindCode',
      'fw=${device?.fwVersion ?? ''}',
      'fwCode=$fwCode',
      'wifi=${device?.wifiVersion ?? ''}',
      'wifiCode=$wifiCode',
      if (device != null && device.batteryKnown) 'batt=${device.battery}%',
      if (device != null) 'charging=${device.isCharging}',
      if (modelGateway != null) 'cloud=configured',
    ].join('; ');

    final client = _apiClient ?? FeedbackApiClient();
    final res = await client.submit(
      FeedbackSubmitRequest(
        type: FeedbackType.bug,
        triggerSource: FeedbackTriggerSource.autoDiag,
        title: '[自动诊断] $category'.length > 180
            ? '[自动诊断] $category'.substring(0, 180)
            : '[自动诊断] $category',
        description: safeSummary,
        transcript: '',
        contact: '',
        userAccount: auth?.isSignedIn == true ? (auth?.session?.account ?? '') : '',
        platform: Platform.operatingSystem,
        appVersion: version,
        osVersion: Platform.operatingSystemVersion,
        deviceModel: device?.activeKind.displayModel ?? 'unknown',
        hardwareInfo: hardwareInfo,
        logsText: logsText,
        rawAttachments: const [],
      ),
    );
    if (!res.ok) return false;

    history.add((fingerprint: fingerprint, epochMs: now.millisecondsSinceEpoch));
    await _saveHistory(history);
    _diagnosticsLog.logAction('diag', 'auto reported $category id=${res.id}');
    return true;
  }
}
