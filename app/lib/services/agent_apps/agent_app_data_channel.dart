/// 宿主受控数据渠道 —— 把合法有效的录音与秒级转写片段安全推送给已授权安装包。
///
/// 隐私与架构约束：
/// - 绝不把本地 `.wav` 文件路径传给 H5 沙箱（仅传 `hasLocalAudio` 与 `recordingId`）；
/// - 过滤规则：自动排除直播中、无语音静音、低价值碎片与疑似媒体播放音频；
/// - 真实性红线：未登录或未配置云端模型时如实返回错误，绝不编造示例提取结果。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../../core/models/record.dart';
import '../../core/models/summary.dart';
import '../../core/store/app_store.dart';
import '../net/api_exception.dart';
import '../net/model_gateway.dart';
import '../net/model_provider_store.dart';
import 'agent_app_models.dart';
import 'agent_app_store.dart';

class AgentAppDataChannel {
  AgentAppDataChannel({http.Client? httpClient})
    : _http = httpClient ?? http.Client();

  final http.Client _http;

  /// 构建可向安装包推送的结构化记录快照（含秒级时间段与已命名说话人）。
  List<AgentAppRecordPayload> buildAuthorizedRecords(
    AppStore appStore,
    AgentAppPackage pkg, {
    DateTime? now,
  }) {
    final refNow = now ?? DateTime.now();
    final scope = pkg.manifest.dataChannel.scope;
    final out = <AgentAppRecordPayload>[];

    for (final e in appStore.events) {
      if (e.live || e.isSuspectedMedia || e.lowValue) continue;
      if (e.speakers == '无语音' && e.dialog.isEmpty && e.raw.isEmpty) {
        continue;
      }
      final view = appStore.segmentViewFor(e.id);
      if (scope == 'manual_sessions' &&
          (view == null || !view.file.explicitSessionEnd)) {
        continue;
      }

      final dt = DateTime(
        refNow.year,
        refNow.month,
        refNow.day,
      ).subtract(Duration(days: e.dayOffset));
      final dateStr =
          '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';

      final segs = _extractSegments(appStore, e);
      final namedSpeakers = <String>{};
      for (final s in segs) {
        if (s.speaker.isNotEmpty &&
            !s.speaker.startsWith('说话人') &&
            s.speaker != '未区分') {
          namedSpeakers.add(s.speaker);
        }
      }

      final durSec =
          parseDurationSeconds(e.dur) ??
          (view?.segment.durationMs ?? 0) ~/ 1000;
      final wavPath = view?.file.wavPath ?? '';
      final hasLocalAudio =
          wavPath.isNotEmpty && File(wavPath).existsSync();

      out.add(
        AgentAppRecordPayload(
          id: e.id,
          title: e.title,
          date: dateStr,
          time: e.time,
          durationSec: durSec,
          brief: e.brief,
          namedSpeakers: namedSpeakers.toList(),
          conclusions: e.conclusions,
          hasLocalAudio: hasLocalAudio,
          segments: segs,
        ),
      );
    }
    return out;
  }

  List<AgentAppSegmentItem> _extractSegments(AppStore store, RecordEvent e) {
    final view = store.segmentViewFor(e.id);
    if (view != null && view.turns.isNotEmpty) {
      final list = <AgentAppSegmentItem>[];
      for (final t in view.turns) {
        final spk = store.displaySpeaker(e, t.speakerLabel);
        list.add(
          AgentAppSegmentItem(
            startSec: (t.startMs ~/ 1000).clamp(0, 86400),
            endSec: (t.endMs ~/ 1000).clamp(0, 86400),
            speaker: spk,
            clock: e.time,
            text: t.text,
          ),
        );
      }
      return list;
    }
    if (view != null && view.utterances.isNotEmpty) {
      return [
        for (final u in view.utterances)
          AgentAppSegmentItem(
            startSec: (u.startMs ~/ 1000).clamp(0, 86400),
            endSec: (u.endMs ~/ 1000).clamp(0, 86400),
            speaker: store.displaySpeaker(e, u.speakerLabel ?? '未区分'),
            clock: e.time,
            text: u.text,
          ),
      ];
    }

    // 回退 RecordEvent 自身 dialogue 列表（估算相对秒数）
    final int totalSec = parseDurationSeconds(e.dur) ?? (e.dialog.length * 45);
    final int step = e.dialog.isEmpty
        ? 0
        : (totalSec ~/ (e.dialog.length + 1)).clamp(5, 180).toInt();
    return [
      for (var i = 0; i < e.dialog.length; i++)
        AgentAppSegmentItem(
          startSec: i * step,
          endSec: (i + 1) * step,
          speaker: store.displaySpeaker(e, e.dialog[i].spk),
          clock: e.dialog[i].src,
          text: e.dialog[i].text,
        ),
    ];
  }

