/// 独立可插拔 Agent-App 安装包领域模型。
///
/// 每个官方已审核应用包（`.rcapp`）包含三部分完全解耦的声明：
/// 1. `manifest.json`：宿主数据渠道授权范围、推送周期与用户可调参数声明；
/// 2. `cloud`：独立云端接口地址，或声明复用宿主已授权 AI 网关（`host_gateway`）；
/// 3. `ui/index.html`：离线沙箱 H5 本地界面，通过白名单 JS Bridge 与宿主通信。
library;

class AgentAppDataChannelConfig {
  const AgentAppDataChannelConfig({
    this.scope = 'all_valid',
    this.dispatchIntervalMinutes = 0,
    this.fields = const ['transcript', 'segments', 'speakers'],
  });

  /// `all_valid` | `manual_sessions` | `manual_only`
  final String scope;

  /// `0` 表示有新有效记录即触发；`>0` 表示按时间窗口批量整理。
  final int dispatchIntervalMinutes;

  /// 允许推送到本包的字段白名单（不包含本地音频文件路径）。
  final List<String> fields;

  factory AgentAppDataChannelConfig.fromJson(Map<String, dynamic> j) =>
      AgentAppDataChannelConfig(
        scope: '${j['scope'] ?? 'all_valid'}',
        dispatchIntervalMinutes:
            (j['dispatchIntervalMinutes'] as num?)?.toInt() ?? 0,
        fields: [
          for (final item in (j['fields'] as List? ?? const []))
            if ('$item'.trim().isNotEmpty) '$item'.trim(),
        ],
      );

  Map<String, dynamic> toJson() => {
    'scope': scope,
    'dispatchIntervalMinutes': dispatchIntervalMinutes,
    'fields': fields,
  };
}

class AgentAppCloudConfig {
  const AgentAppCloudConfig({
    this.mode = 'host_gateway',
    this.ingestUrl = '',
    this.extractionPrompt = '',
  });

  /// `host_gateway`（使用宿主已登录网关 + 包自带提取规则）| `endpoint`（独立 HTTPS 接口）
  final String mode;
  final String ingestUrl;
  final String extractionPrompt;

  bool get isEndpoint =>
      mode == 'endpoint' && ingestUrl.trim().startsWith('https://');

  String get displayEndpoint => isEndpoint
      ? ingestUrl.trim()
      : '宿主 AI 网关（按安装包提取提示词实时结构化）';

  factory AgentAppCloudConfig.fromJson(Map<String, dynamic> j) =>
      AgentAppCloudConfig(
        mode: '${j['mode'] ?? 'host_gateway'}',
        ingestUrl: '${j['ingestUrl'] ?? ''}',
        extractionPrompt: '${j['extractionPrompt'] ?? ''}',
      );

  Map<String, dynamic> toJson() => {
    'mode': mode,
    'ingestUrl': ingestUrl,
    'extractionPrompt': extractionPrompt,
  };
}

class AgentAppUserConfigField {
  const AgentAppUserConfigField({
    required this.key,
    required this.label,
    this.hint = '',
    this.defaultValue = '',
    this.multiline = false,
    this.maxLength = 500,
  });

  final String key;
  final String label;
  final String hint;
  final String defaultValue;
  final bool multiline;
  final int maxLength;

  factory AgentAppUserConfigField.fromJson(Map<String, dynamic> j) =>
      AgentAppUserConfigField(
        key: '${j['key'] ?? ''}',
        label: '${j['label'] ?? ''}',
        hint: '${j['hint'] ?? ''}',
        defaultValue: '${j['defaultValue'] ?? ''}',
        multiline: j['multiline'] == true,
        maxLength: (j['maxLength'] as num?)?.toInt() ?? 500,
      );

  Map<String, dynamic> toJson() => {
    'key': key,
    'label': label,
    'hint': hint,
    'defaultValue': defaultValue,
    'multiline': multiline,
    'maxLength': maxLength,
  };
}

class AgentAppManifest {
  const AgentAppManifest({
    required this.id,
    required this.packageId,
    required this.name,
    required this.tabName,
    required this.version,
    required this.author,
    required this.verified,
    required this.tagline,
    required this.dataChannel,
    required this.cloud,
    required this.uiEntry,
    required this.uiBundle,
    required this.bridgePermissions,
    this.userConfigSchema = const [],
  });

  final String id;
  final String packageId;
  final String name;
  final String tabName;
  final String version;
  final String author;
  final bool verified;
  final String tagline;
  final AgentAppDataChannelConfig dataChannel;
  final AgentAppCloudConfig cloud;
  final String uiEntry;
  final String uiBundle;
  final List<String> bridgePermissions;
  final List<AgentAppUserConfigField> userConfigSchema;

