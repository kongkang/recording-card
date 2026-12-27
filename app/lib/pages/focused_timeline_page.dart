import 'package:flutter/material.dart';

import '../core/store/app_store.dart';
import '../core/theme/tokens.dart';
import '../services/audio/recording_status.dart';
import '../widgets/day_organization_sheet.dart';
import '../widgets/recording_status_block.dart';
import '../widgets/store_scope.dart';

/// 「今天」只读同一天的本地时间线和已有整理。进入首页或下拉不发起全天整理。
class FocusedTimelinePage extends StatelessWidget {
  const FocusedTimelinePage({
    super.key,
    required this.recordingStatus,
    required this.onExpand,
  });

  final RecordingStatusController recordingStatus;
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final store = StoreScope.of(context);
    final day = store.focusDay;
    final ids = day.visibleIds;
    final c = context.rc;
    final note = TextStyle(color: c.sec, fontSize: 12, height: 1.45);
    final error = store.liveSaveError ?? store.loadError ?? store.syncError;
    return RefreshIndicator(
      key: const Key('focus-home'),
      onRefresh: () async {
        final message = await store.pullToRefresh();
        if (message == null || message.isEmpty || !context.mounted) return;
        await showDialog<void>(
          context: context,
          builder: (ctx) => AlertDialog(
            content: Text(message),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('知道了'),
              ),
            ],
          ),
        );
      },
      child: ListView.builder(
        key: const PageStorageKey('focus-list'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 112),
        itemCount: 1 + (ids.isEmpty ? 1 : ids.length),
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '今天',
                        style: TextStyle(
                          fontSize: 26,
                          fontWeight: FontWeight.bold,
                          color: c.label,
                        ),
                      ),
                    ),
                    TextButton(
                      key: const Key('focus-expand'),
                      onPressed: onExpand,
                      style: TextButton.styleFrom(
                        foregroundColor: c.ink,
                        padding: EdgeInsets.zero,
                      ),
                      child: const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('完整时间线', style: TextStyle(fontSize: 13)),
                          Icon(Icons.chevron_right_rounded, size: 17),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                RecordingStatusBlock(
                  key: const Key('tl-status-block'),
                  controller: recordingStatus,
                  syncActive: store.syncStage != null,
                  loadingActive: store.loading,
                  syncText: store.syncText,
                  syncProgress: store.syncStage == null
                      ? null
                      : store.syncProgress,
                ),
                if (error != null && error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(error, style: note.copyWith(color: c.danger)),
                  ),
                _FocusLead(store: store),
                const SizedBox(height: 24),
                Text(
                  '今天的录音',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: c.ink,
                  ),
                ),
                const SizedBox(height: 10),
              ],
            );
          }
          if (ids.isEmpty) {
            return Container(
              padding: const EdgeInsets.symmetric(vertical: 24, horizontal: 15),
              decoration: daySurface(context),
              child: Text(
                store.loading ? '正在读取录音…' : '今天还没有可查看的录音',
                textAlign: TextAlign.center,
                style: note.copyWith(fontSize: 14),
              ),
            );
          }
          final i = index - 1;
          final e = store.eventByIdOrNull(ids[i]);
          if (e == null) return const SizedBox.shrink();
          const radius = Radius.circular(17);
          final shape = BorderRadius.vertical(
            top: i == 0 ? radius : Radius.zero,
            bottom: i == ids.length - 1 ? radius : Radius.zero,
          );
          final edge = BorderSide(color: c.sep);
          return Material(
            color: c.card,
            borderRadius: shape,
            clipBehavior: Clip.antiAlias,
            child: Ink(
              decoration: BoxDecoration(
                borderRadius: shape,
                border: Border(
                  top: i == 0 ? edge : BorderSide.none,
                  left: edge,
                  right: edge,
                  bottom: i == ids.length - 1 ? edge : BorderSide.none,
                ),
              ),
              child: InkWell(
                key: Key('focus-row-$i'),
                onTap: () => store.openDetail(e.id, fresh: true),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 15),
                  child: Column(
                    children: [
                      if (i != 0) Divider(height: 1, color: c.sep),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 15),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 2, right: 16),
                              child: Text(
                                e.time,
                                style: note.copyWith(
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    e.title.trim().isEmpty ? '录音' : e.title,
                                    style: TextStyle(
                                      color: c.label,
                                      fontSize: 15,
                                      height: 1.4,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 5),
                                  Text(e.dur, style: note),
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.only(top: 10),
                              child: Icon(
                                Icons.chevron_right_rounded,
                                size: 19,
                                color: c.ax,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _FocusLead extends StatelessWidget {
  const _FocusLead({required this.store});
  final AppStore store;

  @override
  Widget build(BuildContext context) {
    final day = store.focusDay;
    final last = day.last;
    final c = context.rc;
    final accent = dayAccent(context);
    final ready = last != null && day.current;
    final (heading, action) = switch (last) {
      _ when day.running => ('正在梳理今天的对话', '查看进度'),
      _ when ready => ('今天的决定和待办', '查看整理'),
      _ when day.failed => ('上次整理未完成', '核对并重试'),
      != null => ('上次整理 · 今天的转写有变化', '更新整理'),
      _ => ('全天智能整理', '整理今天'),
    };
    final message = day.running
        ? '整理完成后，回到这里就能看到结果。'
        : last?.overview ??
              (day.count > 0 ? '把分散在今天的对话，整理成话题、决定和待办。' : '有了今天的转写，就可以按话题整理。');
    final meta = ready && !day.running
        ? '${last.structure.length} 个话题 · ${last.todos.length - last.checkedTodos.length} 项待办'
        : '${day.count} 段转写${day.folded == 0 ? '' : ' · 含 ${day.folded} 段折叠短句'}';
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: daySurface(context, warm: true),
        child: InkWell(
          key: const Key('focus-lead'),
          borderRadius: BorderRadius.circular(16),
          onTap: () {
            // 在点击当下重读范围，旧结果、在途任务都不产生新请求。
            if (ready || day.running) {
              final review = store.reviewDay();
              final existing =
                  review.running ?? (review.cached ? review.previous : null);
              if (existing != null) {
                store.viewDay(existing);
                return;
              }
            }
            showDayReview(context, store);
          },
          child: Padding(
            padding: const EdgeInsets.all(17),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const DayMark(size: 25),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Text(
                        heading,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: accent,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  message,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 17,
                    height: 1.58,
                    fontWeight: FontWeight.w600,
                    color: c.label,
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        meta,
                        style: TextStyle(
                          color: c.sec,
                          fontSize: 12,
                          height: 1.5,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      action,
                      style: TextStyle(
                        fontSize: 13,
                        color: accent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, size: 16, color: accent),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
