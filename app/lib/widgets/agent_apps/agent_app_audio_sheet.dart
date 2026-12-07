/// Agent-App 音频秒级回听原生弹窗 —— 由沙箱 H5 通过白名单 Bridge `rc:playAudio` 调起。
///
/// 安全与真实性：
/// - 原始 WAV 路径仅在宿主原生 [RawAudioPlayer] 内读取，H5 无法接触文件路径；
/// - 打开后自动 `seekToFileMs(startSec * 1000, autoPlay: true)` 定位回听；
/// - 关闭时回传最后播放秒数，方便销售等应用更新「最近回听」进度，同时支持一键跳回完整记录详情。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/models/record.dart';
import '../../core/store/app_store.dart';
import '../../core/theme/tokens.dart';
import '../../services/agent_apps/agent_app_data_channel.dart';
import '../../services/agent_apps/agent_app_models.dart';
import '../raw_audio_player.dart';

Future<int?> showAgentAppAudioSheet(
  BuildContext context, {
  required AppStore appStore,
  required RecordEvent event,
  int startSec = 0,
  String excerptOverride = '',
  VoidCallback? onOpenDetail,
}) async {
  int latestSec = startSec;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _AgentAppAudioSheetBody(
      appStore: appStore,
      event: event,
      startSec: startSec,
      excerptOverride: excerptOverride,
      onPosSecChanged: (sec) => latestSec = sec,
      onOpenDetail: () {
        Navigator.of(ctx).pop();
        onOpenDetail?.call();
      },
    ),
  );
  return latestSec;
}

class _AgentAppAudioSheetBody extends StatefulWidget {
  const _AgentAppAudioSheetBody({
    required this.appStore,
    required this.event,
    required this.startSec,
    required this.excerptOverride,
    required this.onPosSecChanged,
    this.onOpenDetail,
  });

  final AppStore appStore;
  final RecordEvent event;
  final int startSec;
  final String excerptOverride;
  final ValueChanged<int> onPosSecChanged;
  final VoidCallback? onOpenDetail;

  @override
  State<_AgentAppAudioSheetBody> createState() =>
      _AgentAppAudioSheetBodyState();
}

class _AgentAppAudioSheetBodyState extends State<_AgentAppAudioSheetBody> {
  final GlobalKey<RawAudioPlayerState> _playerKey =
      GlobalKey<RawAudioPlayerState>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        _playerKey.currentState?.seekToFileMs(
          widget.startSec * 1000,
          autoPlay: true,
        ),
      );
    });
  }

  String _findMatchingExcerpt() {
    if (widget.excerptOverride.trim().isNotEmpty) {
      return widget.excerptOverride.trim();
    }
    final view = widget.appStore.segmentViewFor(widget.event.id);
    final targetMs = widget.startSec * 1000;
    if (view != null && view.turns.isNotEmpty) {
      final hit = view.turns.lastWhere(
        (t) => t.startMs <= targetMs,
        orElse: () => view.turns.first,
      );
      return '${widget.appStore.displaySpeaker(widget.event, hit.speakerLabel)}：${hit.text}';
    }
    if (view != null && view.utterances.isNotEmpty) {
      final hit = view.utterances.lastWhere(
        (u) => u.startMs <= targetMs,
        orElse: () => view.utterances.first,
      );
      return hit.text;
    }
    if (widget.event.dialog.isNotEmpty) {
      return widget.event.dialog.first.text;
    }
    return widget.event.brief;
  }

  String _fmtSec(int sec) {
    final s = sec < 0 ? 0 : sec;
    final m = (s ~/ 60).toString().padLeft(2, '0');
    final rem = (s % 60).toString().padLeft(2, '0');
    return '$m:$rem';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final e = widget.event;
    final view = widget.appStore.segmentViewFor(e.id);
    final excerpt = _findMatchingExcerpt();
    final bottomPad = MediaQuery.paddingOf(context).bottom;

    final fileDur = view?.file.durationMs ?? 0;
    final clipStartMs = view != null
        ? (view.segment.startAtMs - view.file.startAtMs).clamp(
            0,
            fileDur > 0 ? fileDur : 1 << 30,
          )
        : null;
    final clipEndMs = (view != null && view.segment.endAtMs != null)
        ? (view.segment.endAtMs! - view.file.startAtMs).clamp(
            clipStartMs ?? 0,
            fileDur > 0 ? fileDur : 1 << 30,
          )
        : null;

    return Container(
      key: const Key('agent-app-audio-sheet'),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
      ),
      padding: EdgeInsets.fromLTRB(20, 10, 20, 20 + bottomPad),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              decoration: BoxDecoration(
                color: c.ax,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      e.title,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: c.label,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${e.time} · ${e.dur} · 从 ${_fmtSec(widget.startSec)} 回听',
                      style: TextStyle(fontSize: 12.5, color: c.sec),
                    ),
                  ],
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: Icon(Icons.close, color: c.sec),
              ),
            ],
          ),
          if (excerpt.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: c.bg,
                borderRadius: BorderRadius.circular(10),
                border: Border(left: BorderSide(color: c.label, width: 2.5)),
              ),
              child: Text(
                excerpt,
                style: TextStyle(fontSize: 13.5, height: 1.5, color: c.label),
              ),
            ),
          ],
          const SizedBox(height: 14),
          RawAudioPlayer(
            key: _playerKey,
            fileKey: view?.file.deviceName ?? e.id,
            wavPath: view?.file.wavPath,
            durationHintMs: view?.file.durationMs,
            clipStartMs: clipStartMs,
            clipEndMs: clipEndMs,
            allowDelete: false,
            padding: EdgeInsets.zero,
            onFilePositionChanged: (ms) {
              if (ms != null) {
                widget.onPosSecChanged(ms ~/ 1000);
              }
            },
          ),
          if (widget.onOpenDetail != null) ...[
            const SizedBox(height: 12),
            OutlinedButton(
              key: const Key('agent-app-audio-open-detail'),
              onPressed: widget.onOpenDetail,
              style: OutlinedButton.styleFrom(
                foregroundColor: c.label,
                side: BorderSide(color: c.sep),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(11),
                ),
                padding: const EdgeInsets.symmetric(vertical: 11),
              ),
              child: const Text(
                '查看完整记录详情 ›',
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 测试辅助：验证从授权记录里提取秒级切片。
List<AgentAppRecordPayload> buildAgentAppRecordsSnapshot(
  AppStore store,
  AgentAppPackage pkg,
) => AgentAppDataChannel().buildAuthorizedRecords(store, pkg);