  /// 组装推送给沙箱 H5 `window.__rcReceive(...)` 的完整负载（含宿主当前主题语义色）。
  Map<String, dynamic> buildUiPayload({
    required AppStore appStore,
    required AgentAppStore pkgStore,
    required AgentAppPackage pkg,
    Map<String, String>? themeTokens,
    DateTime? now,
  }) {
    final records = buildAuthorizedRecords(appStore, pkg, now: now);
    final st = pkgStore.stateFor(pkg.id);
    final cfg = <String, String>{
      for (final f in pkg.manifest.userConfigSchema) f.key: f.defaultValue,
      ...st.userConfig,
    };
    return {
      'appId': pkg.id,
      'records': [for (final r in records) r.toJson()],
      'extractedData': st.extractedData,
      'localState': st.localState,
      'userConfig': cfg,
      'extracting': pkgStore.isExtracting(pkg.id),
      'lastError': st.lastError,
      'theme': ?themeTokens,
    };
  }

  /// 通过包声明的独立云端接口或宿主 AI 网关执行结构化提取，并增量合并结果。
  Future<void> processRecords({
    required AppStore appStore,
    required AgentAppStore pkgStore,
    required AgentAppPackage pkg,
    ModelGateway? modelGateway,
    bool force = false,
  }) async {
    final st = pkgStore.stateFor(pkg.id);
    if (!st.isActive) return;

    final records = buildAuthorizedRecords(appStore, pkg);
    if (records.isEmpty) {
      await pkgStore.updateError(pkg.id, '', pushedCount: 0);
      return;
    }

    final pendingRecords = force
        ? records
        : records
              .where((r) => !st.processedEventIds.contains(r.id))
              .toList();
    if (pendingRecords.isEmpty) {
      await pkgStore.saveExtractedData(
        pkg.id,
        st.extractedData,
        pushedCount: records.length,
        lastError: '',
      );
      return;
    }

    pkgStore.setExtracting(pkg.id, true);
    try {
      Map<String, dynamic> rawExtracted;
      if (pkg.manifest.cloud.isEndpoint) {
        rawExtracted = await _postToIndependentCloud(pkg, pendingRecords, st);
      } else {
        rawExtracted = await _extractViaHostGateway(
          pkg,
          pendingRecords,
          st,
          modelGateway,
        );
      }
      final merged = _mergeExtracted(st.extractedData, rawExtracted);
      final nextProcessed = {
        ...st.processedEventIds,
        for (final r in pendingRecords) r.id,
      }.toList();
      await pkgStore.saveExtractedData(
        pkg.id,
        merged,
        pushedCount: records.length,
        processedEventIds: nextProcessed,
        lastError: '',
      );
    } on ApiException catch (e) {
      await pkgStore.updateError(
        pkg.id,
        e.message,
        pushedCount: records.length,
      );
    } catch (e) {
      debugPrint('[AgentAppDataChannel] process failed: $e');
      await pkgStore.updateError(
        pkg.id,
        '提取失败：$e',
        pushedCount: records.length,
      );
    } finally {
      pkgStore.setExtracting(pkg.id, false);
    }
  }

