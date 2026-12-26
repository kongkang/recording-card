/// 录音状态机 —— 录音 / 切片待转录计数 / 错误呈现，独立于 UI 与 BLE 实现。
///
/// 只维护可观察状态；真实录音、上传、转写由上层驱动并在关键节点回调。
/// 所有状态变化（phase / pendingSlices / lastError）都会 [notifyListeners]，
/// 无变化时静默，便于 UI 与测试按次数断言。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';

enum RecordingPhase { idle, recording, syncing, transcribing, error }

/// 本机和实时蓝牙共用 16 kHz 单声道输入。只保留最近的音量，不保留音频。
/// 独立通知波形，避免每一帧触发列表和设置页重建。
class RecordingLevels extends ChangeNotifier {
  static const _samplesPerBar = 1280; // 80 ms
  final _levels = List<double>.filled(56, 0);
  int _count = 0;
  double _energy = 0;
  int _cursor = 0;

  int get length => _levels.length;
  double operator [](int i) => _levels[(_cursor + i) % length];

  void addPcm(Uint8List pcm) {
    if (!hasListeners) return;
    final bytes = ByteData.sublistView(pcm);
    var changed = false;
    for (var i = 0; i + 1 < pcm.length; i += 2) {
      final sample = bytes.getInt16(i, Endian.little);
      _energy += sample * sample;
      if (++_count < _samplesPerBar) continue;
      final rms = math.sqrt(_energy / _count);
      _levels[_cursor] = math.sqrt(rms / 12000).clamp(0.0, 1.0);
      _cursor = (_cursor + 1) % length;
      _count = 0;
      _energy = 0;
      changed = true;
    }
    if (changed) notifyListeners();
  }

  void reset() {
    _levels.fillRange(0, length, 0);
    _count = _cursor = 0;
    _energy = 0;
    notifyListeners();
  }
}

class RecordingStatusController extends ChangeNotifier {
  final levels = RecordingLevels();

  @override
  void dispose() {
    levels.dispose();
    super.dispose();
  }

  RecordingPhase _phase = RecordingPhase.idle;
  String? _lastError;
  String? _detail;
  int _pendingSlices = 0;
  int _syncDone = 0;
  int _syncTotal = 0;
  int _elapsedSeconds = 0;
  int _transcribeCycleMinutes = 15;
  double? _progress;

  /// 用户是否仍处于一次录音会话中；转录完成回到 recording 还是 idle 由它决定。
  bool _sessionActive = false;

  RecordingPhase get phase => _phase;

  /// 最近一次错误文案；新录音开始时清空。
  String? get lastError => _lastError;

  /// 当前阶段的可读细节（同步到哪一步 / 剩余多少段）。
  String? get detail => _detail;

  /// 已收到但尚未完成转录的切片数。
  int get pendingSlices => _pendingSlices;

  /// 同步队列已完成段数（已落盘）。
  int get syncDone => _syncDone;

  /// 同步队列总段数（0 表示当前无批量拉取进度）。
  int get syncTotal => _syncTotal;

  /// 本次录音已持续秒数（由设备时钟同步进来）。
  int get elapsedSeconds => _elapsedSeconds;

  /// 同步/处理真实进度（0.0..1.0）；无确定进度时为 null。
  double? get progress => _progress;

  /// 批量转写与整理周期（分钟）。
  int get transcribeCycleMinutes => _transcribeCycleMinutes;

  set transcribeCycleMinutes(int minutes) {
    final next = minutes.clamp(5, 180);
    if (next == _transcribeCycleMinutes) return;
    _transcribeCycleMinutes = next;
    notifyListeners();
  }

  bool get isRecording => _phase == RecordingPhase.recording;

  bool get isTranscribing => _phase == RecordingPhase.transcribing;

  /// 当前是否处于活跃录音会话中（含录音期间后台切片转写态）。
  bool get sessionActive => _sessionActive;

  /// 开始（或重启）一次录音会话，清空上一轮错误与待处理计数。
  void startRecording() {
    levels.reset();
    _sessionActive = true;
    _elapsedSeconds = 0;
    _commit(
      phase: RecordingPhase.recording,
      pendingSlices: 0,
      clearError: true,
      clearDetail: true,
      clearSyncProgress: true,
      clearProgress: true,
    );
  }

  /// 确保录音态可见（下拉刷新或重绘恢复时不重置已录秒数与待转写切片计数）。
  void ensureRecording() {
    _sessionActive = true;
    if (_phase == RecordingPhase.recording ||
        _phase == RecordingPhase.transcribing) {
      return;
    }
    _commit(
      phase: RecordingPhase.recording,
      clearError: true,
      clearDetail: true,
    );
  }

  /// 停止录音：回到 idle 并把待处理计数归零，避免遗留切片继续触发状态。
  void stopRecording() {
    _sessionActive = false;
    _commit(
      phase: RecordingPhase.idle,
      pendingSlices: 0,
      clearDetail: true,
      clearSyncProgress: true,
      clearProgress: true,
    );
  }

  /// 停止录音后进入自动同步：在拉取/转写/整理完成前保持可见。
  ///
  /// 同步是录音会话的收尾阶段：sessionActive 置 false，管线跑完后
  /// updateQueue(active:false) 才会收起到 idle，而不是回到「正在录音」。
  /// 设备约 5 分钟一个切片，积压最多约 30 分钟；同步期间顶部状态块
  /// 表示「最近一段尚未转录完成」。
  void startSync({String detail = '正在整理最近一段…', double? progress}) {
    _sessionActive = false;
    _commit(
      phase: RecordingPhase.syncing,
      detail: detail,
      progress: progress,
      clearProgress: progress == null,
      clearError: true,
      clearSyncProgress: true,
    );
  }

