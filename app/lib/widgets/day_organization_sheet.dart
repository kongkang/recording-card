import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/models/summary.dart';
import '../core/store/app_store.dart';
import '../core/theme/tokens.dart';
import '../services/ai/day_input.dart';
import '../services/ai/gemini_day_organizer.dart';

Color dayAccent(BuildContext context) =>
    context.rc.isDark ? const Color(0xffffa677) : const Color(0xffa7441b);

BoxDecoration daySurface(BuildContext context, {bool warm = false}) {
  final c = context.rc;
  return BoxDecoration(
    color: warm ? null : c.card,
    gradient: warm
        ? LinearGradient(
            colors: [
              Color.alphaBlend(
                const Color(
                  0xfff7933d,
                ).withValues(alpha: c.isDark ? .12 : .075),
                c.card,
              ),
              c.card,
            ],
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          )
        : null,
    borderRadius: BorderRadius.circular(16),
    border: Border.all(
      color: warm ? dayAccent(context).withValues(alpha: .21) : c.sep,
    ),
  );
}

class DayMark extends StatelessWidget {
  const DayMark({super.key, this.size = 36});
  final double size;
  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: Size.square(size), painter: const _Sunrise());
}

class _Sunrise extends CustomPainter {
  const _Sunrise();
  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 36);
    final p = Paint()..color = const Color(0xffffe7d3);
    canvas.drawCircle(const Offset(18, 18), 18, p);
    p.color = const Color(0xfff57c40);
    canvas.drawArc(
      const Rect.fromLTWH(10, 11, 16, 16),
      math.pi,
      math.pi,
      true,
      p,
    );
    p
      ..strokeWidth = 1.8
      ..strokeCap = StrokeCap.round;
    for (final i in [-2, -1, 0, 1, 2]) {
      final a = i * math.pi / 5;
      Offset point(double r) =>
          Offset(18 + math.sin(a) * r, 18 - math.cos(a) * r);
      canvas.drawLine(point(10), point(12.6), p);
    }
    p.color = const Color(0xffbd4920);
    for (var i = 0; i < 3; i++) {
      final y = 21.5 + i * 3.5;
      canvas.drawLine(Offset(7.0 + i * 3, y), Offset(29.0 - i * 3, y), p);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Sunrise oldDelegate) => false;
}

class DayEntry extends StatelessWidget {
  const DayEntry({super.key, required this.store});
  final AppStore store;
  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: daySurface(context, warm: true),
        child: InkWell(
          key: const Key('day-entry'),
          borderRadius: BorderRadius.circular(16),
          onTap: () => showDayReview(context, store),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 12),
            child: Row(
              children: [
                const DayMark(),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '全天智能整理',
                        style: TextStyle(
                          fontSize: 15,
                          color: c.label,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        store.dayEntryNote,
                        style: TextStyle(
                          fontSize: 12,
                          color: c.sec,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 6),
                Icon(Icons.chevron_right, size: 19, color: c.ax),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

Future<void> showDayReview(BuildContext context, AppStore store) async {
  if (store.selMode && !store.daySelected) store.selRange('today');
  final wide = MediaQuery.sizeOf(context).width >= 720;
  final body = _ReviewSheet(store: store, wide: wide);
  if (wide) {
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: context.rc.card,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 510),
          child: body,
        ),
      ),
    );
  } else {
    await showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.rc.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => body,
    );
  }
}

class _ReviewSheet extends StatefulWidget {
  const _ReviewSheet({required this.store, required this.wide});
  final AppStore store;
  final bool wide;
  @override
  State<_ReviewSheet> createState() => _ReviewSheetState();
}

class _ReviewSheetState extends State<_ReviewSheet> {
  late DayReview review = widget.store.reviewDay();
  bool changed = false;
  bool expanded = false;
  bool closing = false;
  void close() {
    closing = true;
    Navigator.pop(context);
  }

  void confirm() {
    if (closing) return;
    final store = widget.store;
    final issue = review.issue;
    if (issue != null) {
      close();
      if (issue.route != null) {
        if (store.selMode) store.cancelSummary();
        store.go(RootTab.setting);
        store.openSettingSub(issue.route!);
      }
      return;
    }
    if (store.confirmDay(review)) {
      close();
    } else {
      setState(() {
        review = store.reviewDay();
        changed = true;
        expanded = false;
      });
    }
  }