  Future<Map<String, dynamic>> _postToIndependentCloud(
    AgentAppPackage pkg,
    List<AgentAppRecordPayload> records,
    AgentAppInstallState st,
  ) async {
    final uri = Uri.parse(pkg.manifest.cloud.ingestUrl.trim());
    final res = await _http
        .post(
          uri,
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'packageId': pkg.manifest.packageId,
            'userConfig': st.userConfig,
            'records': [for (final r in records) r.toJson()],
          }),
        )
        .timeout(const Duration(seconds: 30));
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ApiHttpException(
        '云端接口返回 ${res.statusCode}',
        statusCode: res.statusCode,
      );
    }
    return _decodeJsonObject(utf8.decode(res.bodyBytes));
  }

  Future<Map<String, dynamic>> _extractViaHostGateway(
    AgentAppPackage pkg,
    List<AgentAppRecordPayload> records,
    AgentAppInstallState st,
    ModelGateway? gateway,
  ) async {
    if (gateway == null) {
      throw const ApiNotConfiguredException('云端模型网关未初始化，请先登录或选择模型服务');
    }
    final userExtra = [
      for (final f in pkg.manifest.userConfigSchema)
        if ((st.userConfig[f.key] ?? f.defaultValue).trim().isNotEmpty)
          '用户自定义「${f.label}」：${(st.userConfig[f.key] ?? f.defaultValue).trim()}',
    ].join('\n');

    final sysPrompt = [
      pkg.manifest.cloud.extractionPrompt,
      if (userExtra.isNotEmpty) userExtra,
    ].join('\n\n');

    final userBody = jsonEncode({
      'records': [for (final r in records) r.toJson()],
    });

    final reply = await gateway.chat(
      [
        ChatMessage.system(sysPrompt),
        ChatMessage.user(userBody),
      ],
      scene: ModelScene.summary,
      temperature: 0.2,
      maxTokens: 2048,
    );
    return _decodeJsonObject(reply);
  }

  Map<String, dynamic> _decodeJsonObject(String raw) {
    var trimmed = raw.trim();
    if (trimmed.startsWith('```')) {
      final firstNewline = trimmed.indexOf('\n');
      final lastFence = trimmed.lastIndexOf('```');
      if (firstNewline > 0 && lastFence > firstNewline) {
        trimmed = trimmed.substring(firstNewline + 1, lastFence).trim();
      }
    }
    final firstBrace = trimmed.indexOf('{');
    final lastBrace = trimmed.lastIndexOf('}');
    if (firstBrace >= 0 && lastBrace > firstBrace) {
      trimmed = trimmed.substring(firstBrace, lastBrace + 1);
    }
    final decoded = jsonDecode(trimmed);
    if (decoded is! Map) {
      throw const ApiFormatException('云端返回不是合法 JSON 对象');
    }
    return decoded.cast<String, dynamic>();
  }

  Map<String, dynamic> _mergeExtracted(
    Map<String, dynamic> existing,
    Map<String, dynamic> incoming,
  ) {
    final merged = Map<String, dynamic>.from(existing);
    for (final key in const ['tasks', 'outcomes']) {
      if (incoming[key] is! List) continue;
      final curList = [
        for (final x in (merged[key] as List? ?? const []))
          if (x is Map) Map<String, dynamic>.from(x),
      ];
      final byId = <String, Map<String, dynamic>>{
        for (final item in curList)
          if ('${item['id'] ?? ''}'.isNotEmpty) '${item['id']}': item,
      };
      for (final rawItem in incoming[key] as List) {
        if (rawItem is! Map) continue;
        final item = Map<String, dynamic>.from(rawItem.cast<String, dynamic>());
        final id = '${item['id'] ?? ''}';
        if (id.isEmpty) continue;
        byId[id] = item;
      }
      merged[key] = byId.values.toList();
    }
    return merged;
  }
}
