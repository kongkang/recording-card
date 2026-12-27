import 'package:flutter/material.dart';

import '../core/store/app_store.dart';
import '../core/store/device_store.dart';
import '../core/store/settings_store.dart';
import '../core/theme/tokens.dart';
import 'day_organization_sheet.dart';

String? recordingModeLock(DeviceStore? device, AppStore? store) {
  if (store?.selMode == true) return '请先结束当前选择，再切换模式。';
  if (device != null &&
      (device.hasActiveRecording ||
          device.recordingBusy ||
          device.phoneRecordingBusy ||
          device.watchFailoverBusy)) {
    return '请先结束本次录音，再切换模式。';
  }
  return null;
}

const modeSaveError = '无法保存模式，当前录音方式未变。请检查本机存储后再试。';

/// 独立的学习示例。只写入模式选择，不创建录音、总结或云端请求。
Future<bool> showTimelineLesson(
  BuildContext context, {
  required SettingsStore settings,
  required DeviceStore? device,
  required AppStore? store,
}) async {
  final c = context.rc;
  final body = _TimelineLesson(
    settings: settings,
    device: device,
    store: store,
  );
  final wide = MediaQuery.sizeOf(context).width >= RCDims.wideBreakpoint;
  const radius = Radius.circular(24);
  final result = wide
      ? await showDialog<bool>(
          context: context,
          builder: (_) => Dialog(
            backgroundColor: c.card,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(radius),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: body,
            ),
          ),
        )
      : await showModalBottomSheet<bool>(
          context: context,
          useRootNavigator: true,
          isScrollControlled: true,
          useSafeArea: true,
          backgroundColor: c.card,
          shape: const RoundedRectangleBorder(
            borderRadius: BorderRadius.vertical(top: radius),
          ),
          builder: (_) => body,
        );
  return result == true;
}

class _TimelineLesson extends StatefulWidget {
  const _TimelineLesson({
    required this.settings,
    required this.device,
    required this.store,
  });
  final SettingsStore settings;
  final DeviceStore? device;
  final AppStore? store;

  @override
  State<_TimelineLesson> createState() => _TimelineLessonState();
}

class _TimelineLessonState extends State<_TimelineLesson> {
  bool _read = false;
  bool _saving = false;
  String? _error;

  String? get _lock => recordingModeLock(widget.device, widget.store);

