/// 点一机 V1 硬件拍照像素方向归一化。
///
/// 点一机 V1（Spreadtrum 方案，无硬件陀螺仪）产出的 `1600×1200` JPEG 固定写入 `EXIF Orientation = 6`，
/// 因镜头模组物理倒装，按 `Orientation = 6` 顺时针旋转 90° 显示后会呈 **180° 倒置**。
/// 注意：`package:image` 的 `decodeJpg` 会在解码阶段自动按 EXIF 旋转像素并清除 `orientation`；
/// 因此需先用 `decodeJpgExif` 读取原始 `Orientation`：
/// - `Orientation == 6` 时，`decodeJpg` 后像素已转为 `1200×1600` 但仍倒置 180°，再旋转 `180°` 即正；
/// - 若固件未写方向或写为 `1`（解码后仍为 `width > height` 横屏），逆时针旋转 `90°`（`angle: 270`）立正；
/// - 已正立的 `1200×1600` (`Orientation == 1` 或 `null`) 原样返回，保证严格幂等。
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

class DyjPhotoOrientation {
  const DyjPhotoOrientation._();

  /// 将单张点一机 JPEG 字节流归一化为正向竖屏像素、`EXIF Orientation = 1`。
  /// 对残缺、占位或非标准 JPEG 字节流安全回退原样返回，不抛异常。
  static Uint8List normalizeBytes(Uint8List jpegBytes) {
    if (jpegBytes.isEmpty) return jpegBytes;
    try {
      final rawExif = img.decodeJpgExif(jpegBytes);
      final rawOrientation = rawExif?.imageIfd.orientation;
      final decoded = img.decodeJpg(jpegBytes);
      if (decoded == null) return jpegBytes;

      final img.Image upright;
      if (rawOrientation == 6) {
        // decodeJpg 已按 EXIF=6 将原图转成竖屏像素，再补转 180° 即可彻底摆正。
        upright = img.copyRotate(decoded, angle: 180);
      } else if (decoded.width > decoded.height &&
          (rawOrientation == null || rawOrientation == 1)) {
        // 若固件省略 Orientation（保留原始横向采样），直接顺时针 270°（逆时针 90°）立正。
        upright = img.copyRotate(decoded, angle: 270);
      } else {
        return jpegBytes;
      }

      if (rawExif != null) {
        upright.exif = img.ExifData.from(rawExif);
      }
      upright.exif.imageIfd.orientation = 1;
      return Uint8List.fromList(img.encodeJpg(upright, quality: 92));
    } on Object {
      return jpegBytes;
    }
  }

  /// 在后台 Isolate 中原地归一化 JPEG 文件；未发生修改、文件不可读或非标准 JPEG 时安全返回 `false`。
  static Future<bool> normalizeFileInPlace(String path) async {
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    final tmp = File('$trimmed.rot.tmp');
    try {
      final file = File(trimmed);
      if (!file.existsSync()) return false;
      final raw = await file.readAsBytes();
      if (raw.isEmpty) return false;

      final normalized = await Isolate.run(() => normalizeBytes(raw));
      if (identical(normalized, raw)) {
        return false;
      }

      await tmp.writeAsBytes(normalized, flush: true);
      await tmp.rename(trimmed);
      return true;
    } on Object {
      if (tmp.existsSync()) {
        try {
          tmp.deleteSync();
        } on Object {
          // 忽略清理失败
        }
      }
      return false;
    }
  }
}
