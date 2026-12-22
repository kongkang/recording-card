/// 用户反馈上传客户端（对接官网后台 `/api/feedback/submit`）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

const String defaultFeedbackApiBase = String.fromEnvironment(
  'RC_FEEDBACK_BASE',
  defaultValue: 'https://ai-card.app.reai.com',
);

enum FeedbackType { bug, feature }

enum FeedbackTriggerSource { shake, settings, autoDiag }

class FeedbackRawAttachment {
  const FeedbackRawAttachment({
    required this.kind,
    required this.filename,
    required this.mimeType,
    required this.title,
    this.bytes,
    this.filePath,
    this.recordingId,
  });

  /// `'raw_transcript'` | `'raw_audio'` | `'raw_meta'`
  final String kind;
  final String filename;
  final String mimeType;
  final String title;
  final List<int>? bytes;
  final String? filePath;
  final String? recordingId;

  Future<int> estimateSizeBytes() async {
    if (bytes != null) return bytes!.length;
    if (filePath != null && filePath!.isNotEmpty) {
      final f = File(filePath!);
      if (f.existsSync()) return f.length();
    }
    return 0;
  }

  Map<String, dynamic> toMetaJson() => {
    'kind': kind,
    'title': title,
    'filename': filename,
    if (recordingId != null) 'recordingId': recordingId,
  };
}

class FeedbackSubmitRequest {
  const FeedbackSubmitRequest({
    required this.type,
    required this.triggerSource,
    required this.title,
    required this.description,
    required this.transcript,
    required this.contact,
    required this.userAccount,
    required this.platform,
    required this.appVersion,
    required this.osVersion,
    required this.deviceModel,
    required this.hardwareInfo,
    required this.logsText,
    this.voiceAudioPath,
    this.voiceDurationMs = 0,
    this.rawAttachments = const [],
  });

  final FeedbackType type;
  final FeedbackTriggerSource triggerSource;
  final String title;
  final String description;
  final String transcript;
  final String contact;
  final String userAccount;
  final String platform;
  final String appVersion;
  final String osVersion;
  final String deviceModel;
  final String hardwareInfo;
  final String logsText;
  final String? voiceAudioPath;
  final int voiceDurationMs;
  final List<FeedbackRawAttachment> rawAttachments;
}

class FeedbackSubmitResult {
  const FeedbackSubmitResult({
    required this.ok,
    this.id,
    this.attachmentCount = 0,
    required this.message,
  });

  final bool ok;
  final String? id;
  final int attachmentCount;
  final String message;
}

class FeedbackApiClient {
  FeedbackApiClient({
    String? baseUrl,
    http.Client? httpClient,
    Duration timeout = const Duration(seconds: 60),
  }) : _baseUrl = (baseUrl ?? defaultFeedbackApiBase).replaceAll(
         RegExp(r'/+$'),
         '',
       ),
       _http = httpClient,
       _timeout = timeout;

  static const int maxTotalUploadBytes = 22 * 1024 * 1024;

  final String _baseUrl;
  final http.Client? _http;
  final Duration _timeout;

  Uri get submitUri => Uri.parse('$_baseUrl/api/feedback/submit');

