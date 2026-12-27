import 'dart:convert';

import 'package:recording_card/core/models/record.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/services/ai/day_input.dart';
import 'package:recording_card/services/recordings/segment_projection.dart';

RecordEvent dayEvent(
  String id,
  String time,
  List<String> texts, {
  bool folded = false,
  bool live = false,
  bool raw = true,
  int offset = 0,
  String? title,
  String duration = '45秒',
  List<EventPhoto> photos = const [],
  List<String>? times,
}) {
  final turns = [
    for (final (i, text) in texts.indexed)
      TurnLine('私密声纹标签', text, '${times?[i] ?? time} · 原始转写'),
  ];
  return RecordEvent(
    id: id,
    dayOffset: offset,
    title: title ?? '本机标题-$id',
    brief: '本机摘要',
    longText: '本机润色',
    time: time,
    dur: duration,
    speakers: '私密声纹标签',
    mark: '',
    srcMap: '',
    live: live,
    photos: photos,
    lowValue: folded,
    dialog: raw ? const [] : turns,
    raw: raw ? turns : const [],
  );
}

List<RecordEvent> dayEvents({String correction = '取消明早的检查，等运维通知。'}) => [
  dayEvent('evening', '18:20', ['我会在周五前发分工文档，请同事核对文字。'], raw: false),
  dayEvent(
    'secret-device-01',
    '09:10',
    ['明天早上先检查测试环境，看能不能上线。'],
    photos: const [
      EventPhoto(id: 'private-photo', time: '09:10', path: '/private/test.jpg'),
    ],
  ),
  dayEvent('fold', '11:45', [correction], folded: true),
  dayEvent('noise', '12:12', ['我正在说话'], folded: true),
  dayEvent('live', '19:05', ['还在录音，绝不能现在发送。'], live: true),
  dayEvent('old', '23:55', ['昨天的秘密'], offset: 1),
  dayEvent('silent', '13:01', [], title: '未识别到语音'),
  dayEvent('pending', '14:01', ['…<|zh|>']),
];

Map<String, dynamic> dayResponse({int n = 4}) => {
  'overview': '明早的检查已取消，等待运维通知。周五前发文档。',
  'topics': [
    {
      'name': '测试环境',
      'result': '明早不再检查，等运维通知。',
      'ids': ['r001', 'r002'],
      'items': [
        {'kind': '已取消', 'text': '明早不检查测试环境', 'id': 'r002'},
        {'kind': '原计划', 'text': '明早检查测试环境', 'id': 'r001'},
        {'kind': '等待中', 'text': '等运维通知', 'id': 'r002'},
      ],
    },
    {
      'name': '项目分工',
      'result': '周五前提交文档。',
      'ids': ['r004'],
      'items': [
        {'kind': '待办', 'text': '周五前发分工文档', 'id': 'r004'},
      ],
    },
  ],
  'media': <String>[],
  'noise': ['r003'],
  'other': [for (var i = 4; i < n; i++) DayInput.ref(i)],
};

String dayJson({int n = 4}) => jsonEncode(dayResponse(n: n));

ProjectionResult dayProjection({bool repeated = false}) {
  final now = DateTime.now();
  final base = DateTime(
    now.year,
    now.month,
    now.day,
    11,
    58,
  ).millisecondsSinceEpoch;
  RecordingFile file(int seq) {
    final id = 's$seq';
    final start = base + (seq - 1) * 60000;
    return RecordingFile(
      deviceName: 'local-$seq.WAV',
      session: 'local',
      seq: seq,
      startAtMs: start,
      createdAtMs: start + 60000,
      durationMs: 60000,
      apmPath: '',
      stage: RecordingStage.ready,
      slices: [
        AudioSlice(
          id: id,
          index: seq - 1,
          startMs: 0,
          endMs: 60000,
          wavPath: '',
        ),
      ],
      utterances: [
        RawUtterance(
          id: repeated ? 'u0' : 'u$seq',
          sliceId: id,
          startMs: seq == 1 ? 50000 : 4000,
          endMs: seq == 1 ? 59000 : 17000,
          text: repeated
              ? '还是按原计划周五举行。'
              : seq == 1
              ? '这个会议我们还是按原计划周四举行。'
              : '会议改到周五，时间还是下午两点。',
        ),
      ],
      segments: [
        SegmentRecord(
          id: 'seg-$id',
          sessionId: 'local',
          index: seq - 1,
          startAtMs: start,
          endAtMs: start + 60000,
          title: '周会',
          brief: '',
          status: SegmentStatus.closed,
          sliceIds: [id],
        ),
      ],
    );
  }

  return SegmentProjection.build([file(2), file(1)]);
}
