import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'record.dart';

String dayDigest(String value) => sha256.convert(utf8.encode(value)).toString();

/// 只在本机保存定位信息。相同位置转写变化后，不能把另一句话当作原话展示。
class DayEvidence {
  const DayEvidence({
    required this.eventId,
    required this.index,
    required this.raw,
    required this.time,
    required this.digest,
    this.utteranceId,
  });

  final String eventId;
  final int index;
  final bool raw;
  final String time;
  final String digest;
  final String? utteranceId;

  String? resolve(RecordEvent? event) {
    if (event == null || event.id != eventId) return null;
    final turns = raw ? event.raw : event.dialog;
    if (index < 0 || index >= turns.length) return null;
    final text = turns[index].text.trim();
    if (dayDigest(text) != digest) return null;
    final clock = RegExp(
      r'\d{1,2}:\d{2}',
    ).firstMatch(turns[index].src)?.group(0);
    return (clock ?? event.time) == time ? text : null;
  }

  List<Object?> toJson() => [eventId, index, raw, time, digest, utteranceId];

  factory DayEvidence.fromJson(List<dynamic> data) => DayEvidence(
    eventId: data[0] as String,
    index: data[1] as int,
    raw: data[2] as bool,
    time: data[3] as String,
    digest: data[4] as String,
    utteranceId: data[5] as String?,
  );
}

/// 常规总结字段继续用于检索、导出和旧版历史。这里仅补充日级来源关系和等待项。
/// 所有 ref 都是本次确认的原话序号，不是服务端给出的设备或录音标识。
class DayOrganization {
  const DayOrganization({
    required this.date,
    required this.digest,
    required this.foldedIds,
    required this.evidence,
    this.topicRefs = const [],
    this.pointRefs = const [],
    this.todoRefs = const [],
    this.waiting = const [],
  });

  final String date;
  final String digest;
  final Set<String> foldedIds;
  final List<DayEvidence> evidence;
  final List<List<int>> topicRefs;
  final List<int> pointRefs;
  final List<int> todoRefs;
  final List<({String text, int ref})> waiting;

  Map<String, dynamic> toJson() => {
    'date': date,
    'digest': digest,
    'folded': foldedIds.toList(),
    'evidence': [for (final line in evidence) line.toJson()],
    'topics': topicRefs,
    'points': pointRefs,
    'todos': todoRefs,
    'waiting': [
      for (final item in waiting) [item.text, item.ref],
    ],
  };

  factory DayOrganization.fromJson(Map<String, dynamic> data) {
    final lines = [
      for (final row in data['evidence'] as List)
        DayEvidence.fromJson(row as List),
    ];
    int ref(dynamic value) {
      if (value is! int || value < 0 || value >= lines.length) {
        throw const FormatException('来源序号无效');
      }
      return value;
    }

    return DayOrganization(
      date: data['date'] as String,
      digest: data['digest'] as String,
      foldedIds: Set<String>.from(data['folded'] as List),
      evidence: lines,
      topicRefs: [
        for (final row in data['topics'] as List)
          [for (final id in row as List) ref(id)],
      ],
      pointRefs: [for (final id in data['points'] as List) ref(id)],
      todoRefs: [for (final id in data['todos'] as List) ref(id)],
      waiting: [
        for (final row in data['waiting'] as List)
          (text: row[0] as String, ref: ref(row[1])),
      ],
    );
  }
}
