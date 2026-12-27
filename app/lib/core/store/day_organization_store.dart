part of 'app_store.dart';

/// 弹窗看到的范围与操作绑定。查看、重试或更新都不能在弹窗打开后悄悄变成另一种操作。
class DayReview {
  const DayReview(
    this.input,
    this.previous,
    this.running,
    this.issue,
    this.error,
    this.sessionEpoch,
  );

  final DayInput input;
  final SummaryCard? previous;
  final SummaryCard? running;
  final DayIssue? issue;
  final String? error;
  final int? sessionEpoch;
  bool get cached => previous?.day?.digest == input.digest;
  bool get willSend => running == null && !cached && issue == null;

  String get action {
    if (running != null) return '查看进度';
    if (cached) return '查看已有整理';
    if (issue == DayIssue.login) return '去登录';
    if (issue != null) return issue!.route == null ? '知道了' : '前往设置';
    if (error != null) return '重新整理';
    return previous == null ? '开始整理' : '更新整理';
  }
}

typedef _DayPreview = ({
  int revision,
  String date,
  int count,
  int folded,
  String digest,
  List<String> visibleIds,
});

extension DayOrganizationStore on AppStore {
  // 首页与选择页仅缓存索引和摘要，确认时重新读取转写并核对范围。
  _DayPreview get _preview {
    final cached = _dayPreview;
    if (cached != null &&
        cached.revision == dataRevision &&
        cached.date == DayInput.keyFor(DateTime.now())) {
      return cached;
    }
    final now = DateTime.now();
    final d = collectDay(now: now);
    final start = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    final end = DateTime(
      now.year,
      now.month,
      now.day + 1,
    ).millisecondsSinceEpoch;
    final visible = <({String id, int at})>[];
    final seen = <String>{};
    // 列表也展示还在等待转写的录音，模型仅使用 d.rows 中已有文字的部分。
    for (final e in events) {
      if (_deletedEventIds.contains(e.id) ||
          _reconciliation.hiddenSegmentIds.contains(e.id) ||
          (e.dayOffset != 0 && !segmentViews.containsKey(e.id)) ||
          !seen.add(e.id)) {
        continue;
      }
      final at = _eventSortMs(e);
      if (at < start || at >= end || !_canSelectForSummary(e)) {
        continue;
      }
      visible.add((id: e.id, at: at));
    }
    visible.sort(
      (a, b) => a.at == b.at ? a.id.compareTo(b.id) : b.at.compareTo(a.at),
    );
    return _dayPreview = (
      revision: dataRevision,
      date: d.date,
      count: d.rows.length,
      visibleIds: List.unmodifiable(visible.map((item) => item.id)),
      folded: d.foldedIds.length,
      digest: d.digest,
    );
  }

  ({
    int count,
    int folded,
    List<String> visibleIds,
    SummaryCard? last,
    bool running,
    bool current,
    bool failed,
  })
  get focusDay {
    final info = _preview;
    final last = _dayCard(info.date, SummaryState.done);
    return (
      count: info.count,
      folded: info.folded,
      visibleIds: info.visibleIds,
      last: last,
      running: _activeDayInput != null,
      current: last?.day?.digest == info.digest,
      failed: _dayAttempt?.digest == info.digest && _dayAttempt?.error != null,
    );
  }

  String get dayEntryNote {
    if (_activeDayInput != null) return '正在整理，点此查看进度';
    final old = todayOrganization;
    if (old == null) return 'Gemini 按话题梳理今天的决定和待办';
    return old.day!.digest == _preview.digest ? '内容未变，直接查看结果' : '今天有新内容，可更新整理';
  }

  String get daySelectionHint {
    final n = _preview.folded;
    return n > 0 ? '还会查看 $n 段折叠短句' : '先确认发送范围';
  }

  bool get daySelected => selMode && activeQuickRange == 'today';
  bool get showDayEntry =>
      selMode &&
      (daySelected ||
          (activeQuickRange == null && selIds.isEmpty && !_manualDaySelection));

  SummaryCard? _dayCard(String date, SummaryState state) => summaries
      .where((s) => s.day?.date == date && s.state == state)
      .firstOrNull;

  SummaryCard? get todayOrganization =>
      _dayCard(DayInput.keyFor(DateTime.now()), SummaryState.done);

  DayInput collectDay({DateTime? now}) => DayInput.collect(
    now: now ?? DateTime.now(),
    events: events,
    views: segmentViews,
    window: _windowForEvent,
    folded: (e) => RecordValueClassifier.isLowValueForTimeline(
      e,
      hasActivePhotos: activePhotosForEvent(e).isNotEmpty,
    ),
    excluded: {..._deletedEventIds, ..._reconciliation.hiddenSegmentIds},
  );

  DayReview reviewDay() {
    // 跨午夜也只保留一份在途快照，避免第二次确认覆盖第一份任务。
    final pending = _activeDayInput;
    final running = pending == null
        ? null
        : _dayCard(pending.date, SummaryState.generating);
    final input = running == null ? collectDay() : pending!;
    final previous = _dayCard(input.date, SummaryState.done);
    final organizer = _generator?.dayOrganizer;
    final issue = running != null || previous?.day?.digest == input.digest
        ? null
        : input.lines.isEmpty
        ? DayIssue.empty
        : organizer == null
        ? DayIssue.missing
        : organizer.issue;
    final failure = _dayAttempt;
    return DayReview(
      input,
      previous,
      running,
      issue,
      failure?.digest == input.digest ? failure?.error : null,
      organizer?.gateway.sessionEpoch,
    );
  }

