/// 设置页开关状态 —— 常用设置和高级设置共享同一组本地偏好。
///
/// 为什么单独成 store：开关状态原来写死在页面 State 里，切 Tab 重建就复位。
/// 这里把「开关清单（顺序/文案）」「当前值」「落盘」集中到一处：
/// - 页面只按 [SettingsStore.groups] 渲染，顺序与文案改这里；
/// - 值走 [KeyValueStore]（生产 = shared_preferences，测试 = [InMemoryStore]）；
/// - 页面重建后 `load()` 从盘里读回，状态不再丢。
///
/// 传输层：`KeyValueStore` 由构造注入，页面在拿到 `PrefsStore.open()` 的
/// Future 后 await 再注入；测试直接注入 [InMemoryStore]，不碰平台通道。
library;

import 'package:flutter/foundation.dart';

import '../storage/storage.dart';

/// 单个开关定义。
@immutable
class SettingsSwitchItem {
  const SettingsSwitchItem({
    required this.key,
    required this.label,
    required this.defaultValue,
    required this.semanticLabel,
  });

  /// 持久化键（带 `rc.set.` 前缀，避免与导航栈/总结快照等其它 key 撞车）。
  final String key;

  /// 行文案（严格对齐 prototype/index.html `#p-setting`）。
  final String label;

  /// 首次启动（盘里没有该 key）时的取值。
  final bool defaultValue;

  /// 读屏标签（对齐原型 `aria-label`，例如「仅 Wi-Fi 同步开关」）。
  final String semanticLabel;
}

/// 开关分组（组标题 + 若干开关）。
@immutable
class SettingsGroup {
  const SettingsGroup({required this.title, required this.items});

  final String title;
  final List<SettingsSwitchItem> items;
}

/// 用一个偏好同时保存首页与上次使用的时间线，避免只写入“已学过”或只切换了一半。
/// 旧版使用完整时间线的人可以继续使用它，也可主动体验简洁版。
enum _RecordingHome {
  demand,
  timeline,
  focused,
  demandFromTimeline,
  demandFromFocused,
}

enum ModeChange { saved, needsLesson, locked, failed }

/// 设置开关状态机。
class SettingsStore extends ChangeNotifier {
  SettingsStore({required KeyValueStore store, bool hasExistingHistory = false})
    : _store = store,
      _home = hasExistingHistory
          ? _RecordingHome.timeline
          : _RecordingHome.demand;

  _RecordingHome _home;
  bool _changingMode = false;
  bool get changingMode => _changingMode;
  bool get needsTimelineLesson => _home == _RecordingHome.demand;
  bool get focusedTimeline => _home == _RecordingHome.focused;
  bool get classicTimeline => _home == _RecordingHome.timeline;
  static const _homeKey = 'rc.set.record.home.v1';

  // 只在本次会话展开完整工具，重启仍从已选择的简洁时间线进入。
  bool _expanded = false;
  bool get timelineExpanded => _expanded;
  void expandTimeline(bool expanded) {
    if (!focusedTimeline || _expanded == expanded) return;
    _expanded = expanded;
    notifyListeners();
  }

  final KeyValueStore _store;
  final Map<String, bool> _values = <String, bool>{};
  final Set<String> _touched = <String>{};
  final Set<String> _unsaved = {};
  bool get hasUnsavedChanges => _unsaved.isNotEmpty;

  Future<void> retrySaving() async {
    for (final key in _unsaved.toList()) {
      if (key == _homeKey) {
        if (_changingMode) continue;
        await _persistHome();
        if (!_disposed) notifyListeners();
      } else {
        await _save(key, value(key));
      }
    }
  }

  bool _loaded = false;
  bool _disposed = false;

  static const demandKey = 'rc.set.record.demand';
  static const originalKey = 'rc.set.trans.original';
  static const summaryKey = 'rc.set.trans.summary';
  static const polishKey = 'rc.set.trans.clean';
  static const transcribeKey = 'rc.set.trans.auto';
  static const _defaults = {
    demandKey: true,
    originalKey: false,
    summaryKey: true,
  };

  bool get onDemand => !classicTimeline && !focusedTimeline;
  bool get transcribe => value(transcribeKey);
  bool get originalOnly =>
      transcribe &&
      (value(originalKey) || (!value(polishKey) && !value(summaryKey)));
  bool get autoPolish => transcribe && !originalOnly && value(polishKey);
  bool get autoSummary => transcribe && !originalOnly && value(summaryKey);

