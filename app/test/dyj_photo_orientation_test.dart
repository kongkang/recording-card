import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/store/device_store.dart';
import 'package:recording_card/services/photos/dyj_photo_orientation.dart';

import 'support/fake_gateway.dart';

Uint8List _buildQuadrantJpeg({
  required int width,
  required int height,
  int? orientation,
}) {
  final canvas = img.Image(width: width, height: height);
  final halfW = width ~/ 2;
  final halfH = height ~/ 2;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      if (x < halfW && y < halfH) {
        canvas.setPixelRgb(x, y, 255, 0, 0); // top-left = red
      } else if (x >= halfW && y < halfH) {
        canvas.setPixelRgb(x, y, 0, 255, 0); // top-right = green
      } else if (x < halfW && y >= halfH) {
        canvas.setPixelRgb(x, y, 0, 0, 255); // bottom-left = blue
      } else {
        canvas.setPixelRgb(x, y, 255, 255, 0); // bottom-right = yellow
      }
    }
  }
  if (orientation != null) {
    canvas.exif.imageIfd.orientation = orientation;
  }
  return Uint8List.fromList(img.encodeJpg(canvas, quality: 95));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DyjPhotoOrientation', () {
    test('EXIF Orientation=6 的 160x120 倒置原图会摆正为 120x160 (Orientation=1) 且二次幂等', () {
      final raw = _buildQuadrantJpeg(width: 160, height: 120, orientation: 6);
      final normalized = DyjPhotoOrientation.normalizeBytes(raw);
      expect(identical(normalized, raw), isFalse);

      final outExif = img.decodeJpgExif(normalized);
      expect(outExif?.imageIfd.orientation, 1);

      final outImg = img.decodeJpg(normalized)!;
      expect(outImg.width, 120);
      expect(outImg.height, 160);

      // 原始横向画布 (Orientation=6):
      // raw top-right(green) 在 Orientation=6 下位于 bottom-right；
      // 补转 180° 后应落回正向 top-left 象限，确保真正与 Orientation=6 倒置语义抵消。
      final tl = outImg.getPixel(10, 10);
      final br = outImg.getPixel(110, 150);
      expect(tl.g, greaterThan(180));
      expect(tl.r, lessThan(80));
      expect(br.b, greaterThan(180));
      expect(br.g, lessThan(80));

      final secondPass = DyjPhotoOrientation.normalizeBytes(normalized);
      expect(identical(secondPass, normalized), isTrue);
    });

    test('缺失 EXIF 方向的横向图逆时针 90 度立正且保持幂等', () {
      final raw = _buildQuadrantJpeg(width: 160, height: 120, orientation: null);
      final normalized = DyjPhotoOrientation.normalizeBytes(raw);
      expect(identical(normalized, raw), isFalse);

      final outExif = img.decodeJpgExif(normalized);
      expect(outExif?.imageIfd.orientation, 1);

      final outImg = img.decodeJpg(normalized)!;
      expect(outImg.width, 120);
      expect(outImg.height, 160);

      final secondPass = DyjPhotoOrientation.normalizeBytes(normalized);
      expect(identical(secondPass, normalized), isTrue);
    });

    test('captureAndFetchDyjPhoto 落盘后原地摆正点一机照片', () async {
      final dir = Directory.systemTemp.createTempSync('dyj_rot_test_');
      addTearDown(() {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      });
      final photoFile = File('${dir.path}/IMG_ROT.JPG')
        ..writeAsBytesSync(
          _buildQuadrantJpeg(width: 160, height: 120, orientation: 6),
        );

      const device = CardDevice(
        id: 'dyj-rot-1',
        name: 'DYJ_ROT_01',
        rssi: -45,
        kind: DeviceKind.dyjV1,
        displayModel: '点一机 V1',
        capabilities: HardwareCapabilities.dyjV1,
      );
      const snap = CardSnapshot(
        batteryLevel: 90,
        isCharging: false,
        recording: false,
        wifiOpen: false,
        fwVersion: '1.1.0',
        fwVersionCode: 10100,
        wifiVersion: '',
        wifiVersionCode: 0,
        deviceName: 'DYJ_ROT_01',
        deviceId: 'dyj-rot-1',
        deviceKind: DeviceKind.dyjV1,
        capabilities: HardwareCapabilities.dyjV1,
      );
      final gw = FakeCardGateway(initialSnapshot: snap, devices: const [device])
        ..onBridgeCommand = (kind, payload) async {
          if (kind == 'camera_capture_and_fetch') {
            return {
              'data': {
                'name': 'IMG_ROT.JPG',
                'path': photoFile.path,
                'downloaded': true,
              },
            };
          }
          return {'ok': true};
        };

      final store = DeviceStore(gateway: gw, autoStart: false);
      addTearDown(store.dispose);
      await store.connectTo(device);
      await store.captureAndFetchDyjPhoto(dir: dir.path);

      final outBytes = photoFile.readAsBytesSync();
      final outExif = img.decodeJpgExif(outBytes);
      final outImg = img.decodeJpg(outBytes)!;
      expect(outExif?.imageIfd.orientation, 1);
      expect(outImg.width, 120);
      expect(outImg.height, 160);
    });

    test('残缺或占位 JPEG 字节流安全原样回退不抛异常', () {
      final stub = Uint8List.fromList(const [0xFF, 0xD8, 0xFF, 0xD9]);
      final out = DyjPhotoOrientation.normalizeBytes(stub);
      expect(identical(out, stub), isTrue);
    });
  });
}
