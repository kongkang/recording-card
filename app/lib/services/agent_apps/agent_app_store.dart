/// 官方已审核 Agent-App 安装包仓库与本机持久化状态。
///
/// 职责边界：
/// - 从 `assets/agent_apps/catalog.json` 读取官方已审核包（manifest + ui/index.html）；
/// - 持久化已安装列表、授权状态、包内隔离状态（`localState`）、用户参数（`userConfig`）、
///   云端提取结构化数据（`extractedData`）与默认首页应用 ID；
/// - 与业务领域完全解耦：不感知“销售/面试”等特定业务字段结构。
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'agent_app_models.dart';

class AgentAppStore extends ChangeNotifier {
  AgentAppStore._();
  static final AgentAppStore instance = AgentAppStore._();

  @visibleForTesting
  factory AgentAppStore.forTest() => AgentAppStore._();

  static const String prefsKey = 'rc_agent_apps_v1';

  final Map<String, AgentAppPackage> _catalog = <String, AgentAppPackage>{};
  final List<String> _catalogOrder = <String>[];
  final List<String> _installedIds = <String>[];
  final Map<String, AgentAppInstallState> _states =
      <String, AgentAppInstallState>{};
  final Set<String> _extractingIds = <String>{};

  String? _defaultTimelineAppId;
  bool _loaded = false;
  Future<void>? _loadingFuture;

  bool get loaded => _loaded;
  String? get defaultTimelineAppId => _defaultTimelineAppId;

  List<AgentAppPackage> get catalogPackages => [
    for (final id in _catalogOrder)
      if (_catalog[id] != null) _catalog[id]!,
  ];

  List<AgentAppPackage> get installedPackages => [
    for (final id in _installedIds)
      if (_catalog[id] != null) _catalog[id]!,
  ];

  AgentAppPackage? packageById(String id) => _catalog[id];

  bool isInstalled(String id) => _installedIds.contains(id);

  AgentAppInstallState stateFor(String id) =>
      _states[id] ?? AgentAppInstallState(appId: id);

  bool isExtracting(String id) => _extractingIds.contains(id);

  Future<void> ensureLoaded({AssetBundle? bundle}) {
    if (_loaded) return Future.value();
    return _loadingFuture ??= _loadInternal(bundle ?? rootBundle);
  }

  Future<void> _loadInternal(AssetBundle bundle) async {
    try {
      final rawCat = await bundle.loadString('assets/agent_apps/catalog.json');
      final ids = (jsonDecode(rawCat) as List)
          .map((e) => '$e'.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      for (final id in ids) {
        final rawManifest = await bundle.loadString(
          'assets/agent_apps/$id/manifest.json',
        );
        final manifest = AgentAppManifest.fromJson(
          (jsonDecode(rawManifest) as Map).cast<String, dynamic>(),
        );
        final html = await bundle.loadString(
          'assets/agent_apps/$id/${manifest.uiEntry}',
        );
        _registerCatalogInternal(
          AgentAppPackage(manifest: manifest, uiHtml: html),
        );
      }
    } catch (err) {
      debugPrint('[AgentAppStore] catalog load skipped/failed: $err');
    }

    await _restorePrefs();
    _loaded = true;
    notifyListeners();
  }

  @visibleForTesting
  Future<void> loadFromPackagesForTest(List<AgentAppPackage> packages) async {
    _catalog.clear();
    _catalogOrder.clear();
    _installedIds.clear();
    _states.clear();
    _defaultTimelineAppId = null;
    for (final pkg in packages) {
      _registerCatalogInternal(pkg);
    }
    await _restorePrefs();
    _loaded = true;
    notifyListeners();
  }

  void _registerCatalogInternal(AgentAppPackage pkg) {
    if (!_catalog.containsKey(pkg.id)) {
      _catalogOrder.add(pkg.id);
    }
    _catalog[pkg.id] = pkg;
  }

  void registerCustomPackage(AgentAppPackage pkg) {
    _registerCatalogInternal(pkg);
    notifyListeners();
  }

  Future<void> _restorePrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(prefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return;
      final map = decoded.cast<String, dynamic>();
      _installedIds
        ..clear()
        ..addAll(
          [
            for (final id in (map['inst'] as List? ?? const [])) '$id',
          ].where((id) => _catalog.containsKey(id)),
        );
      final rawDefault = '${map['def'] ?? ''}'.trim();
      _defaultTimelineAppId =
          rawDefault.isNotEmpty && _installedIds.contains(rawDefault)
              ? rawDefault
              : null;
      final statesRaw =
          (map['st'] as Map?)?.cast<String, dynamic>() ?? const {};
      _states.clear();
      for (final entry in statesRaw.entries) {
        if (entry.value is Map) {
          _states[entry.key] = AgentAppInstallState.fromJson(
            entry.key,
            (entry.value as Map).cast<String, dynamic>(),
          );
        }
      }
    } catch (err) {
      debugPrint('[AgentAppStore] prefs restore error: $err');
    }
  }

