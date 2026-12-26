/// 录音记录模型 —— 对应 prototype `EVENTS` 元素。
/// `dayOffset` 为相对今天的天数偏移（0=今天），运行期动态推导日期标签。
library;

import '../../services/segment/audio_source_classifier.dart';

class TurnLine {
  final String spk; // 说话人（推测归类：A / B）
  final String text;
  final String src; // 来源时间标注
  const TurnLine(this.spk, this.text, this.src);
}

/// 录音关联照片（来源：点一机 V1 硬件抓拍 `dyj_camera` / 系统相册 `system_album`）。
class EventPhoto {
  final String id;
  final String time; // "14:25:10" 或 "14:25"
  final String path; // 本地 JPEG 路径；空串时界面渲染占位缩略图
  final int? capturedAtMs;
  final String source; // 'dyj_camera' | 'system_album'
  final bool excluded; // 标记「不属于本段」后移入当天顶部「未归类图片」
  final bool dismissed; // 在「未归类图片」中标记为「不归类」后不再提醒

  const EventPhoto({
    required this.id,
    required this.time,
    this.path = '',
    this.capturedAtMs,
    this.source = 'system_album',
    this.excluded = false,
    this.dismissed = false,
  });

  EventPhoto copyWith({bool? excluded, bool? dismissed}) => EventPhoto(
    id: id,
    time: time,
    path: path,
    capturedAtMs: capturedAtMs,
    source: source,
    excluded: excluded ?? this.excluded,
    dismissed: dismissed ?? this.dismissed,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    't': time,
    if (path.isNotEmpty) 'p': path,
    if (capturedAtMs != null) 'ms': capturedAtMs,
    'src': source,
    if (excluded) 'ex': true,
    if (dismissed) 'dm': true,
  };

  factory EventPhoto.fromJson(Map<String, dynamic> j) => EventPhoto(
    id: '${j['id'] ?? ''}',
    time: '${j['t'] ?? ''}',
    path: '${j['p'] ?? ''}',
    capturedAtMs: j['ms'] is num
        ? (j['ms'] as num).toInt()
        : int.tryParse('${j['ms']}'),
    source: '${j['src'] ?? 'system_album'}',
    excluded: j['ex'] == true,
    dismissed: j['dm'] == true,
  );
}

/// 当天分组顶部的「未归类图片」条目（在详情页点「不属于本段」后归入此处）。
class UnclassifiedPhotosCard {
  final int dayOffset;
  final String dayLabelText;
  final List<EventPhoto> photos;

  const UnclassifiedPhotosCard({
    required this.dayOffset,
    required this.dayLabelText,
    required this.photos,
  });
}

/// 时间轴上连续低价值/无意义碎碎念或无语音切片折叠成的紧凑胶囊。
class TrivialClusterCard {
  final String id;
  final int dayOffset;
  final List<RecordEvent> items; // 倒序排列（最新在前）
  final String timeRange;
  final String totalDur;
  final int speechCount;
  final int silentCount;

  const TrivialClusterCard({
    required this.id,
    required this.dayOffset,
    required this.items,
    required this.timeRange,
    required this.totalDur,
    required this.speechCount,
    required this.silentCount,
  });

  int get count => items.length;
}

/// 同一时段多设备并存且转写语义不同时，在 Timeline 保留呈现的双列分叉条目。
class ForkedEventPair {
  final String forkGroupId;
  final int dayOffset;
  final String time;
  final RecordEvent left;
  final RecordEvent right;

  const ForkedEventPair({
    required this.forkGroupId,
    required this.dayOffset,
    required this.time,
    required this.left,
    required this.right,
  });
}

class RecordEvent {
  final String id;
  final int dayOffset;
  final String title;
  final String brief; // 折叠态 2–3 行生活摘要；展开时 long 用 longText
  final String longText;
  final String time; // "14:20"
  final String dur; // "18分40秒"
  final String speakers; // "A / B"
  final String mark; // 标记，可空
  final String srcMap; // "来源 14:20—14:38"
  final List<TurnLine> dialog; // 清洗版对话
  final List<TurnLine> raw; // 原始转写（保留语气词/停顿/静音）

  /// 分段仍在整理中（时间轴显示「整理中」，不可进详情）。
  final bool live;

  /// 仅保留直播整理等非错误状态；不再用于「总结未完成」「时间未校准」之类错误徽标。
  final String? note;

  /// 本段录音关联照片（含初始注入或持久化恢复）。
  final List<EventPhoto> photos;

  /// 由连续 `< 30s` 停顿声学合并的底层分片数（默认 1；`> 1` 时在时间轴展示 `ev-merge-badge-$id`「已合并 N 分片」）。
  final int mergedSliceCount;

  /// 低价值碎碎念或无实质语义片段（时间轴合并折叠到紧凑小图标胶囊）。
  final bool lowValue;

