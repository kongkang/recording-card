import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:recording_card/core/device/card_gateway.dart';
import 'package:recording_card/core/platform/bluetooth_permission.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('已绑定 RECPOINT 样机的本地文件传输与解码', (tester) async {
    final bridge = RealCardGateway.maybe()!;
    expect((await const BluetoothPermission().request()).canScan, isTrue);
    final devices = await bridge.scan(timeoutMs: 10000);
    final target = devices.where((d) => d.name == 'REC-NOTE9').single;
    final dir = await Directory.systemTemp.createTemp('recpoint-probe-');
    try {
      await bridge.connect(
        target.id,
        name: target.name,
        deviceKind: DeviceKind.recpointNote.code,
      );
      final snapshot = await bridge.snapshot();
      expect(snapshot.fwVersion, 'V0.37');
      final files = await bridge.files();
      const name = '1796184617.avo';
      expect(files.singleWhere((f) => f.name == name).size, 149760);
      final file = await bridge.download(name, dir.path);
      final digest = await sha256.bind(File(file.path).openRead()).first;
      expect(
        digest.toString(),
        'b156c77e716fe14ea1f48f67948101ee237cfcb797b95e7bf180ca34c7332c05',
      );
      final wav = await bridge.transcode(file.path, '${dir.path}/out.wav');
      expect(wav.samples, 299520);
    } finally {
      await bridge.disconnect();
      await dir.delete(recursive: true);
    }
  });
}
