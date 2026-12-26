import '../core/store/app_store.dart';

/// 时间线只剩被用户偏好隐藏的记录时，避免误报录音丢失或转写失败。
String? hiddenRecordingHint(AppStore store, {int? dayOffset}) {
  if (store.showTrivialClusters || store.filter == FeedFilter.summary) {
    return null;
  }
  final count = store.trivialCountForDay(dayOffset: dayOffset);
  if (count == 0) return null;
  return '已隐藏 $count 段录音\n可在「高级设置」中开启「显示无意义碎碎念」';
}
