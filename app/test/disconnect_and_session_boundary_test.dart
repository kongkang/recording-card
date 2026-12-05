import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/models/recording.dart';
import 'package:recording_card/core/storage/storage.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/services/analysis/chat_completion.dart';
import 'package:recording_card/services/recordings/recording_store.dart';
import 'package:recording_card/services/recordings/segment_projection.dart';
import 'package:recording_card/services/segment/fast_topic_segment_agent.dart';
import 'package:recording_card/services/segment/rolling_clean_segment_service.dart';

import 'support/fake_gateway.dart';
import 'support/harness.dart';

class _RecordingStopSpyChat implements ChatCompletion {
  final List<Map<String, dynamic>> userPayloads = [];

  @override
  Future<String> complete(
    List<ChatMessage> messages, {
    required String model,
    double temperature = 0.1,
    int maxTokens = 2048,
  }) async {
    userPayloads.add(
      jsonDecode(messages.last.content) as Map<String, dynamic>,
    );
    return jsonEncode({
      'sections': [
        {
          'continuesPrevious': false,
          'mergesPreviousParagraph': false,
          'lowValue': false,
          'audioSource': 'conversation',
          'title': '客户合作排期沟通',
          'summary': '双方对齐了本周交付节点与验收时间。',
          'brief': '双方对齐了本周交付节点与验收时间。',
          'overview': '讨论了接口联调与周四真机验收的具体分工。',
          'tags': ['客户沟通', '排期'],
          'paragraphs': [
            {
              'uStart': 0,
              'uEnd': 1,
              'speaker': '说话人 1',
              'text': '这周四前先把核心链路对齐，周五给客户做一轮试用验收。',
            },
          ],
        },
      ],
    });
  }
}

RecordingFile _speechFile({
  required String deviceName,
  required String session,
  required int startAtMs,
  required int durMs,
  required String text,
  bool explicitSessionEnd = false,
}) {
  return RecordingFile(
    deviceName: deviceName,
    session: session,
    seq: 1,
    startAtMs: startAtMs,
    apmPath: '',
    createdAtMs: startAtMs,
    durationMs: durMs,
    stage: RecordingStage.ready,
    explicitSessionEnd: explicitSessionEnd,
    slices: [
      AudioSlice(
        id: 'sl-$deviceName',
        index: 0,
        startMs: 0,
        endMs: durMs,
        wavPath: '/tmp/$deviceName.wav',
      ),
    ],
    utterances: [
      RawUtterance(
        id: 'ut-$deviceName',
        sliceId: 'sl-$deviceName',
        startMs: 0,
        endMs: durMs,
        text: text,
        speakerLabel: '说话人 1',
      ),
    ],
    turns: [
      PolishedTurn(
        id: 'tu-$deviceName',
        startMs: 0,
        endMs: durMs,
        speakerLabel: '说话人 1',
        text: text,
        srcUtteranceIds: ['ut-$deviceName'],
      ),
    ],
    segments: [
      SegmentRecord(
        id: 'seg-$deviceName',
        sessionId: session,
        index: 0,
        startAtMs: startAtMs,
        endAtMs: startAtMs + durMs,
        title: text,
        brief: text,
        longText: text,
        speakerLabels: const ['说话人 1'],
        speakerCount: 1,
        status: SegmentStatus.closed,
        sliceIds: ['sl-$deviceName'],
        turnIds: ['tu-$deviceName'],
        explicitSessionEnd: explicitSessionEnd,
      ),
    ],
  );
}

