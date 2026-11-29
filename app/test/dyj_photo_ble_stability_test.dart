import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/store/app_store.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/services/photos/photo_library_service.dart';

import 'support/fake_gateway.dart';

class _ControlledSyncGateway extends FakeCardGateway {
  _ControlledSyncGateway({super.initialSnapshot, super.devices});

  Completer<List<CameraSyncItem>>? activeSyncCompleter;
  int activeConcurrentSyncs = 0;
  int maxConcurrentSyncs = 0;

  @override
  Future<List<CameraSyncItem>> syncCameraMedia(
    String dir, {
    String? serverOrigin,
  }) async {
    syncCameraCalls++;
    callLog.add('camera.sync');
    activeConcurrentSyncs++;
    if (activeConcurrentSyncs > maxConcurrentSyncs) {
      maxConcurrentSyncs = activeConcurrentSyncs;
    }
    try {
      final c = activeSyncCompleter;
      if (c != null) {
        return await c.future;
      }
      return const [];
    } finally {
      activeConcurrentSyncs--;
    }
  }
}

void main() {
  const dyjDevice = CardDevice(
    id: 'dyj-v1-1',
    name: 'DYJ_HOME_01',
    rssi: -52,
    kind: DeviceKind.dyjV1,
    displayModel: '点一机 V1',
    capabilities: HardwareCapabilities.dyjV1,
  );

  const dyjSnapshot = CardSnapshot(
    batteryLevel: 85,
    isCharging: false,
    wifiOpen: true,
    recording: false,
    fwVersion: '0.8.15',
    fwVersionCode: 815,
    wifiVersion: '',
    wifiVersionCode: 0,
    deviceName: 'DYJ_HOME_01',
    deviceId: 'dyj-v1-1',
    deviceKind: DeviceKind.dyjV1,
    capabilities: HardwareCapabilities.dyjV1,
  );

  group('DYJ V1 连续拍照蓝牙保活与重连防拥塞回归', () {
    testWidgets(
      '1. 连续两次 captureAndFetchDyjPhoto 期间 isCameraCaptureInFlight 顺延心跳不误判掉线',
      (tester) async {
        final gw = FakeCardGateway(
          initialSnapshot: dyjSnapshot,
          devices: const [dyjDevice],
        );
        final completer1 = Completer<Map<String, dynamic>>();
        final completer2 = Completer<Map<String, dynamic>>();
        var captureCall = 0;
        gw.onBridgeCommand = (kind, payload) async {
          if (kind == 'camera_capture_and_fetch') {
            captureCall++;
            return captureCall == 1 ? completer1.future : completer2.future;
          }
          return {'ok': true};
        };

        final store = DeviceStore(gateway: gw, autoStart: true);
        try {
          await store.restoreLink();
          await store.connectTo(dyjDevice);
          await tester.pump(const Duration(milliseconds: 200));

          final baseSnapshots = gw.snapshotCalls;
          gw.failSnapshot = CardException.disconnected();

          final f1 = store.captureAndFetchDyjPhoto(dir: '/tmp');
          expect(store.isCameraCaptureInFlight, isTrue);

          // 超过 30s 待机心跳阈值，但拍照回传占用串行队列期间不应探测掉线或释放链路
          await tester.pump(const Duration(seconds: 35));
          expect(store.isConnected, isTrue);
          expect(gw.snapshotCalls, baseSnapshots);
          expect(gw.disconnectCalls, 0);

          completer1.complete({'name': 'IMG_1.JPG', 'localPath': '/tmp/IMG_1.JPG'});
          await f1;
          expect(store.isCameraCaptureInFlight, isFalse);

          // 紧接着拍第 2 张，再次占满 35s，同样稳定保持已连接
          final f2 = store.captureAndFetchDyjPhoto(dir: '/tmp');
          expect(store.isCameraCaptureInFlight, isTrue);
          await tester.pump(const Duration(seconds: 35));
          expect(store.isConnected, isTrue);
          expect(gw.snapshotCalls, baseSnapshots);
          expect(gw.disconnectCalls, 0);

          completer2.complete({'name': 'IMG_2.JPG', 'localPath': '/tmp/IMG_2.JPG'});
          await f2;
          expect(store.isCameraCaptureInFlight, isFalse);

          // 拍照完全结束后，空闲 35s 恢复正常看门狗探测
          await tester.pump(const Duration(seconds: 35));
          expect(gw.snapshotCalls, greaterThan(baseSnapshots));
        } finally {
          store.dispose();
        }
      },
    );

    testWidgets(
      '2. 连拍触发多次 camera.capture 时 syncHardwareCameraPhotos 串行合并且顺延看门狗',
      (tester) async {
        final root = Directory.systemTemp.createTempSync('rc_cam_coalesce_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final gw = _ControlledSyncGateway(
          initialSnapshot: dyjSnapshot,
          devices: const [dyjDevice],
        );
        final firstSync = Completer<List<CameraSyncItem>>();
        gw.activeSyncCompleter = firstSync;

        final photoLib = PhotoLibraryService(
          directoryOverride: () async => root,
        );
        final appStore = AppStore(loadPersistedState: false)
          ..photoLibrary = photoLib
          ..hardwareMediaBackupEnabled = (() => true);

        late final DeviceStore devStore;
        devStore = DeviceStore(gateway: gw, autoStart: true)
          ..isExternalBleSyncBusy = (() => appStore.isHardwareCameraSyncBusy)
          ..onHardwarePhotoCaptured = () {
            if (gw.current != null && !devStore.isCameraCaptureInFlight) {
              unawaited(appStore.syncHardwareCameraPhotos(gw));
            }
          };

        try {
          await devStore.restoreLink();
          await devStore.connectTo(dyjDevice);
          await tester.pump(const Duration(milliseconds: 200));

          // 第 1 次与第 2 次 EVT:camera.capture 连续到达
          gw.pushCameraEvent(name: 'IMG_A.JPG');
          await devStore.pollEventsNow();
          await tester.pump();
          expect(appStore.isHardwareCameraSyncBusy, isTrue);
          expect(gw.syncCameraCalls, 1);

          gw.pushCameraEvent(name: 'IMG_B.JPG');
          await devStore.pollEventsNow();
          await tester.pump();
          // 并发请求被合并排队，绝不重叠打爆 BLE 串行队列
          expect(gw.syncCameraCalls, 1);
          expect(gw.maxConcurrentSyncs, 1);

          // 同步期间超过 35s，isExternalBleSyncBusy 保护看门狗不误判断开
          final baseSnapshots = gw.snapshotCalls;
          gw.failSnapshot = CardException.disconnected();
          await tester.pump(const Duration(seconds: 35));
          expect(devStore.isConnected, isTrue);
          expect(gw.snapshotCalls, baseSnapshots);

          // 放行第 1 轮，自动触发合并后的第 2 轮（不会多出第 3 轮）
          gw.activeSyncCompleter = null;
          firstSync.complete(const []);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 20));

          expect(gw.syncCameraCalls, 2);
          expect(gw.maxConcurrentSyncs, 1);
          expect(appStore.isHardwareCameraSyncBusy, isFalse);

          // 正在 captureAndFetchDyjPhoto 期间收到 camera.capture 事件，不额外叠发 camera.sync
          final capCompleter = Completer<Map<String, dynamic>>();
          gw.onBridgeCommand = (kind, payload) async {
            if (kind == 'camera_capture_and_fetch') return capCompleter.future;
            return {'ok': true};
          };
          final capFuture = devStore.captureAndFetchDyjPhoto(dir: root.path);
          gw.pushCameraEvent(name: 'IMG_C.JPG');
          await devStore.pollEventsNow();
          await tester.pump();
          expect(gw.syncCameraCalls, 2);
          capCompleter.complete({'name': 'IMG_C.JPG', 'localPath': '${root.path}/IMG_C.JPG'});
          await capFuture;
        } finally {
          devStore.dispose();
          appStore.dispose();
        }
      },
    );

    testWidgets(
      '3. 后台重连标记 background=true 短预算，且用户主动扫描会清掉挂起的后台重连退避',
      (tester) async {
        final gw = FakeCardGateway(
          initialSnapshot: dyjSnapshot,
          devices: const [dyjDevice],
        );
        final store = DeviceStore(
          gateway: gw,
          autoStart: true,
          backgroundReconnectDelays: const [Duration(seconds: 4)],
        );
        addTearDown(store.dispose);

        await store.restoreLink();
        await store.connectTo(dyjDevice);
        await tester.pump(const Duration(milliseconds: 100));
        expect(gw.connectBackgroundHistory, [false]);

        // 触发掉线，并在初次快重连失败后挂起后台自动重连（delay=4s）
        gw.failSnapshot = CardException.disconnected();
        gw.failConnect = const CardException(CardErrorKind.device, 'out_of_range');
        await tester.pump(const Duration(seconds: 35));
        await tester.pump(const Duration(milliseconds: 200));
        expect(store.isBackgroundReconnectArmed, isTrue);

        // 让第 1 次后台重连也走完，确认它显式携带 background=true
        await tester.pump(const Duration(seconds: 5));
        expect(gw.connectBackgroundHistory.last, isTrue);
        final callsBeforeUserScan = gw.connectCalls;

        // 用户手动点「重新扫描」后，应立刻清除后台自动重连挂起，不再继续偷连占队
        gw.failConnect = null;
        gw.failSnapshot = null;
        await store.startScan(userInitiated: true);
        expect(store.isBackgroundReconnectArmed, isFalse);

        await tester.pump(const Duration(seconds: 10));
        expect(gw.connectCalls, callsBeforeUserScan);
      },
    );

    testWidgets(
      '4. 建连与重连前残留的历史 disconnected 事件被游标跳过，不再触发幽灵二次/三次重连',
      (tester) async {
        final gw = FakeCardGateway(
          initialSnapshot: dyjSnapshot,
          devices: const [dyjDevice],
        );
        // 模拟前一次断开后 Rust 事件环形队列尚存的历史 disconnected 事件
        gw.pushDisconnectedEvent();

        final store = DeviceStore(gateway: gw, autoStart: true);
        try {
          await store.connectTo(dyjDevice);
          expect(store.isConnected, isTrue);
          final callsAfterConnect = gw.connectCalls;

          // 推进多个 200ms 事件轮询周期：不应再重连，也不应释放链路
          await tester.pump(const Duration(seconds: 2));
          expect(store.isConnected, isTrue);
          expect(gw.connectCalls, callsAfterConnect);
          expect(gw.disconnectCalls, 0);

          // 只有连接之后真正新到来的 disconnected 才会触发重连
          gw.pushDisconnectedEvent();
          await tester.pump(const Duration(milliseconds: 800));
          expect(gw.connectCalls, greaterThan(callsAfterConnect));
          expect(store.isConnected, isTrue);
        } finally {
          store.dispose();
        }
      },
    );

    testWidgets(
      '5. 看门狗遇到单次 CardException.timeout 走 2s 二次确认不秒断，连续 2 次超时或明确 disconnected 才重连',
      (tester) async {
        final gw = FakeCardGateway(
          initialSnapshot: dyjSnapshot,
          devices: const [dyjDevice],
        );
        final store = DeviceStore(gateway: gw, autoStart: true);
        try {
          await store.connectTo(dyjDevice);
          await tester.pump(const Duration(milliseconds: 100));
          final callsAfterConnect = gw.connectCalls;

          // 单次瞬态超时：待机满 30s 触发首次探测失败 -> 保持已连接，2s 后二次确认
          gw.failSnapshot = CardException.timeout();
          await tester.pump(const Duration(seconds: 31));
          expect(store.isConnected, isTrue);
          expect(gw.disconnectCalls, 0);
          expect(gw.connectCalls, callsAfterConnect);

          // 若在 2s 二次确认前链路恢复，计数清零并稳定保持连接
          gw.failSnapshot = null;
          await tester.pump(const Duration(seconds: 3));
          expect(store.isConnected, isTrue);
          expect(gw.disconnectCalls, 0);
          expect(gw.connectCalls, callsAfterConnect);

          // 若连续两次超时（27s 跨过 30s 门槛触发第 1 次超时 + 2s 后二次确认），则确认掉线并触发重连
          gw.failSnapshot = CardException.timeout();
          await tester.pump(const Duration(seconds: 27));
          expect(gw.disconnectCalls, 0);
          await tester.pump(const Duration(seconds: 2));
          expect(gw.disconnectCalls, greaterThanOrEqualTo(1));
          expect(gw.connectCalls, greaterThan(callsAfterConnect));

          // 明确 CardException.disconnected() 仍保持单次即判掉线
          final beforeExplicitDrop = gw.disconnectCalls;
          gw.failSnapshot = CardException.disconnected();
          await tester.pump(const Duration(seconds: 31));
          expect(gw.disconnectCalls, greaterThan(beforeExplicitDrop));
        } finally {
          store.dispose();
        }
      },
    );
  });
}