  Future<void> _enable() async {
    if (!_read || _saving) return;
    final route = ModalRoute.of(context)!;
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await widget.settings.changeRecordingMode(
      demand: false,
      lessonCompleted: true,
      // 退出动画期间 mounted 仍为 true，不能把已经关掉的体验当成确认。
      locked: () => !mounted || !route.isCurrent || _lock != null,
    );
    if (!mounted || !route.isActive) return;
    if (result == ModeChange.saved && route.isCurrent) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      if (result == ModeChange.failed) _error = modeSaveError;
    });
  }

  void _close() {
    if (!_saving) Navigator.of(context).pop(false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final compact = MediaQuery.sizeOf(context).width < 356;
    final accent = dayAccent(context);
    final note = TextStyle(fontSize: 12.5, color: c.sec, height: 1.5);
    final shape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(13),
    );
    return PopScope(
      canPop: !_saving,
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          key: const Key('learn-timeline'),
          padding: EdgeInsets.fromLTRB(
            compact ? 15 : 21,
            18,
            compact ? 15 : 21,
            20,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(child: Text('体验时间线', style: note)),
                  IconButton.filledTonal(
                    key: const Key('learn-close'),
                    tooltip: '关闭',
                    onPressed: _saving ? null : _close,
                    style: IconButton.styleFrom(
                      backgroundColor: c.bg,
                      foregroundColor: c.sec,
                    ),
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '两次录音，一件事',
                style: TextStyle(
                  fontSize: compact ? 20 : 22,
                  fontWeight: FontWeight.w700,
                  color: c.label,
                ),
              ),
              const SizedBox(height: 7),
              Text(
                '上午约好的事，下午又改了。时间线把两次对话放在一起，先告诉你最后怎么定的。',
                style: TextStyle(color: c.ink, fontSize: 14, height: 1.6),
              ),
              const SizedBox(height: 18),
              Container(
                decoration: daySurface(context, warm: true),
                padding: EdgeInsets.all(compact ? 13 : 17),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const DayMark(size: 25),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            '今天的决定 · 示例',
                            style: note.copyWith(
                              color: accent,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 13),
                    Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(text: '方案改到'),
                          TextSpan(
                            text: '周五交',
                            style: TextStyle(
                              decoration: TextDecoration.underline,
                              decorationThickness: 3,
                              decorationColor: accent.withValues(alpha: .32),
                            ),
                          ),
                          const TextSpan(text: '，周三不用交了。'),
                        ],
                      ),
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: c.label,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 13),
                    if (!_read)
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          key: const Key('learn-source'),
                          borderRadius: BorderRadius.circular(9),
                          onTap: () => setState(() => _read = true),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 46),
                            child: Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    color: accent.withValues(alpha: .10),
                                    borderRadius: BorderRadius.circular(9),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.graphic_eq_rounded,
                                        size: 15,
                                        color: accent,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        '16:20',
                                        style: note.copyWith(
                                          color: accent,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text(
                                    '点时间，核对原话',
                                    style: TextStyle(
                                      color: accent,
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                Icon(
                                  Icons.chevron_right,
                                  color: accent,
                                  size: 18,
                                ),
                              ],
                            ),
                          ),
                        ),
                      )
                    else
                      Semantics(
                        liveRegion: true,
                        key: const Key('learn-trace'),
                        child: Column(
                          children: [
                            Divider(
                              height: 1,
                              color: accent.withValues(alpha: .18),
                            ),
                            for (final (time, line, changed) in const [
                              ('09:10', '“方案就周三交吧。”', false),
                              ('16:20', '“改到周五交，周三不用交了。”', true),
                            ])
                              Padding(
                                padding: const EdgeInsets.only(top: 12),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      time,
                                      style: note.copyWith(
                                        color: changed ? accent : c.sec,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 14),
                                    Expanded(
                                      child: Text(
                                        line,
                                        style: TextStyle(
                                          fontSize: 14,
                                          color: changed ? c.ink : c.sec,
                                          height: 1.5,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 15),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.lock_outline_rounded, size: 16, color: c.sec),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('原录音会保留，随时能切回来。全天整理需单独确认。', style: note),
                  ),
                ],
              ),
              ListenableBuilder(
                listenable: Listenable.merge([widget.device, widget.store]),
                builder: (context, child) {
                  final lock = _lock;
                  final error = lock ?? _error;
                  return Column(
                    children: [
                      if (error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Semantics(
                            liveRegion: true,
                            child: Text(
                              error,
                              key: const Key('learn-error'),
                              style: note.copyWith(color: accent),
                            ),
                          ),
                        ),
                      const SizedBox(height: 19),
                      Row(
                        children: [
                          Expanded(
                            child: OutlinedButton(
                              key: const Key('learn-stay'),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: c.label,
                                side: BorderSide(color: c.sep),
                                shape: shape,
                                minimumSize: const Size(0, 46),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                ),
                              ),
                              onPressed: _saving ? null : _close,
                              child: Text(
                                widget.settings.onDemand ? '继续按需录音' : '关闭',
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: FilledButton(
                              key: const Key('learn-enable'),
                              style: FilledButton.styleFrom(
                                backgroundColor: c.label,
                                foregroundColor: c.onLabel,
                                shape: shape,
                                disabledBackgroundColor: c.bg,
                                disabledForegroundColor: c.sec,
                                minimumSize: const Size(0, 46),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                ),
                              ),
                              onPressed: _read && !_saving && lock == null
                                  ? _enable
                                  : null,
                              child: Text(
                                _saving ? '正在保存…' : '启用时间线',
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
