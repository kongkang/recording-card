part of 'summary_result_page.dart';

class _DayProgress extends StatefulWidget {
  const _DayProgress({required this.store, required this.card});
  final AppStore store;
  final SummaryCard card;
  @override
  State<_DayProgress> createState() => _DayProgressState();
}

class _DayProgressState extends State<_DayProgress> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    if (widget.card.state == SummaryState.generating) {
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (widget.card.state != SummaryState.generating) {
          timer.cancel();
          return;
        }
        setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = widget.store;
    final card = widget.card;
    final failed = card.state == SummaryState.failed;
    final c = context.rc;
    final start = int.tryParse(card.id.replaceFirst('day-', ''));
    final elapsed = start == null
        ? 0
        : math.max(
            0,
            (DateTime.now().microsecondsSinceEpoch - start) ~/ 1000000,
          );
    final sameDay = DateTime.now().toIso8601String().startsWith(card.day!.date);
    return Center(
      child: SingleChildScrollView(
        key: Key(failed ? 'day-failed' : 'day-processing'),
        padding: const EdgeInsets.all(28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const DayMark(size: 54),
              const SizedBox(height: 18),
              Text(
                failed ? '上次整理未完成' : '正在梳理今天的对话',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: c.label,
                  fontSize: 19,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                failed
                    ? '${card.error ?? ''}\n原记录仍在本机。${sameDay ? '重试可能再次计费。' : ''}'
                    : 'Gemini 会一次返回完整结果。你可以先离开这个页面，稍后在「总结」里查看。',
                textAlign: TextAlign.center,
                style: TextStyle(color: c.sec, fontSize: 14, height: 1.6),
              ),
              const SizedBox(height: 24),
              if (!failed) ...[
                LinearProgressIndicator(
                  color: dayAccent(context),
                  backgroundColor: c.sep,
                  minHeight: 3,
                  borderRadius: BorderRadius.circular(3),
                ),
                const SizedBox(height: 14),
                Text(
                  '已用 $elapsed 秒',
                  style: TextStyle(color: c.sec, fontSize: 13),
                ),
                const SizedBox(height: 24),
                OutlinedButton(
                  key: const Key('day-later'),
                  onPressed: store.goBack,
                  child: const Text('稍后查看'),
                ),
              ] else ...[
                if (sameDay)
                  FilledButton(
                    key: const Key('day-retry'),
                    onPressed: () => showDayReview(context, store),
                    child: const Text('核对范围并重试'),
                  ),
                if (sameDay && store.todayOrganization != null)
                  TextButton(
                    key: const Key('day-previous-result'),
                    onPressed: () => store.viewDay(store.todayOrganization!),
                    child: const Text('查看上次整理'),
                  ),
                TextButton(
                  onPressed: () => store.dismissFailed(card.id),
                  child: const Text('关闭'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

extension _DaySections on _ResultView {
  List<Widget> _daySections(
    BuildContext context,
    AppStore store,
    DayOrganization day,
  ) {
    final c = context.rc;
    final checked = page.checkedTodosFor(card);
    final folded = day.foldedIds;
    bool show(String k) => page._tab == 'all' || page._tab == k;
    final body = TextStyle(color: c.ink, fontSize: 14, height: 1.55);
    final note = TextStyle(color: c.sec, fontSize: 12, height: 1.4);
    final label = TextStyle(
      color: c.label,
      fontSize: 15,
      fontWeight: FontWeight.w700,
    );
    final byEvent = <String, List<DayEvidence>>{};
    for (final line in day.evidence) {
      (byEvent[line.eventId] ??= []).add(line);
    }

    void open(DayEvidence? line) {
      if (line != null && store.canLocateDayEvidence(line)) {
        store.rememberDayTab(card.id, page._tab);
        store.openDetail(line.eventId, evidence: line);
        return;
      }
      showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          key: const Key('day-source-warning'),
          title: const Text('来源已变化'),
          content: const Text('无法定位这句原话。请重新核对转写。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('知道了'),
            ),
          ],
        ),
      );
    }

    Widget chip(int ref, String tag, {bool compact = false}) {
      final line = day.evidence[ref];
      final short = folded.contains(line.eventId);
      final color = short ? dayAccent(context) : c.ink;
      return Material(
        color: short ? dayAccent(context).withValues(alpha: .1) : c.bg,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          key: Key('day-source-$tag-$ref'),
          onTap: () => open(line),
          borderRadius: BorderRadius.circular(9),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.graphic_eq_rounded, size: 14, color: color),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    '${line.time}${short && !compact ? ' · 折叠短句' : ''}',
                    style: note.copyWith(color: color),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    Widget section(String tab, String title, List<Widget> children) =>
        _section(context, 'sec-$tab', title, children);

    Widget box(String key, List<Widget> rows, {bool warm = false}) => Container(
      key: Key(key),
      width: double.infinity,
      decoration: daySurface(context, warm: warm),
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (i, row) in rows.indexed) ...[
            if (i != 0) Divider(color: c.sep, height: 1, thickness: .7),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: row,
            ),
          ],
        ],
      ),
    );

    Widget total(int n, String text, String tab, String id) => Expanded(
      child: InkWell(
        key: Key('day-count-$id'),
        onTap: () => page._setTab(tab),
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(text: '$n ', style: label.copyWith(fontSize: 18)),
                TextSpan(text: text, style: note.copyWith(fontSize: 13)),
              ],
            ),
            textAlign: TextAlign.center,
          ),
        ),
      ),
    );

    Widget topic(int i) {
      final branch = card.structure[i];
      final refs = day.topicRefs[i];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.circle,
                size: 7,
                color: [dayAccent(context), c.info, c.okInk][i % 3],
              ),
              const SizedBox(width: 8),
              Expanded(child: Text(branch.name, style: label)),
            ],
          ),
          const SizedBox(height: 6),
          Text(branch.leaves.join('\n'), style: body),
          const SizedBox(height: 8),
          _DayTopicSources(refs: refs, builder: (ref) => chip(ref, 'topic-$i')),
        ],
      );
    }

    Widget transcript(String id) {
      final e = store.eventByIdOrNull(id);
      final lines = byEvent[id] ?? const <DayEvidence>[];
      final text = [for (final source in lines) source.resolve(e)];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(e?.title ?? '来源不可用', style: label),
          const SizedBox(height: 6),
          if (text.contains(null)) Text('部分原话已变化，无法显示。', style: note),
          Text(text.nonNulls.join('\n'), style: body),
        ],
      );
    }

    return [
      if (show('ov'))
        section('ov', '概览', [
          box('day-overview', [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const DayMark(size: 23),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '${GeminiDayOrganizer.modelLabel} · 概览',
                        style: note.copyWith(
                          color: dayAccent(context),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 11),
                Text(
                  card.overview ?? '',
                  style: label.copyWith(fontSize: 16, height: 1.65),
                ),
              ],
            ),
            Row(
              children: [
                total(card.structure.length, '个话题', 'map', 'topics'),
                total(card.todos.length, '项待办', 'todo', 'todos'),
                total(day.waiting.length, '项等待中', 'todo', 'waiting'),
              ],
            ),
          ], warm: true),
        ]),
      if (show('map'))
        section('map', '按话题整理', [
          box('day-topics', [
            if (card.structure.isEmpty) Text('暂时没有可归纳的话题', style: note),
            for (var i = 0; i < card.structure.length; i++) topic(i),
          ]),
        ]),
      if (show('pt'))
        section('pt', '信息点', [
          box('day-changes', [
            if (card.points.isEmpty) Text('没有明确的信息点', style: note),
            for (final (i, point) in card.points.indexed)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  chip(day.pointRefs[i], 'point-$i', compact: true),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(
                            text: '${point.title}　',
                            style: label.copyWith(fontSize: 14),
                          ),
                          TextSpan(text: point.detail, style: body),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
          ]),
        ]),
      if (show('todo'))
        section('todo', '行动项', [
          Text(
            '已完成 ${checked.length} / ${card.todos.length}',
            key: const Key('day-done'),
            style: note,
          ),
          const SizedBox(height: 8),
          box('day-todos', [
            if (card.todos.isEmpty) Text('没有明确的行动项', style: note),
            for (final (i, task) in card.todos.indexed)
              Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: () => page.toggleTodo(i, card),
                      child: Row(
                        children: [
                          Checkbox(
                            key: Key('day-todo-$i'),
                            value: checked.contains(i),
                            visualDensity: VisualDensity.compact,
                            activeColor: c.label,
                            checkColor: c.onLabel,
                            onChanged: (_) => page.toggleTodo(i, card),
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              task,
                              style: body.copyWith(
                                color: checked.contains(i) ? c.sec : c.ink,
                                decoration: checked.contains(i)
                                    ? TextDecoration.lineThrough
                                    : null,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  chip(day.todoRefs[i], 'todo-$i', compact: true),
                ],
              ),
          ]),
          if (day.waiting.isNotEmpty) ...[
            const SizedBox(height: 14),
            box('day-waiting', [
              for (final (i, item) in day.waiting.indexed)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('等待中', style: label),
                    const SizedBox(height: 5),
                    Text(item.text, style: body),
                    const SizedBox(height: 7),
                    chip(item.ref, 'wait-$i'),
                  ],
                ),
            ], warm: true),
          ],
        ]),
      if (show('ft'))
        section('ft', '全文', [
          if (page._tab == 'all')
            TextButton.icon(
              onPressed: () => page._setTab('ft'),
              icon: const Icon(Icons.notes_rounded),
              label: Text('查看 ${card.srcIds.length} 段转写全文'),
            ),
          if (page._tab == 'ft')
            box('day-full-text', [
              for (final id in card.srcIds) transcript(id),
            ]),
        ]),
      if (show('src'))
        section('src', '来源记录', [
          if (folded.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text('含 ${folded.length} 段折叠短句', style: note),
            ),
          box('day-sources', [
            for (final id in card.srcIds)
              Builder(
                builder: (context) {
                  final e = store.eventByIdOrNull(id);
                  final line = byEvent[id]?.firstOrNull;
                  return InkWell(
                    key: Key('src-$id'),
                    onTap: () => open(line),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                e?.title ?? '来源不可用',
                                style: body.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (e != null)
                                Text(
                                  '${e.time} · ${e.dur}${folded.contains(id) ? ' · 折叠短句' : ''}',
                                  style: note,
                                ),
                            ],
                          ),
                        ),
                        Icon(Icons.chevron_right, size: 18, color: c.ax),
                      ],
                    ),
                  );
                },
              ),
          ]),
        ]),
    ];
  }
}

/// 一段长会话可能有数百句。先显示首尾证据，按需展开所有逐句时间。
class _DayTopicSources extends StatefulWidget {
  const _DayTopicSources({required this.refs, required this.builder});
  final List<int> refs;
  final Widget Function(int) builder;
  @override
  State<_DayTopicSources> createState() => _DayTopicSourcesState();
}

class _DayTopicSourcesState extends State<_DayTopicSources> {
  bool expanded = false;
  @override
  Widget build(BuildContext context) {
    final refs = widget.refs;
    return Wrap(
      spacing: 6,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final id
            in refs.length <= 4 || expanded
                ? refs
                : [refs.first, refs[1], refs.last])
          widget.builder(id),
        if (refs.length > 4)
          TextButton(
            onPressed: () => setState(() => expanded = !expanded),
            child: Text(expanded ? '收起原话' : '全部 ${refs.length} 句'),
          ),
      ],
    );
  }
}
