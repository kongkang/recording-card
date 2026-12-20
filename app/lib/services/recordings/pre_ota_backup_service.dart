/// 固件升级前手机侧自动只读备份服务。
///
/// 在执行主控/Wi-Fi 升级前，先枚举卡上未同步录音并经蓝牙 `keep: true`
/// 只读拷贝到本机安全目录（写入 `backup_manifest.json` 含 SHA-256），绝不删除卡上原件。
/// 对低于 `0.3.20` 的旧主控固件（蓝牙取回会在校验前删源），显式拒绝调用破坏性下载并如实提示。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/device/card_gateway.dart';

enum PreOtaBackupStatus { empty, completed, unsupportedBleReadOnly, failed }

class PreOtaBackupResult {
  const PreOtaBackupResult({
    required this.status,
    required this.totalFiles,
    this.backedUpFiles = 0,
    this.skippedFiles = 0,
    this.backupDir,
    this.message,
    this.error,
  });

  final PreOtaBackupStatus status;
  final int totalFiles;
  final int backedUpFiles;
  final int skippedFiles;
  final String? backupDir;
  final String? message;
  final String? error;
}

class PreOtaBackupService {
  const PreOtaBackupService();

  static const int minKeepCopyFwVersionCode = 320;
  static const String manifestFileName = 'backup_manifest.json';

  static String sanitizeDeviceId(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');
    return cleaned.isEmpty ? 'unknown_card' : cleaned;
  }

  Future<Directory> _resolveBackupDir(
    String deviceId,
    Directory? baseDirOverride,
  ) async {
    final root = baseDirOverride ?? await getApplicationSupportDirectory();
    final dir = Directory(
      '${root.path}/firmware_backup/${sanitizeDeviceId(deviceId)}',
    );
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  Future<Map<String, dynamic>> _loadManifest(File file) async {
    if (!await file.exists()) return <String, dynamic>{};
    try {
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
    } on Object {
      // 损坏的旧清单不阻塞重新备份
    }
    return <String, dynamic>{};
  }

  Future<void> _saveManifestAtomic(File file, Map<String, dynamic> data) async {
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(data), flush: true);
    await tmp.rename(file.path);
  }

  Future<PreOtaBackupResult> backupCardBeforeOta({
    required CardGateway gateway,
    required String deviceId,
    required int fwVersionCode,
    Directory? baseDirOverride,
    void Function(int done, int total, String text)? onProgress,
    DateTime Function()? clock,
  }) async {
    final nowFn = clock ?? DateTime.now;
    List<CardFile> audioFiles;
    try {
      final listed = await gateway.files();
      audioFiles = listed.where((f) => f.isAudioRecording).toList();
    } on Object catch (e) {
      return PreOtaBackupResult(
        status: PreOtaBackupStatus.failed,
        totalFiles: 0,
        error: '无法读取卡上录音列表：$e',
      );
    }

    if (audioFiles.isEmpty) {
      return const PreOtaBackupResult(
        status: PreOtaBackupStatus.empty,
        totalFiles: 0,
        message: '卡上无待备份录音',
      );
    }

    if (fwVersionCode < minKeepCopyFwVersionCode) {
      final total = audioFiles.length;
      return PreOtaBackupResult(
        status: PreOtaBackupStatus.unsupportedBleReadOnly,
        totalFiles: total,
        message:
            '当前主控固件低于 0.3.20，无法经蓝牙只读拷贝（卡上尚有 $total 段未同步录音）；固件升级不会擦除 SD 卡，将直接保留原件继续。',
      );
    }

    Directory dir;
    File manifestFile;
    Map<String, dynamic> manifest;
    try {
      dir = await _resolveBackupDir(deviceId, baseDirOverride);
      manifestFile = File('${dir.path}/$manifestFileName');
      manifest = await _loadManifest(manifestFile);
    } on Object catch (e) {
      return PreOtaBackupResult(
        status: PreOtaBackupStatus.failed,
        totalFiles: audioFiles.length,
        error: '创建本机备份目录失败：$e',
      );
    }

    var backedUp = 0;
    var skipped = 0;
    final total = audioFiles.length;

    for (var i = 0; i < total; i++) {
      final f = audioFiles[i];
      final existing = manifest[f.name];
      if (existing is Map<String, dynamic>) {
        final savedPath = existing['path'] as String?;
        final savedBytes = (existing['bytes'] as num?)?.toInt() ?? 0;
        final sizeMatches = f.size <= 0 ? savedBytes > 0 : savedBytes == f.size;
        if (savedPath != null && savedPath.isNotEmpty && sizeMatches) {
          final localFile = File(savedPath);
          if (await localFile.exists() && await localFile.length() == savedBytes) {
            skipped++;
            continue;
          }
        }
      }

      onProgress?.call(
        i,
        total,
        '正在只读备份卡上录音（${i + 1}/$total，保留原件）…',
      );

      try {
        final dl = await gateway.download(f.name, dir.path, keep: true);
        final localPath = dl.path;
        if (localPath.isEmpty) {
          throw StateError('备份返回空文件路径：${f.name}');
        }
        final localFile = File(localPath);
        if (!await localFile.exists()) {
          throw StateError('备份文件未落盘：${f.name}');
        }
        final actualLen = await localFile.length();
        if (actualLen <= 0) {
          throw StateError('备份文件为空：${f.name}');
        }
        if (f.size > 0 && actualLen != f.size) {
          throw StateError('备份长度不一致：${f.name}（期望 ${f.size}，实际 $actualLen）');
        }
        final digest = await sha256.bind(localFile.openRead()).first;
        manifest[f.name] = <String, dynamic>{
          'fileName': f.name,
          'path': localPath,
          'bytes': actualLen,
          'sha256': digest.toString(),
          'backedUpAt': nowFn().toIso8601String(),
        };
        await _saveManifestAtomic(manifestFile, manifest);
        backedUp++;
      } on Object catch (e) {
        return PreOtaBackupResult(
          status: PreOtaBackupStatus.failed,
          totalFiles: total,
          backedUpFiles: backedUp,
          skippedFiles: skipped,
          backupDir: dir.path,
          error: '备份 ${f.name} 失败：$e',
        );
      }
    }

    onProgress?.call(total, total, '只读备份完成（已保留卡上原件）');
    return PreOtaBackupResult(
      status: PreOtaBackupStatus.completed,
      totalFiles: total,
      backedUpFiles: backedUp,
      skippedFiles: skipped,
      backupDir: dir.path,
      message: skipped > 0
          ? '已只读备份 $backedUp 段录音（跳过已备份 $skipped 段，卡上原件已保留）'
          : '已只读备份 $backedUp 段录音到本机（卡上原件已保留）',
    );
  }
}