  Future<FeedbackSubmitResult> submit(FeedbackSubmitRequest req) async {
    if (req.type == FeedbackType.bug && req.logsText.trim().isEmpty) {
      return const FeedbackSubmitResult(
        ok: false,
        message: 'Bug 反馈必须附带运行日志或报错日志',
      );
    }
    if (req.type == FeedbackType.feature &&
        req.description.trim().isEmpty &&
        req.transcript.trim().isEmpty &&
        (req.voiceAudioPath == null || req.voiceAudioPath!.isEmpty)) {
      return const FeedbackSubmitResult(
        ok: false,
        message: '请填写需求描述或按住语音按钮说出你的想法',
      );
    }

    var estimatedTotal = utf8.encode(req.logsText).length;
    final voicePath = req.voiceAudioPath;
    if (voicePath != null && voicePath.isNotEmpty) {
      final vf = File(voicePath);
      if (vf.existsSync()) {
        estimatedTotal += await vf.length();
      }
    }
    for (final att in req.rawAttachments) {
      estimatedTotal += await att.estimateSizeBytes();
    }
    if (estimatedTotal > maxTotalUploadBytes) {
      final mb = (estimatedTotal / (1024 * 1024)).toStringAsFixed(1);
      return FeedbackSubmitResult(
        ok: false,
        message: '所选日志与原始数据总大小约 $mb MB，超过单次 22 MB 上限，请取消勾选部分原始音频后重试',
      );
    }

    final client = _http ?? http.Client();
    final ownsClient = _http == null;
    try {
      final multipart = http.MultipartRequest('POST', submitUri);
      final payloadJson = jsonEncode({
        'type': req.type == FeedbackType.bug ? 'bug' : 'feature',
        'triggerSource': switch (req.triggerSource) {
          FeedbackTriggerSource.shake => 'shake',
          FeedbackTriggerSource.autoDiag => 'auto_diag',
          FeedbackTriggerSource.settings => 'settings',
        },
        'title': req.title,
        'description': req.description,
        'transcript': req.transcript,
        'contact': req.contact,
        'userAccount': req.userAccount,
        'platform': req.platform,
        'appVersion': req.appVersion,
        'osVersion': req.osVersion,
        'deviceModel': req.deviceModel,
        'hardwareInfo': req.hardwareInfo,
        'voiceDurationMs': req.voiceDurationMs,
        'rawDataMeta': [
          for (final att in req.rawAttachments) att.toMetaJson(),
        ],
      });
      multipart.fields['payload'] = payloadJson;

      if (req.logsText.trim().isNotEmpty) {
        multipart.files.add(
          http.MultipartFile.fromString(
            'logs',
            req.logsText,
            filename: 'app_diagnostics.log',
          ),
        );
      }

      if (voicePath != null && voicePath.isNotEmpty) {
        final vf = File(voicePath);
        if (vf.existsSync()) {
          multipart.files.add(
            await http.MultipartFile.fromPath(
              'voice_audio',
              vf.path,
              filename: 'feature_voice.wav',
            ),
          );
        }
      }

      for (var i = 0; i < req.rawAttachments.length; i++) {
        final att = req.rawAttachments[i];
        if (att.bytes != null) {
          multipart.files.add(
            http.MultipartFile.fromBytes(
              'raw_data_$i',
              att.bytes!,
              filename: att.filename,
            ),
          );
        } else if (att.filePath != null && att.filePath!.isNotEmpty) {
          final f = File(att.filePath!);
          if (f.existsSync()) {
            multipart.files.add(
              await http.MultipartFile.fromPath(
                'raw_data_$i',
                f.path,
                filename: att.filename,
              ),
            );
          }
        }
      }

      final streamed = await client.send(multipart).timeout(_timeout);
      final resp = await http.Response.fromStream(streamed).timeout(_timeout);
      Map<String, dynamic> decoded = const {};
      try {
        final bodyText = utf8.decode(resp.bodyBytes, allowMalformed: true);
        final raw = jsonDecode(bodyText);
        if (raw is Map<String, dynamic>) decoded = raw;
      } catch (_) {}

      if (resp.statusCode >= 200 &&
          resp.statusCode < 300 &&
          decoded['ok'] == true) {
        return FeedbackSubmitResult(
          ok: true,
          id: decoded['id'] as String?,
          attachmentCount: (decoded['attachmentCount'] as num?)?.toInt() ?? 0,
          message: '${decoded['message'] ?? '反馈已提交'}',
        );
      }
      final errMsg =
          '${decoded['message'] ?? ''}'.trim().isNotEmpty
              ? '${decoded['message']}'
              : '提交失败（HTTP ${resp.statusCode}）';
      return FeedbackSubmitResult(ok: false, message: errMsg);
    } on Object catch (e) {
      return FeedbackSubmitResult(
        ok: false,
        message: '网络请求失败，请检查网络后重试（$e）',
      );
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }
}