  // 只要原文是总开关。保留之前的单项选择，关闭总开关后恢复。
  Future<void> setOriginalOnly(bool on) async {
    if (on) {
      await setValue(originalKey, true);
      await setValue(transcribeKey, true);
    } else {
      if (!value(polishKey) && !value(summaryKey)) {
        await setValue(polishKey, true);
        await setValue(summaryKey, true);
      }
      await setValue(originalKey, false);
    }
  }

  /// 分组与顺序（UI 渲染、测试锚点 `sw-<索引>` 都以它为准）。
  ///
  /// 默认值：自动转录/清洗/说话人开，「仅使用 Wi-Fi 同步」关。
  static const List<SettingsGroup> groups = <SettingsGroup>[
    SettingsGroup(
      title: '转录与清洗',
      items: <SettingsSwitchItem>[
        SettingsSwitchItem(
          key: transcribeKey,
          label: '自动转录',
          defaultValue: true,
          semanticLabel: '自动转录开关',
        ),
        SettingsSwitchItem(
          key: polishKey,
          label: '自动清洗口语',
          defaultValue: true,
          semanticLabel: '自动清洗口语开关',
        ),
        SettingsSwitchItem(
          key: 'rc.set.trans.speaker',
          label: '说话人推测归类',
          defaultValue: true,
          semanticLabel: '说话人推测归类开关',
        ),
      ],
    ),
    SettingsGroup(
      title: '同步',
      items: <SettingsSwitchItem>[
        SettingsSwitchItem(
          key: 'rc.set.sync.wifiOnly',
          label: '仅使用 Wi-Fi 同步',
          defaultValue: false,
          semanticLabel: '仅 Wi-Fi 同步开关',
        ),
      ],
    ),
  ];

  /// 全部开关按 UI 顺序扁平化（索引 0..3 = 测试锚点 `sw-0`…`sw-3`）。
  static List<SettingsSwitchItem> get items => <SettingsSwitchItem>[
    for (final g in groups) ...g.items,
  ];

  /// 是否已从存储读过一次。
  bool get loaded => _loaded;

  /// 本次运行内被 [setValue] 改过的键（页面从内存 store 切到持久化 store 时用来搬运）。
  Set<String> get touchedKeys => Set<String>.unmodifiable(_touched);

  // 首次启动在录音库迁移和导航恢复之前执行。旧版默认时间线，只有主动切换过
  // 才有 demandKey。先看明确选择，再看旧数据是否存在，绝不读取或重写录音正文。
  Future<void> _loadHome({
    required bool hasOldPreferences,
    required bool preferencesRead,
  }) async {
    if (_touched.contains(demandKey) || _changingMode) return;
    final raw = await _store.getString(_homeKey);
    final saved = _RecordingHome.values.where((e) => e.name == raw).firstOrNull;
    var next = saved;
    var oldChoiceFound = false;
    if (next == null) {
      final old = await _store.getBool(demandKey);
      if (old != null) {
        oldChoiceFound = true;
        next = old ? _RecordingHome.demand : _RecordingHome.timeline;
      } else {
        final json = JsonStore(store: _store);
        var hasHistory = hasOldPreferences || classicTimeline;
        for (final key in [
          'migration',
          'route',
          'recordings',
          'agent_v1',
          'membership_v1',
        ]) {
          if (hasHistory) break;
          hasHistory = await _store.containsKey(json.keyFor(key));
        }
        oldChoiceFound = hasHistory;
        next = hasHistory ? _RecordingHome.timeline : _RecordingHome.demand;
      }
    }
    if (_disposed || _touched.contains(demandKey) || _changingMode) return;
    _home = next;
    // 记录第一次判定。新用户录完第一条以后，不能被自己的历史误判成旧用户。
    // 旧偏好暂时不可读且没有其他线索时，留到下次加载再判断。
    if (raw == null && (preferencesRead || oldChoiceFound)) {
      await _persistHome();
    }
  }

  Future<void> _persistHome() async {
    try {
      await _store.setString(_homeKey, _home.name);
      _unsaved.remove(_homeKey);
    } on Object {
      _unsaved.add(_homeKey);
    }
  }