  Future<void> _persist() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        prefsKey,
        jsonEncode({
          'inst': _installedIds,
          if (_defaultTimelineAppId != null) 'def': _defaultTimelineAppId,
          'st': {for (final e in _states.entries) e.key: e.value.toJson()},
        }),
      );
    } catch (err) {
      debugPrint('[AgentAppStore] prefs persist error: $err');
    }
  }

  Future<void> authorizeAndInstall(String appId, {int pushedCount = 0}) async {
    if (!_catalog.containsKey(appId)) return;
    if (!_installedIds.contains(appId)) {
      _installedIds.add(appId);
    }
    final prev = stateFor(appId);
    final mergedCfg = Map<String, String>.from(prev.userConfig);
    final pkg = _catalog[appId]!;
    for (final field in pkg.manifest.userConfigSchema) {
      mergedCfg.putIfAbsent(field.key, () => field.defaultValue);
    }
    _states[appId] = prev.copyWith(
      authorized: true,
      enabled: true,
      pushedCount: pushedCount > prev.pushedCount
          ? pushedCount
          : prev.pushedCount,
      userConfig: mergedCfg,
      lastError: '',
    );
    await _persist();
    notifyListeners();
  }

  Future<void> setEnabled(String appId, bool enabled) async {
    final prev = stateFor(appId);
    _states[appId] = prev.copyWith(enabled: enabled);
    await _persist();
    notifyListeners();
  }

  Future<void> revokeAuthorization(String appId) async {
    final prev = stateFor(appId);
    _states[appId] = prev.copyWith(authorized: false, enabled: false);
    if (_defaultTimelineAppId == appId) {
      _defaultTimelineAppId = null;
    }
    await _persist();
    notifyListeners();
  }

  Future<void> uninstall(String appId) async {
    _installedIds.remove(appId);
    _states.remove(appId);
    if (_defaultTimelineAppId == appId) {
      _defaultTimelineAppId = null;
    }
    await _persist();
    notifyListeners();
  }

  Future<void> setDefaultTimelineApp(String? appId) async {
    if (appId != null && !_installedIds.contains(appId)) return;
    _defaultTimelineAppId = appId;
    await _persist();
    notifyListeners();
  }

  Future<void> saveLocalState(
    String appId,
    Map<String, dynamic> nextState,
  ) async {
    final prev = stateFor(appId);
    _states[appId] = prev.copyWith(
      localState: Map<String, dynamic>.from(nextState),
    );
    await _persist();
    notifyListeners();
  }

  Future<void> saveUserConfig(String appId, String key, String value) async {
    final prev = stateFor(appId);
    final nextCfg = Map<String, String>.from(prev.userConfig);
    nextCfg[key] = value;
    _states[appId] = prev.copyWith(userConfig: nextCfg);
    await _persist();
    notifyListeners();
  }

  void setExtracting(String appId, bool extracting) {
    final changed = extracting
        ? _extractingIds.add(appId)
        : _extractingIds.remove(appId);
    if (changed) notifyListeners();
  }

  Future<void> saveExtractedData(
    String appId,
    Map<String, dynamic> extractedData, {
    int? pushedCount,
    List<String>? processedEventIds,
    String lastError = '',
  }) async {
    final prev = stateFor(appId);
    _states[appId] = prev.copyWith(
      extractedData: extractedData,
      pushedCount: pushedCount ?? prev.pushedCount,
      processedEventIds: processedEventIds ?? prev.processedEventIds,
      lastError: lastError,
    );
    await _persist();
    notifyListeners();
  }

  Future<void> updateError(String appId, String error, {int? pushedCount}) async {
    final prev = stateFor(appId);
    _states[appId] = prev.copyWith(
      lastError: error,
      pushedCount: pushedCount ?? prev.pushedCount,
    );
    await _persist();
    notifyListeners();
  }
}