  /// 采集通路（`'ble'` | `'watch'` | `'phone'`）及来源设备名称。
  final String? sourceLane;
  final String? sourceDeviceLabel;

  /// 若该事件处于多路并行语义分叉对中，记录其所属分叉组 ID。
  final String? forkGroupId;

  /// 音频来源推断（`'conversation'` | `'media'` | `'uncertain'`）。
  final String? audioSource;

  /// 音频来源推断依据（简短原因）。
  final String? audioSourceReason;

  /// 有原文依据的 1~3 条明确结论/决定/行动项（无明确结论时为空）。
  final List<String> conclusions;

  bool get isSuspectedMedia => AudioSourceKind.isMedia(audioSource);

  const RecordEvent({
    required this.id,
    required this.dayOffset,
    required this.title,
    required this.brief,
    required this.longText,
    required this.time,
    required this.dur,
    required this.speakers,
    required this.mark,
    required this.srcMap,
    required this.dialog,
    required this.raw,
    this.live = false,
    this.note,
    this.photos = const [],
    this.mergedSliceCount = 1,
    this.lowValue = false,
    this.sourceLane,
    this.sourceDeviceLabel,
    this.forkGroupId,
    this.audioSource,
    this.audioSourceReason,
    this.conclusions = const [],
  });
}

/// 持久化序列化（本地清单用）。字段名保持短、稳定，便于向后兼容。
extension RecordEventJson on RecordEvent {
  Map<String, dynamic> toJson() => {
        'id': id,
        'off': dayOffset,
        'title': title,
        'brief': brief,
        'long': longText,
        'time': time,
        'dur': dur,
        'spk': speakers,
        'mark': mark,
        'map': srcMap,
        'dlg': [
          for (final t in dialog) [t.spk, t.text, t.src]
        ],
        'raw': [
          for (final t in raw) [t.spk, t.text, t.src]
        ],
        if (live) 'live': true,
        if (note != null) 'note': note,
        if (photos.isNotEmpty) 'pics': [for (final p in photos) p.toJson()],
        if (mergedSliceCount > 1) 'msc': mergedSliceCount,
        if (lowValue) 'lv': true,
        if (sourceLane != null && sourceLane!.isNotEmpty) 'slane': sourceLane,
        if (sourceDeviceLabel != null && sourceDeviceLabel!.isNotEmpty)
          'sdev': sourceDeviceLabel,
        if (forkGroupId != null && forkGroupId!.isNotEmpty) 'fork': forkGroupId,
        if (audioSource != null &&
            audioSource!.isNotEmpty &&
            AudioSourceKind.normalize(audioSource) !=
                AudioSourceKind.conversation)
          'as': AudioSourceKind.normalize(audioSource),
        if (audioSourceReason != null && audioSourceReason!.isNotEmpty)
          'asr': audioSourceReason,
        if (conclusions.isNotEmpty) 'co': conclusions,
      };
}

/// 反序列化；缺字段按空值兜底，不因历史数据缺失崩溃。
RecordEvent recordEventFromJson(Map<String, dynamic> j) {
  List<TurnLine> turns(Object? value) => [
        for (final t in (value as List? ?? const []))
          if (t is List && t.length >= 3)
            TurnLine('${t[0]}', '${t[1]}', '${t[2]}'),
      ];
  return RecordEvent(
    id: '${j['id'] ?? ''}',
    dayOffset: (j['off'] as num?)?.toInt() ?? 0,
    title: '${j['title'] ?? ''}',
    brief: '${j['brief'] ?? ''}',
    longText: '${j['long'] ?? ''}',
    time: '${j['time'] ?? ''}',
    dur: '${j['dur'] ?? ''}',
    speakers: '${j['spk'] ?? ''}',
    mark: '${j['mark'] ?? ''}',
    srcMap: '${j['map'] ?? ''}',
    dialog: turns(j['dlg']),
    raw: turns(j['raw']),
    live: j['live'] == true,
    note: j['note'] as String?,
    photos: [
      for (final p in (j['pics'] as List? ?? const []))
        if (p is Map<String, dynamic>) EventPhoto.fromJson(p),
    ],
    mergedSliceCount: ((j['msc'] as num?)?.toInt() ?? 1).clamp(1, 9999),
    lowValue: j['lv'] == true,
    sourceLane: j['slane'] as String?,
    sourceDeviceLabel: j['sdev'] as String?,
    forkGroupId: j['fork'] as String?,
    audioSource: j['as'] as String?,
    audioSourceReason: j['asr'] as String?,
    conclusions: [
      for (final c in ((j['co'] ?? j['conclusions']) as List? ?? const []))
        if ('$c'.trim().isNotEmpty) '$c'.trim(),
    ],
  );
}