  String get intro {
    if (review.running != null) return '今天的内容正在整理中，可以直接查看进度。';
    if (review.cached) return '内容没有变化，可直接查看上次整理，不会重复计费。';
    if (review.previous case final old?) {
      final ids = old.srcIds.toSet();
      final n = review.input.rows.where((r) => !ids.contains(r.id)).length;
      return n > 0 ? '今天新增 $n 段转写。更新会重新整理全天转写。' : '今天的转写有变化。更新会重新整理全天内容。';
    }
    return '按话题梳理今天的决定、变更和待办。';
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final d = review.input;
    final issue = review.issue;
    final notice = issue != null
        ? (issue.title, issue.detail)
        : changed
        ? ('整理范围已变化', '请重新核对下方记录，再决定是否继续。')
        : review.willSend && review.error != null
        ? ('上次整理未完成', '${review.error} 已保留原记录，重试可能再次计费。')
        : null;
    final note = TextStyle(fontSize: 12.5, color: c.sec, height: 1.5);
    final radii = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
    );
    return SafeArea(
      top: false,
      child: ConstrainedBox(
        key: const Key('day-review'),
        constraints: BoxConstraints(
          maxHeight:
              MediaQuery.sizeOf(context).height * (widget.wide ? .86 : .9),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 22, 20, 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const DayMark(size: 42),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '全天智能整理',
                                style: TextStyle(
                                  color: c.label,
                                  fontSize: 19,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '外脑 · ${GeminiDayOrganizer.modelLabel}',
                                style: note,
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          key: const Key('day-close'),
                          tooltip: '关闭',
                          onPressed: close,
                          icon: Icon(
                            Icons.close_rounded,
                            color: c.sec,
                            size: 20,
                          ),
                          style: IconButton.styleFrom(backgroundColor: c.bg),
                        ),
                      ],
                    ),
                    if (notice != null)
                      Container(
                        key: const Key('day-notice'),
                        margin: const EdgeInsets.only(top: 16),
                        decoration: daySurface(context, warm: true),
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              notice.$1,
                              style: TextStyle(
                                color: dayAccent(context),
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(notice.$2, style: note.copyWith(color: c.ink)),
                          ],
                        ),
                      ),
                    if (issue == null) ...[
                      const SizedBox(height: 20),
                      Text(
                        intro,
                        style: TextStyle(
                          fontSize: 15,
                          color: c.ink,
                          height: 1.55,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Container(
                        decoration: BoxDecoration(
                          color: c.bg,
                          border: Border.all(color: c.sep),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Column(
                          children: [
                            InkWell(
                              key: const Key('day-scope'),
                              onTap: () => setState(() => expanded = !expanded),
                              borderRadius: BorderRadius.circular(16),
                              child: Padding(
                                padding: const EdgeInsets.all(15),
                                child: Column(
                                  children: [
                                    Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            '今天 · ${d.rows.length} 段转写',
                                            style: TextStyle(
                                              color: c.label,
                                              fontSize: 15,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          ),
                                        ),
                                        Icon(
                                          expanded
                                              ? Icons.expand_less
                                              : Icons.expand_more,
                                          color: c.ax,
                                          size: 20,
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 16),
                                    SizedBox(
                                      height: 20,
                                      width: double.infinity,
                                      child: CustomPaint(
                                        painter: _ScopePainter(d, c.ink, c.sep),
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Row(
                                      children: [
                                        Text(
                                          DayInput.clock(d.startMs),
                                          style: note,
                                        ),
                                        Expanded(
                                          child: Text(
                                            d.foldedIds.isEmpty
                                                ? ''
                                                : '含 ${d.foldedIds.length} 段折叠短句',
                                            textAlign: TextAlign.center,
                                            style: note.copyWith(
                                              color: dayAccent(context),
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          DayInput.clock(d.endMs),
                                          style: note,
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            if (expanded)
                              ConstrainedBox(
                                constraints: const BoxConstraints(
                                  maxHeight: 192,
                                ),
                                child: ListView.builder(
                                  primary: false,
                                  shrinkWrap: true,
                                  itemCount: d.rows.length,
                                  itemBuilder: (ctx, i) {
                                    final row = d.rows[i];
                                    return Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        14,
                                        6,
                                        14,
                                        10,
                                      ),
                                      child: Row(
                                        children: [
                                          Text(
                                            DayInput.clock(row.startMs),
                                            style: note,
                                          ),
                                          const SizedBox(width: 10),
                                          Expanded(
                                            child: Text(
                                              row.title,
                                              style: note.copyWith(
                                                color: c.ink,
                                              ),
                                              maxLines: 2,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ),
                                          if (row.folded)
                                            Text(
                                              '折叠短句',
                                              style: note.copyWith(
                                                color: dayAccent(context),
                                              ),
                                            ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ),
                          ],
                        ),
                      ),
                      if (d.skipped > 0)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(
                            '另有 ${d.skipped} 段正在录制或还没有转写，本次不包含。',
                            style: note,
                          ),
                        ),
                      if (review.willSend)
                        Padding(
                          padding: const EdgeInsets.only(top: 14),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.lock_outline_rounded,
                                size: 16,
                                color: c.sec,
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  '只发文字和时间，录音、图片和声纹留在本机。\n整理会使用外脑积分。',
                                  style: note,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                    if (review.previous != null &&
                        !review.cached &&
                        review.running == null)
                      TextButton(
                        key: const Key('day-previous'),
                        onPressed: () {
                          close();
                          widget.store.viewDay(review.previous!);
                        },
                        child: const Text('查看上次整理 ›'),
                      ),
                  ],
                ),
              ),
            ),
            Padding(
              padding: EdgeInsets.fromLTRB(20, 12, 20, widget.wide ? 22 : 18),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      key: const Key('day-manual'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: c.label,
                        side: BorderSide(color: c.sep),
                        shape: radii,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 46),
                      ),
                      onPressed: () {
                        close();
                        widget.store.useManualSelection();
                      },
                      child: const Text('改为手选'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    flex: 1,
                    child: FilledButton(
                      key: const Key('day-confirm'),
                      style: FilledButton.styleFrom(
                        backgroundColor: c.label,
                        foregroundColor: c.onLabel,
                        shape: radii,
                        padding: const EdgeInsets.symmetric(horizontal: 6),
                        minimumSize: const Size(0, 46),
                      ),
                      onPressed: confirm,
                      child: Text(review.action, textAlign: TextAlign.center),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ScopePainter extends CustomPainter {
  const _ScopePainter(this.input, this.ink, this.divider);
  final DayInput input;
  final Color ink;
  final Color divider;
  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = divider
      ..strokeWidth = 1;
    final mid = size.height / 2;
    canvas.drawLine(Offset(0, mid), Offset(size.width, mid), p);
    for (var i = 1; i < 24; i++) {
      final x = size.width * i / 24;
      canvas.drawLine(Offset(x, mid - 3), Offset(x, mid + 3), p);
    }
    double x(int ms) =>
        (ms - input.startMs) /
        math.max(1, input.endMs - input.startMs) *
        (size.width - 4);
    for (final folded in [false, true]) {
      p.color = folded ? const Color(0xffdc4b24) : ink;
      for (final row in input.rows.where((r) => r.folded == folded)) {
        final left = x(row.startMs);
        final h = folded ? 6.0 : 9.0;
        final rect = Rect.fromLTRB(
          left,
          mid - h,
          math.max(left + 4, x(row.endMs)),
          mid + h,
        );
        canvas.drawRRect(
          RRect.fromRectAndRadius(rect, const Radius.circular(5)),
          p,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_ScopePainter old) =>
      input != old.input || ink != old.ink || divider != old.divider;
}

class DayTimelineCard extends StatelessWidget {
  const DayTimelineCard({super.key, required this.store, required this.card});
  final AppStore store;
  final SummaryCard card;
  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final done = card.state == SummaryState.done;
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: daySurface(context),
        child: InkWell(
          key: Key('card-${card.id}'),
          borderRadius: BorderRadius.circular(16),
          onTap: store.selMode ? null : () => store.viewDay(card),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const DayMark(size: 24),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        card.title ?? '全天智能整理',
                        style: TextStyle(
                          fontSize: 15,
                          color: c.label,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    Icon(Icons.chevron_right, color: c.ax, size: 18),
                  ],
                ),
                const SizedBox(height: 8),
                Text(
                  done
                      ? 'Gemini · ${card.srcIds.length} 段转写 · ${card.structure.length} 个话题 · ${card.todos.length} 项待办'
                      : card.error ?? 'Gemini · ${card.srcIds.length} 段转写',
                  style: TextStyle(fontSize: 12, color: c.sec, height: 1.45),
                ),
                if (done) ...[
                  const SizedBox(height: 7),
                  Text(
                    card.overview ?? '',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: c.ink, fontSize: 14, height: 1.5),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