  factory AgentAppManifest.fromJson(Map<String, dynamic> j) =>
      AgentAppManifest(
        id: '${j['id'] ?? ''}',
        packageId: '${j['packageId'] ?? ''}',
        name: '${j['name'] ?? ''}',
        tabName: '${j['tabName'] ?? j['name'] ?? ''}',
        version: '${j['version'] ?? '1.0.0'}',
        author: '${j['author'] ?? 'ReAI 官方应用实验室'}',
        verified: j['verified'] == true,
        tagline: '${j['tagline'] ?? ''}',
        dataChannel: AgentAppDataChannelConfig.fromJson(
          (j['dataChannel'] as Map?)?.cast<String, dynamic>() ?? const {},
        ),
        cloud: AgentAppCloudConfig.fromJson(
          (j['cloud'] as Map?)?.cast<String, dynamic>() ?? const {},
        ),
        uiEntry: '${j['uiEntry'] ?? 'ui/index.html'}',
        uiBundle: '${j['uiBundle'] ?? 'ui/index.html（离线沙箱 H5）'}',
        bridgePermissions: [
          for (final p in (j['bridgePermissions'] as List? ?? const []))
            if ('$p'.trim().isNotEmpty) '$p'.trim(),
        ],
        userConfigSchema: [
          for (final f in (j['userConfigSchema'] as List? ?? const []))
            if (f is Map)
              AgentAppUserConfigField.fromJson(f.cast<String, dynamic>()),
        ],
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'packageId': packageId,
    'name': name,
    'tabName': tabName,
    'version': version,
    'author': author,
    'verified': verified,
    'tagline': tagline,
    'dataChannel': dataChannel.toJson(),
    'cloud': cloud.toJson(),
    'uiEntry': uiEntry,
    'uiBundle': uiBundle,
    'bridgePermissions': bridgePermissions,
    'userConfigSchema': [for (final f in userConfigSchema) f.toJson()],
  };
}

class AgentAppPackage {
  const AgentAppPackage({required this.manifest, required this.uiHtml});

  final AgentAppManifest manifest;
  final String uiHtml;

  String get id => manifest.id;
}

class AgentAppSegmentItem {
  const AgentAppSegmentItem({
    required this.startSec,
    required this.endSec,
    required this.speaker,
    required this.clock,
    required this.text,
  });

  final int startSec;
  final int endSec;
  final String speaker;
  final String clock;
  final String text;

  Map<String, dynamic> toJson() => {
    'startSec': startSec,
    'endSec': endSec,
    'speaker': speaker,
    'clock': clock,
    'text': text,
  };
}

class AgentAppRecordPayload {
  const AgentAppRecordPayload({
    required this.id,
    required this.title,
    required this.date,
    required this.time,
    required this.durationSec,
    required this.brief,
    required this.namedSpeakers,
    required this.conclusions,
    required this.hasLocalAudio,
    required this.segments,
  });

  final String id;
  final String title;
  final String date; // YYYY-MM-DD
  final String time; // HH:mm
  final int durationSec;
  final String brief;
  final List<String> namedSpeakers;
  final List<String> conclusions;
  final bool hasLocalAudio;
  final List<AgentAppSegmentItem> segments;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'date': date,
    'time': time,
    'durationSec': durationSec,
    'brief': brief,
    'namedSpeakers': namedSpeakers,
    'conclusions': conclusions,
    'hasLocalAudio': hasLocalAudio,
    'segments': [for (final s in segments) s.toJson()],
  };
}

class AgentAppInstallState {
  const AgentAppInstallState({
    required this.appId,
    this.authorized = false,
    this.enabled = false,
    this.pushedCount = 0,
    this.processedEventIds = const [],
    this.localState = const {},
    this.userConfig = const {},
    this.extractedData = const {},
    this.lastError = '',
  });

  final String appId;
  final bool authorized;
  final bool enabled;
  final int pushedCount;
  final List<String> processedEventIds;
  final Map<String, dynamic> localState;
  final Map<String, String> userConfig;
  final Map<String, dynamic> extractedData;
  final String lastError;

  bool get isActive => authorized && enabled;

  AgentAppInstallState copyWith({
    bool? authorized,
    bool? enabled,
    int? pushedCount,
    List<String>? processedEventIds,
    Map<String, dynamic>? localState,
    Map<String, String>? userConfig,
    Map<String, dynamic>? extractedData,
    String? lastError,
  }) => AgentAppInstallState(
    appId: appId,
    authorized: authorized ?? this.authorized,
    enabled: enabled ?? this.enabled,
    pushedCount: pushedCount ?? this.pushedCount,
    processedEventIds: processedEventIds ?? this.processedEventIds,
    localState: localState ?? this.localState,
    userConfig: userConfig ?? this.userConfig,
    extractedData: extractedData ?? this.extractedData,
    lastError: lastError ?? this.lastError,
  );

  factory AgentAppInstallState.fromJson(
    String appId,
    Map<String, dynamic> j,
  ) => AgentAppInstallState(
    appId: appId,
    authorized: j['auth'] == true,
    enabled: j['en'] == true,
    pushedCount: (j['pc'] as num?)?.toInt() ?? 0,
    processedEventIds: [
      for (final x in (j['pe'] as List? ?? const [])) '$x',
    ],
    localState: (j['ls'] as Map?)?.cast<String, dynamic>() ?? const {},
    userConfig: {
      for (final e
          in ((j['uc'] as Map?)?.cast<String, dynamic>() ?? const {}).entries)
        e.key: '${e.value}',
    },
    extractedData: (j['ed'] as Map?)?.cast<String, dynamic>() ?? const {},
    lastError: '${j['err'] ?? ''}',
  );

  Map<String, dynamic> toJson() => {
    'auth': authorized,
    'en': enabled,
    'pc': pushedCount,
    'pe': processedEventIds,
    'ls': localState,
    'uc': userConfig,
    'ed': extractedData,
    if (lastError.isNotEmpty) 'err': lastError,
  };
}
