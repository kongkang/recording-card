import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/settings_store.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:recording_card/services/recordings/recordings_manifest.dart';
import 'package:recording_card/services/recordings/segment_projection.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/day_fixtures.dart';

/// 模拟平台已经更改内存缓存，随后才报告写入失败或收到录音状态变化。
class _Storage extends InMemoryStore {
  Completer<void>? wait;
  bool fail = false;
  bool unavailable = false;

  @override
  Future<bool?> getBool(String key) async {
    if (unavailable && key == SettingsStore.polishKey) {
      throw StateError('旧偏好暂时不可读');
    }
    return super.getBool(key);
  }

  @override
  Future<void> setString(String key, String value) async {
    await super.setString(key, value);
    if (fail) throw StateError('写入失败');
    if (wait != null) await wait!.future;
  }
}

Future<SettingsStore> _boot(KeyValueStore storage) async {
  final s = SettingsStore(store: storage);
  addTearDown(s.dispose);
  await s.load();
  return s;
}

void main() {
  test('全新安装从按需录音开始，重启后不会因自己生成的迁移标记或历史提前解锁', () async {
    final prefs = InMemoryStore();
    final s = await _boot(prefs);
    expect(s.onDemand && s.needsTimelineLesson, isTrue);
    expect(await s.changeRecordingMode(demand: false), ModeChange.needsLesson);
    await s.setValue(SettingsStore.demandKey, false);
    await s.toggle(SettingsStore.demandKey);
    expect(s.onDemand, isTrue);
    await s.setOriginalOnly(true);
    await JsonStore(store: prefs).write('route', {'history': []});
    await JsonStore(store: prefs).write('migration', {'v1_to_v2': true});
    final again = await _boot(prefs);
    expect(again.onDemand && again.needsTimelineLesson, isTrue);
    expect(again.originalOnly, isTrue);
  });

  for (final oldDemand in [true, false]) {
    test('旧版显式选择 demand=$oldDemand 优先于历史，不覆盖用户的转写开关', () async {
      SharedPreferences.setMockInitialValues({
        SettingsStore.demandKey: oldDemand,
        SettingsStore.originalKey: true,
        SettingsStore.polishKey: false,
        'rc_migration_v1': '{"v1_to_v2":true}',
      });
      final prefs = await PrefsStore.open();
      final s = await _boot(prefs);
      expect(s.onDemand, oldDemand);
      expect(s.needsTimelineLesson, oldDemand);
      expect(s.classicTimeline, !oldDemand);
      expect(s.originalOnly, isTrue);
      if (!oldDemand) {
        expect(await s.changeRecordingMode(demand: true), ModeChange.saved);
        final again = await _boot(prefs);
        expect(again.onDemand, isTrue);
        expect(
          await again.changeRecordingMode(demand: false),
          ModeChange.saved,
        );
        expect((await _boot(prefs)).classicTimeline, isTrue);
      } else {
        expect(
          await s.changeRecordingMode(demand: false),
          ModeChange.needsLesson,
        );
      }
      expect(await prefs.getBool(SettingsStore.demandKey), oldDemand);
      expect(await prefs.getBool(SettingsStore.polishKey), isFalse);
    });
  }

  test('老用户未手动选模式，存在旧导航、录音清单或转写设置时保留完整时间线', () async {
    for (final key in ['route', 'recordings', 'migration', 'settings']) {
      final storage = InMemoryStore();
      if (key == 'settings') {
        await storage.setBool(SettingsStore.polishKey, false);
      } else {
        await storage.setString(
          JsonStore(store: storage).keyFor(key),
          '只检查键是否存在',
        );
      }
      final before = storage.snapshot;
      final s = await _boot(storage);
      expect(s.classicTimeline, isTrue, reason: key);
      for (final pair in before.entries) {
        expect(storage.snapshot[pair.key], pair.value);
      }
      expect((await _boot(storage)).classicTimeline, isTrue);
    }
  });

  test('旧偏好读取失败不会把临时默认值写回为永久选择', () async {
    final prefs = _Storage();
    await prefs.setBool(SettingsStore.polishKey, false);
    final old = prefs.snapshot;
    prefs.unavailable = true;
    await _boot(prefs);
    expect(prefs.snapshot, old);
    prefs.unavailable = false;
    final s = await _boot(prefs);
    expect(s.classicTimeline, isTrue);
    expect(s.autoPolish, isFalse);
  });

  test('学习只完成一次，展开完整工具不改变下次首页，恢复默认清除学习记录', () async {
    final storage = InMemoryStore();
    final s = await _boot(storage);
    expect(
      await s.changeRecordingMode(demand: false, lessonCompleted: true),
      ModeChange.saved,
    );
    s.expandTimeline(true);
    expect(s.timelineExpanded, isTrue);
    final cold = await _boot(storage);
    expect(cold.focusedTimeline, isTrue);
    expect(cold.timelineExpanded, isFalse);
    await cold.changeRecordingMode(demand: true);
    final traditional = await _boot(storage);
    expect(traditional.onDemand, isTrue);
    expect(traditional.needsTimelineLesson, isFalse);
    expect(
      await traditional.changeRecordingMode(demand: false),
      ModeChange.saved,
    );
    expect((await _boot(storage)).focusedTimeline, isTrue);
    await traditional.resetAll();
    final reset = await _boot(storage);
    expect(reset.onDemand && reset.needsTimelineLesson, isTrue);
  });

  test('写入期间重复点击或开始录音不改变首页，重启仍需首次体验', () async {
    final prefs = _Storage();
    final s = await _boot(prefs);
    prefs.wait = Completer<void>();
    var recording = false;
    final pending = s.changeRecordingMode(
      demand: false,
      lessonCompleted: true,
      locked: () => recording,
    );
    expect(s.changingMode && s.onDemand, isTrue);
    expect(await s.changeRecordingMode(demand: true), ModeChange.locked);
    recording = true;
    prefs.wait!.complete();
    expect(await pending, ModeChange.locked);
    expect(s.changingMode, isFalse);
    expect((await _boot(prefs)).needsTimelineLesson, isTrue);
  });

  test('写入失败后恢复上次选择，保存重试不会偷换模式', () async {
    final prefs = _Storage();
    final s = await _boot(prefs);
    prefs.fail = true;
    expect(
      await s.changeRecordingMode(demand: false, lessonCompleted: true),
      ModeChange.failed,
    );
    expect(s.hasUnsavedChanges, isTrue);
    expect(s.onDemand, isTrue);
    prefs.fail = false;
    await s.retrySaving();
    expect(s.hasUnsavedChanges, isFalse);
    expect((await _boot(prefs)).needsTimelineLesson, isTrue);
  });

  test('录音库真实落盘重读，旧版迁移标记保留首页，两种视图切换不改写文件和分段', () async {
    final root = await Directory.systemTemp.createTemp('recording-mode-');
    addTearDown(() => root.delete(recursive: true));
    final storage = InMemoryStore();
    final json = JsonStore(store: storage);
    final files = RecordingStore(root: root, jsonStore: json);
    await files.migrateFromV1(RecordingsManifest(store: json));
    final input = dayProjection().views.values.first.mergedChildren;
    expect(input, hasLength(2));
    for (final v in input) {
      await files.save(v.file);
    }
    final original = {
      for (final v in input)
        v.file.deviceName: await File(
          await files.metaPath(v.file.deviceName),
        ).readAsBytes(),
    };
    final s = await _boot(storage);
    expect(s.classicTimeline, isTrue);
    await s.changeRecordingMode(demand: true);
    await s.changeRecordingMode(demand: false, lessonCompleted: true);
    final reloaded = await RecordingStore(
      root: root,
      jsonStore: json,
    ).loadAll();
    expect(reloaded, hasLength(2));
    for (final f in reloaded) {
      expect(
        await File(await files.metaPath(f.deviceName)).readAsBytes(),
        original[f.deviceName],
      );
    }
    final restored = SegmentProjection.build(reloaded);
    expect(
      restored.events.map((e) => e.id),
      dayProjection().events.map((e) => e.id),
    );
    expect((await _boot(storage)).focusedTimeline, isTrue);
  });
}