void main() {
  group('断开设备录音安全性与显式会话边界', () {
    testWidgets('1. 支持板载存储设备录音中点断开：弹出三态询问，「保持录音并断开」不发 stopRecording 且不触发手机兜底', (
      tester,
    ) async {
      final gw = FakeCardGateway(
        devices: const [
          CardDevice(
            id: 'card-v2-1',
            name: 'DYJV2_SAFE01',
            kind: DeviceKind.cardV2,
          ),
        ],
        initialSnapshot: const CardSnapshot(
          batteryLevel: 85,
          isCharging: false,
          wifiOpen: false,
          recording: true,
          recordSession: 'SES00001',
          fwVersion: '3.13',
          fwVersionCode: 313,
          wifiVersion: '1.5.0',
          wifiVersionCode: 15,
          deviceName: 'DYJV2_SAFE01',
          deviceId: 'card-v2-1',
        ),
      );
      final device = DeviceStore(gateway: gw);
      var explicitStopCount = 0;
      device.onExplicitRecordingStopped = (_, _) => explicitStopCount++;
      await device.connectTo(gw.devices.first);
      expect(device.isRecording, isTrue);

      await pumpShell(tester, device: device);
      await tester.tap(find.byKey(const Key('hw-capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.byKey(const Key('dev-disconnect')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('断开设备是否要停止录音？'), findsOneWidget);
      expect(find.byKey(const Key('disconnect-keep-recording')), findsOneWidget);
      expect(find.byKey(const Key('disconnect-confirm')), findsOneWidget);
      expect(find.byKey(const Key('disconnect-cancel')), findsOneWidget);

      await tester.tap(find.byKey(const Key('disconnect-keep-recording')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(device.isConnected, isFalse);
      expect(gw.recordCalls, isNot(contains('stop')));
      expect(device.isPhoneRecording, isFalse);
      expect(device.isPendingForegroundPhoneFailover, isFalse);
      expect(explicitStopCount, 0);
    });

    testWidgets('2. 支持板载存储设备录音中点断开：选「停止录音并断开」会下发 stopRecording 并触发显式停录标记', (
      tester,
    ) async {
      final gw = FakeCardGateway(
        devices: const [
          CardDevice(
            id: 'card-v2-2',
            name: 'DYJV2_SAFE02',
            kind: DeviceKind.cardV2,
          ),
        ],
        initialSnapshot: const CardSnapshot(
          batteryLevel: 85,
          isCharging: false,
          wifiOpen: false,
          recording: true,
          recordSession: 'SES00002',
          fwVersion: '3.13',
          fwVersionCode: 313,
          wifiVersion: '1.5.0',
          wifiVersionCode: 15,
          deviceName: 'DYJV2_SAFE02',
          deviceId: 'card-v2-2',
        ),
      );
      final device = DeviceStore(gateway: gw);
      String? stoppedSession;
      RecordingSourceLane? stoppedLane;
      device.onExplicitRecordingStopped = (sessionId, lane) {
        stoppedSession = sessionId;
        stoppedLane = lane;
      };
      await device.connectTo(gw.devices.first);

      await pumpShell(tester, device: device);
      await tester.tap(find.byKey(const Key('hw-capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.byKey(const Key('dev-disconnect')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.byKey(const Key('disconnect-confirm')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(device.isConnected, isFalse);
      expect(gw.recordCalls, contains('stop'));
      expect(stoppedSession, 'SES00002');
      expect(stoppedLane, RecordingSourceLane.ble);
    });

    testWidgets('3. 纯实时流无板载存储设备（语音AI键盘 V2.1）录音中点断开：不显示保持录音选项并提示不支持离线存储', (
      tester,
    ) async {
      final gw = FakeCardGateway(
        devices: const [
          CardDevice(
            id: 'kbd-1',
            name: 'REAI_VB_KBD01',
            kind: DeviceKind.boardV21,
          ),
        ],
        initialSnapshot: const CardSnapshot(
          batteryLevel: 70,
          isCharging: false,
          wifiOpen: false,
          recording: true,
          recordSession: 'KBD_SES01',
          fwVersion: '1.0.0',
          fwVersionCode: 100,
          wifiVersion: '0.0.0',
          wifiVersionCode: 0,
          deviceName: 'REAI_VB_KBD01',
          deviceId: 'kbd-1',
        ),
      );
      final device = DeviceStore(gateway: gw);
      await device.connectTo(gw.devices.first);

      await pumpShell(tester, device: device);
      await tester.tap(find.byKey(const Key('hw-capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.byKey(const Key('dev-disconnect')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.text('断开设备将停止当前录音'), findsOneWidget);
      expect(find.textContaining('不支持离线存储'), findsOneWidget);
      expect(find.byKey(const Key('disconnect-keep-recording')), findsNothing);
      expect(find.byKey(const Key('disconnect-confirm')), findsOneWidget);

      await tester.tap(find.byKey(const Key('disconnect-confirm')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(device.isConnected, isFalse);
      expect(gw.recordCalls, contains('stop'));
    });

    testWidgets('4. 未在录音时点断开：保留两按钮确认弹层（不展示保持录音按钮）', (tester) async {
      final gw = FakeCardGateway(
        devices: const [
          CardDevice(
            id: 'card-v2-idle',
            name: 'DYJV2_IDLE01',
            kind: DeviceKind.cardV2,
          ),
        ],
        initialSnapshot: const CardSnapshot(
          batteryLevel: 80,
          isCharging: false,
          wifiOpen: false,
          recording: false,
          fwVersion: '3.13',
          fwVersionCode: 313,
          wifiVersion: '1.5.0',
          wifiVersionCode: 15,
          deviceName: 'DYJV2_IDLE01',
          deviceId: 'card-v2-idle',
        ),
      );
      final device = DeviceStore(gateway: gw);
      await device.connectTo(gw.devices.first);

      await pumpShell(tester, device: device);
      await tester.tap(find.byKey(const Key('hw-capsule')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      await tester.tap(find.byKey(const Key('dev-disconnect')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(find.byKey(const Key('disconnect-keep-recording')), findsNothing);
      expect(find.byKey(const Key('disconnect-confirm')), findsOneWidget);
      expect(find.byKey(const Key('disconnect-cancel')), findsOneWidget);
    });

    test('5. SegmentProjection：explicitSessionEnd=true 跨会话绝不合并；断连重连新 sessionId（false）保持连续可缝合', () {
      final base = DateTime(2026, 12, 5, 14, 0, 0).millisecondsSinceEpoch;
      final explicitA = _speechFile(
        deviceName: 'FILE_A.WAV',
        session: 'SES_A',
        startAtMs: base,
        durMs: 60000,
        text: '第一场会议讨论结束，确认周五交付。',
        explicitSessionEnd: true,
      );
      final nextB = _speechFile(
        deviceName: 'FILE_B.WAV',
        session: 'SES_B',
        startAtMs: base + 65000, // 仅隔 5 秒，仍不可跨显式停录会话粘连
        durMs: 60000,
        text: '第二场单独沟通开始，核对采购报价。',
        explicitSessionEnd: true,
      );

      final explicitProj = SegmentProjection.build([explicitA, nextB]);
      expect(explicitProj.events.length, 2);
      expect(SegmentProjection.collectActivityGroups([explicitA, nextB]).length, 2);

      final droppedPart1 = _speechFile(
        deviceName: 'DROP_1.WAV',
        session: 'SES_DROP_1',
        startAtMs: base,
        durMs: 60000,
        text: '我们在说蓝牙意外断连后的续录策略。',
        explicitSessionEnd: false,
      );
      final droppedPart2 = _speechFile(
        deviceName: 'DROP_2.WAV',
        session: 'SES_DROP_2',
        startAtMs: base + 70000, // 断连重连间隔 10 秒且更换了 sessionId
        durMs: 60000,
        text: '重连后继续讲完刚才同一段接口验收方案。',
        explicitSessionEnd: false,
      );

      final reconnectProj = SegmentProjection.build([droppedPart1, droppedPart2]);
      expect(reconnectProj.events.length, 1);
      expect(
        SegmentProjection.collectActivityGroups([droppedPart1, droppedPart2]).length,
        1,
      );
    });

    test('6. RollingCleanSegmentService：显式起停单会话透传 session_boundary_context', () async {
      final tmp = Directory.systemTemp.createTempSync('rc-session-boundary-');
      addTearDown(() async {
        if (tmp.existsSync()) await tmp.delete(recursive: true);
      });
      final chat = _RecordingStopSpyChat();
      final recStore = RecordingStore(
        root: tmp,
        jsonStore: JsonStore(store: InMemoryStore()),
      );
      final topicStore = TopicSegmentationStore(resolveRoot: recStore.root);
      final svc = RollingCleanSegmentService(
        chat: chat,
        model: 'test-model',
        ready: () => true,
        resolveRoot: recStore.root,
      );

      final base = DateTime(2026, 12, 5, 15, 0, 0).millisecondsSinceEpoch;
      final file = _speechFile(
        deviceName: 'MEETING_01.WAV',
        session: 'MEETING_SES',
        startAtMs: base,
        durMs: 120000,
        text: '这周四前先把核心链路对齐，周五给客户做一轮试用验收。',
        explicitSessionEnd: true,
      );

      await recStore.save(file);

      await svc.run(
        [file],
        topicStore: topicStore,
        sessionJustEnded: true,
        wallClockNowMs: base + 180000,
      );

      expect(chat.userPayloads, isNotEmpty);
      final boundary =
          chat.userPayloads.first['session_boundary_context']
              as Map<String, dynamic>?;
      expect(boundary, isNotNull);
      expect(boundary!['isExplicitBoundedSession'], isTrue);
    });
  });
}