  void useManualSelection() {
    if (!selMode) {
      go(RootTab.timeline);
      startSummary();
      selRange('today');
    }
    activeQuickRange = null;
    _manualDaySelection = true;
    _notifyDayChanged();
  }

  void rememberDayTab(String id, String tab) => _dayTab = (id: id, tab: tab);

  String dayResultTab(String id) => _dayTab?.id == id ? _dayTab!.tab : 'all';

  void viewDay(SummaryCard card) {
    _dayTab = null;
    if (selMode) cancelSummary();
    navSub(RouteEntry('sum', card.id), fresh: true);
  }

  /// 返回 false 时保持弹窗并重新展示范围。网络请求只在这里显式发起一次。
  bool confirmDay(DayReview reviewed) {
    if (_disposed) return false;
    final current = reviewDay();
    if (current.running case final running?) {
      viewDay(running);
      return true;
    }
    if (current.input.digest != reviewed.input.digest ||
        current.previous?.id != reviewed.previous?.id ||
        current.cached != reviewed.cached ||
        current.willSend != reviewed.willSend ||
        current.error != reviewed.error ||
        (current.willSend && current.sessionEpoch != reviewed.sessionEpoch) ||
        current.issue != null) {
      return false;
    }
    if (current.cached) {
      viewDay(current.previous!);
      return true;
    }
    if (!reviewed.willSend) return false;
    final input = current.input;
    final card =
        SummaryCard(
            id: 'day-${DateTime.now().microsecondsSinceEpoch}',
            time: nowHM(),
            state: SummaryState.generating,
          )
          ..day = input.metadata
          ..srcIds = [for (final row in input.rows) row.id]
          ..rangeLabel = input.range
          ..endAtMs = input.endMs
          ..title = '正在整理今天的对话'
          ..activeEngineLabel = GeminiDayOrganizer.modelLabel;
    _activeDayInput = input;
    _dayAttempt = (digest: input.digest, error: null);
    summaries = [
      card,
      for (final s in summaries)
        if (s.day?.date != input.date || s.state != SummaryState.failed) s,
    ];
    viewDay(card);
    unawaited(_organizeDay(_generator!.dayOrganizer, input, card));
    return true;
  }

  Future<void> _organizeDay(
    GeminiDayOrganizer organizer,
    DayInput input,
    SummaryCard job,
  ) async {
    bool active() =>
        !_disposed &&
        identical(_activeDayInput, input) &&
        identical(summaryById(job.id), job);
    final revision = dataRevision;
    try {
      final result = await organizer.organize(
        input,
        job,
        isCurrent: () =>
            active() &&
            (revision == dataRevision ||
                input.lines.every((line) => canLocateDayEvidence(line.source))),
      );
      if (!active()) return;
      // 新转写不影响已经确认的快照。已删除、合并或改写的来源不可再当成当前原话。
      if (input.lines.any((line) => !canLocateDayEvidence(line.source))) {
        throw const FormatException('来源已变化');
      }
      final old = _dayCard(input.date, SummaryState.done);
      if (old != null) {
        _carryDayChecks(old, result);
        subStack = [
          for (final e in subStack)
            if (e.type == 'sum' && e.id == old.id)
              RouteEntry('sum', result.id)
            else
              e,
        ];
        if (openCardId == old.id) openCardId = result.id;
      }
      summaries = [
        for (final s in summaries)
          if (s == job) result else if (s != old) s,
      ];
      _dayAttempt = null;
    } on Object catch (e) {
      if (!active()) return;
      job
        ..state = SummaryState.failed
        ..title = '上次整理未完成'
        ..error = GeminiDayOrganizer.failure(e);
      _dayAttempt = (digest: input.digest, error: job.error);
      _onSummariesChanged();
    } finally {
      if (identical(_activeDayInput, input)) {
        _activeDayInput = null;
        if (!_disposed) {
          _persist();
          _notifyDayChanged();
        }
      }
    }
  }

  void _carryDayChecks(SummaryCard old, SummaryCard result) {
    (String, String, String) identity(SummaryCard c, int i) {
      final day = c.day!;
      final line = day.evidence[day.todoRefs[i]];
      return (c.todos[i], line.eventId, line.digest);
    }

    final done = {
      for (final i in old.checkedTodos)
        if (i >= 0 && i < old.todos.length) identity(old, i),
    };
    result.checkedTodos = {
      for (var i = 0; i < result.todos.length; i++)
        if (done.contains(identity(result, i))) i,
    };
    result.markdown = GeminiDayOrganizer.markdown(result);
  }

  void saveDayChecks(SummaryCard card) {
    if (card.day == null || summaryById(card.id) != card) return;
    card.markdown = GeminiDayOrganizer.markdown(card);
    _persist();
    _notifyDayChanged();
  }

  bool canLocateDayEvidence(DayEvidence source) {
    if (_deletedEventIds.contains(source.eventId) ||
        _reconciliation.hiddenSegmentIds.contains(source.eventId) ||
        source.resolve(eventByIdOrNull(source.eventId)) == null) {
      return false;
    }
    if (source.utteranceId == null) return true;
    final utterances = segmentViewFor(source.eventId)?.utterances;
    return utterances != null &&
        source.index < utterances.length &&
        utterances[source.index].id == source.utteranceId;
  }

  DayEvidence? consumeDayEvidence(String id) {
    final source = _pendingEvidence;
    if (source?.eventId != id) return null;
    _pendingEvidence = null;
    return source;
  }
}
