import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/settings_store.dart';

/// 显式还原旧版的时间线偏好，空录音库也能验证完整时间线。
Future<SettingsStore> legacyTimelineSettings() async {
  final storage = InMemoryStore();
  await storage.setBool(SettingsStore.demandKey, false);
  final settings = SettingsStore(store: storage);
  addTearDown(settings.dispose);
  await settings.load();
  return settings;
}