  /// 同步/处理进度：文案来自真实管线（下载 → 切片 → 转写 → 润色 → 分段）。
  ///
  /// 当用户仍处于活跃录音会话（`_sessionActive == true`）时，保持 `recording`/`transcribing`
  /// 相位并仅刷新简洁的 `[syncDone]/[syncTotal]` 段计数，避免 `_phase` 来回切换导致 UI 抖动。
  void updateSync(
    String detail, {
    int? remaining,
    int? done,
    int? total,
    double? progress,
  }) {
    if (_sessionActive) {
      _commit(
        phase:
            (_phase == RecordingPhase.recording ||
                _phase == RecordingPhase.transcribing)
            ? null
            : RecordingPhase.recording,
        pendingSlices: remaining,
        syncDone: done,
        syncTotal: total,
        progress: progress,
      );
      return;
    }
    _commit(
      phase: RecordingPhase.syncing,
      detail: detail,
      pendingSlices: remaining,
      syncDone: done,
      syncTotal: total,
      progress: progress,
    );
  }

  /// 录音中更新切片进度副标题（如「第 1 片本地转写中…」「已存 1 片」），不改变 recording 相位。
  void setRecordingDetail(String? detail) {
    if (!_sessionActive || _phase != RecordingPhase.recording) return;
    _commit(detail: detail, clearDetail: detail == null || detail.isEmpty);
  }

  /// 设备计时同步：Timeline 顶部状态块据此显示「已录 h:mm:ss」。
  void updateElapsed(int seconds) {
    final next = seconds < 0 ? 0 : seconds;
    if (next == _elapsedSeconds) return;
    _elapsedSeconds = next;
    notifyListeners();
  }

  /// 收到一片新音频：仅录音态计数，其他状态（转写中 / 错误 / 空闲）忽略。
  void onSliceReceived() {
    if (_phase != RecordingPhase.recording) return;
    _commit(pendingSlices: _pendingSlices + 1);
  }

  /// 开始一轮转录。
  void onTranscriptionStarted() {
    _commit(phase: RecordingPhase.transcribing);
  }

  /// 一片转录完成：递减 pending；仍有积压保持 transcribing，清空后回录音态；
  /// 若录音已停止则回 idle。已完成数超出待处理数时按 0 处理。
  void onTranscriptionCompleted() {
    final pending = _pendingSlices > 0 ? _pendingSlices - 1 : 0;
    _commit(
      phase: pending > 0
          ? RecordingPhase.transcribing
          : (_sessionActive ? RecordingPhase.recording : RecordingPhase.idle),
      pendingSlices: pending,
    );
  }

  /// 进入错误态并保留可读信息；pending 保持不变，便于重试后继续消费。
  void onError(Object error) {
    _commit(
      phase: RecordingPhase.error,
      lastError: error.toString(),
      clearProgress: true,
    );
  }

  /// 处理管线直接更新队列：剩余片数 + 是否仍在处理。
  ///
  /// 与 [onSliceReceived]/[onTranscriptionCompleted] 的区别是它不做"逐片
  /// 增减"的假设，适合"同步过程中一次拿到总片数"的批处理路径。
  void updateQueue({required int remaining, required bool active}) {
    final pending = remaining < 0 ? 0 : remaining;
    if (active) {
      if (_sessionActive) {
        _commit(
          phase:
              (_phase == RecordingPhase.recording ||
                  _phase == RecordingPhase.transcribing)
              ? null
              : RecordingPhase.recording,
          pendingSlices: pending,
        );
        return;
      }
      _commit(
        phase: RecordingPhase.syncing,
        detail: '正在整理最近一段…',
        pendingSlices: pending,
      );
      return;
    }
    _commit(
      phase: _sessionActive ? RecordingPhase.recording : RecordingPhase.idle,
      pendingSlices: pending,
      clearDetail: true,
      clearSyncProgress: true,
      clearProgress: true,
    );
  }

  void _commit({
    RecordingPhase? phase,
    int? pendingSlices,
    int? syncDone,
    int? syncTotal,
    String? lastError,
    String? detail,
    double? progress,
    bool clearError = false,
    bool clearDetail = false,
    bool clearSyncProgress = false,
    bool clearProgress = false,
  }) {
    final phaseBefore = _phase;
    final pendingBefore = _pendingSlices;
    final syncDoneBefore = _syncDone;
    final syncTotalBefore = _syncTotal;
    final errorBefore = _lastError;
    final detailBefore = _detail;
    final progressBefore = _progress;

    if (phase != null) _phase = phase;
    if (pendingSlices != null) {
      _pendingSlices = pendingSlices < 0 ? 0 : pendingSlices;
    }
    if (clearSyncProgress) {
      _syncDone = 0;
      _syncTotal = 0;
    } else {
      if (syncDone != null) {
        _syncDone = syncDone < 0 ? 0 : syncDone;
      }
      if (syncTotal != null) {
        _syncTotal = syncTotal < 0 ? 0 : syncTotal;
      }
    }
    if (clearDetail) {
      _detail = null;
    } else if (detail != null) {
      _detail = detail;
    }
    if (clearError) {
      _lastError = null;
    } else if (lastError != null) {
      _lastError = lastError;
    }
    if (clearProgress) {
      _progress = null;
    } else if (progress != null && progress.isFinite) {
      _progress = progress.clamp(0.0, 1.0).toDouble();
    }

    final changed =
        _phase != phaseBefore ||
        _pendingSlices != pendingBefore ||
        _syncDone != syncDoneBefore ||
        _syncTotal != syncTotalBefore ||
        _lastError != errorBefore ||
        _detail != detailBefore ||
        _progress != progressBefore;
    if (changed) notifyListeners();
  }
}