  /// 切换录音方式时，先保存再更新 UI。保存期间开始录音则撤回切换。
  Future<ModeChange> changeRecordingMode({
    required bool demand,
    bool lessonCompleted = false,
    bool Function()? locked,
  }) async {
    if (_disposed || _changingMode || locked?.call() == true) {
      return ModeChange.locked;
    }
    if (!demand && needsTimelineLesson && !lessonCompleted) {
      return ModeChange.needsLesson;
    }
    final _RecordingHome next;
    if (demand) {
      next = switch (_home) {
        _RecordingHome.focused => _RecordingHome.demandFromFocused,
        _RecordingHome.timeline => _RecordingHome.demandFromTimeline,
        _ => _home,
      };
    } else {
      final useFocus =
          lessonCompleted ||
          _home == _RecordingHome.demandFromFocused ||
          focusedTimeline;
      next = useFocus ? _RecordingHome.focused : _RecordingHome.timeline;
    }
    if (_home == next) return ModeChange.saved;
    _changingMode = true;
    notifyListeners();
    try {
      await _store.setString(_homeKey, next.name);
      if (_disposed || locked?.call() == true) {
        await _persistHome();
        return ModeChange.locked;
      }
      _home = next;
      _expanded = false;
      _touched.add(demandKey);
      _unsaved.remove(_homeKey);
      return ModeChange.saved;
    } on Object {
      // SharedPreferences 写入失败也可能改了进程内缓存，尝试恢复上一份完整偏好。
      await _persistHome();
      return ModeChange.failed;
    } finally {
      _changingMode = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// 读一次盘：盘里没有的键取原型默认值。
  ///
  /// 幂等：重复调用只是再读一次盘；读失败（平台通道不可用）按默认值处理，
  /// 不抛异常——设置页不该因为存储不可用而白屏。
  Future<void> load() async {
    final next = <String, bool>{};
    var hasOldPreferences = false;
    var preferencesRead = true;
    for (final key in [...items.map((i) => i.key), ..._defaults.keys]) {
      if (key == demandKey) continue;
      bool? stored;
      try {
        stored = await _store.getBool(key);
      } catch (e) {
        preferencesRead = false;
        debugPrint('[settings] 读取 $key 失败，用默认值: $e');
      }
      if (stored != null) hasOldPreferences = true;
      next[key] = stored ?? defaultValueOf(key);
    }
    try {
      await _loadHome(
        hasOldPreferences: hasOldPreferences,
        preferencesRead: preferencesRead,
      );
    } on Object {
      debugPrint('[settings] 暂时无法读取录音模式，保留当前首页');
    }
    // 本次运行内用户已改过的键不让盘里的旧值覆盖（避免异步 load 回来时
    // 把用户刚点的开关弹回去）
    for (final key in _touched) {
      final v = _values[key];
      if (v != null) next[key] = v;
    }
    if (_disposed) return;
    _values
      ..clear()
      ..addAll(next);
    _loaded = true;
    notifyListeners();
  }

  /// 当前值；未读过盘或未知键时回落到原型默认值（首帧就能渲染正确状态）。
  bool value(String key) =>
      key == demandKey ? onDemand : _values[key] ?? defaultValueOf(key);

  /// 定义里的默认值；未知键返回 false 并打日志（调用方写错 key 时可查）。
  static bool defaultValueOf(String key) {
    if (_defaults.containsKey(key)) return _defaults[key]!;
    for (final item in items) {
      if (item.key == key) return item.defaultValue;
    }
    debugPrint('[settings] 未知设置键: $key');
    return false;
  }

  /// 先更新界面，保存失败时保留本次选择并允许重试。
  Future<void> setValue(String key, bool v) async {
    if (key == demandKey) {
      await changeRecordingMode(demand: v);
      return;
    }
    if (value(key) == v) return;
    _values[key] = v;
    _touched.add(key);
    if (!_disposed) notifyListeners();
    await _save(key, v);
  }

  Future<void> _save(String key, bool v) async {
    try {
      await _store.setBool(key, v);
      if (value(key) == v && _unsaved.remove(key) && !_disposed) {
        notifyListeners();
      }
    } catch (e) {
      debugPrint('[settings] 保存 $key 失败: $e');
      if (value(key) == v && _unsaved.add(key) && !_disposed) {
        notifyListeners();
      }
    }
  }

  /// 取反（点整行/开关都走这里）。
  Future<void> toggle(String key) => setValue(key, !value(key));

  /// 清空本机数据或重置本机偏好时清空全部已保存开关项并恢复默认。
  Future<void> resetAll() async {
    _values.clear();
    _touched.clear();
    _unsaved.clear();
    _home = _RecordingHome.demand;
    _expanded = false;
    await _persistHome();
    for (final key in [...items.map((i) => i.key), ..._defaults.keys]) {
      try {
        await _store.remove(key);
      } catch (_) {
        // 忽略重置单个键异常
      }
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
