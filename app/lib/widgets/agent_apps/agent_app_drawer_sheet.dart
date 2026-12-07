/// Agent-App 宿主级原生表单抽屉（Host Drawer / BottomSheet）—— 由沙箱 H5 通过
/// 白名单 Bridge `rc:openDrawer` 声明式调起，绕开 WebView / iframe 容器尺寸限制。
///
/// 安全与设计边界：
/// - 宿主渲染原生 BottomSheet（全屏遮罩 + 贴底全宽表单），与宿主 Warm-Paper 视觉一致；
/// - H5 只声明字段 Schema（`info`/`text`/`textarea`/`switch`/`select`/`chips`/`date`/`time`/`row`/`divider`），
///   关闭或提交后通过 `AgentAppDrawerResult` 回传键值对，不执行任意脚本或 HTML。
library;

import 'package:flutter/material.dart';

import '../../core/theme/tokens.dart';

@immutable
class AgentAppDrawerOption {
  const AgentAppDrawerOption({required this.value, required this.label});

  factory AgentAppDrawerOption.fromJson(dynamic raw) {
    if (raw is Map) {
      final m = raw.cast<String, dynamic>();
      final v = '${m['value'] ?? ''}';
      final l = '${m['label'] ?? v}';
      return AgentAppDrawerOption(value: v, label: l);
    }
    final s = '$raw';
    return AgentAppDrawerOption(value: s, label: s);
  }

  final String value;
  final String label;
}

@immutable
class AgentAppDrawerAction {
  const AgentAppDrawerAction({required this.id, required this.label});

  factory AgentAppDrawerAction.fromJson(Map<String, dynamic> json) =>
      AgentAppDrawerAction(
        id: '${json['id'] ?? ''}'.trim(),
        label: '${json['label'] ?? ''}'.trim(),
      );

  final String id;
  final String label;
}

@immutable
class AgentAppDrawerField {
  const AgentAppDrawerField({
    required this.type,
    this.name = '',
    this.label = '',
    this.subtitle = '',
    this.hint = '',
    this.placeholder = '',
    this.text = '',
    this.value,
    this.required = false,
    this.maxLength,
    this.rows = 3,
    this.multiple = false,
    this.tone = '',
    this.options = const [],
    this.children = const [],
  });

  factory AgentAppDrawerField.fromJson(Map<String, dynamic> json) {
    final rawOpts = json['options'];
    final opts = rawOpts is List
        ? rawOpts.map(AgentAppDrawerOption.fromJson).toList(growable: false)
        : const <AgentAppDrawerOption>[];
    final rawChildren = json['children'];
    final kids = rawChildren is List
        ? rawChildren
              .whereType<Map>()
              .map((m) => AgentAppDrawerField.fromJson(m.cast<String, dynamic>()))
              .toList(growable: false)
        : const <AgentAppDrawerField>[];
    return AgentAppDrawerField(
      type: '${json['type'] ?? 'info'}'.trim(),
      name: '${json['name'] ?? ''}'.trim(),
      label: '${json['label'] ?? ''}'.trim(),
      subtitle: '${json['subtitle'] ?? ''}'.trim(),
      hint: '${json['hint'] ?? ''}'.trim(),
      placeholder: '${json['placeholder'] ?? ''}'.trim(),
      text: '${json['text'] ?? json['content'] ?? ''}'.trim(),
      value: json['value'],
      required: json['required'] == true,
      maxLength: (json['maxLength'] as num?)?.toInt(),
      rows: ((json['rows'] as num?)?.toInt() ?? 3).clamp(1, 12),
      multiple: json['multiple'] == true,
      tone: '${json['tone'] ?? ''}'.trim(),
      options: opts,
      children: kids,
    );
  }

  final String type;
  final String name;
  final String label;
  final String subtitle;
  final String hint;
  final String placeholder;
  final String text;
  final dynamic value;
  final bool required;
  final int? maxLength;
  final int rows;
  final bool multiple;
  final String tone;
  final List<AgentAppDrawerOption> options;
  final List<AgentAppDrawerField> children;
}

@immutable
class AgentAppDrawerSpec {
  const AgentAppDrawerSpec({
    required this.drawerId,
    required this.title,
    this.subtitle = '',
    this.size = 'medium',
    this.submitLabel = '保存',
    this.cancelLabel = '',
    this.destructiveAction,
    this.fields = const [],
  });

  factory AgentAppDrawerSpec.fromJson(Map<String, dynamic> json) {
    final rawFields = json['fields'];
    final fields = rawFields is List
        ? rawFields
              .whereType<Map>()
              .map((m) => AgentAppDrawerField.fromJson(m.cast<String, dynamic>()))
              .toList(growable: false)
        : const <AgentAppDrawerField>[];
    final rawDestructive = json['destructiveAction'];
    final destructive = rawDestructive is Map
        ? AgentAppDrawerAction.fromJson(rawDestructive.cast<String, dynamic>())
        : null;
    final submit = '${json['submitLabel'] ?? ''}'.trim();
    return AgentAppDrawerSpec(
      drawerId: '${json['drawerId'] ?? ''}'.trim(),
      title: '${json['title'] ?? ''}'.trim(),
      subtitle: '${json['subtitle'] ?? ''}'.trim(),
      size: '${json['size'] ?? 'medium'}'.trim(),
      submitLabel: submit.isEmpty ? '保存' : submit,
      cancelLabel: '${json['cancelLabel'] ?? ''}'.trim(),
      destructiveAction: destructive != null && destructive.label.isNotEmpty
          ? destructive
          : null,
      fields: fields,
    );
  }

  final String drawerId;
  final String title;
  final String subtitle;
  final String size;
  final String submitLabel;
  final String cancelLabel;
  final AgentAppDrawerAction? destructiveAction;
  final List<AgentAppDrawerField> fields;
}

@immutable
class AgentAppDrawerResult {
  const AgentAppDrawerResult({
    required this.drawerId,
    required this.action,
    this.actionId,
    this.values = const {},
  });

  final String drawerId;
  final String action; // 'submit' | 'cancel' | 'destructive'
  final String? actionId;
  final Map<String, dynamic> values;

  Map<String, dynamic> toJson() => {
    'drawerId': drawerId,
    'action': action,
    'actionId': ?actionId,
    'values': values,
  };
}

/// 在宿主根导航器层级弹出全宽原生 BottomSheet 表单抽屉，返回用户操作结果。
Future<AgentAppDrawerResult> showAgentAppDrawerSheet(
  BuildContext context,
  AgentAppDrawerSpec spec,
) async {
  final res = await showModalBottomSheet<AgentAppDrawerResult>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (ctx) => _AgentAppDrawerSheetBody(spec: spec),
  );
  return res ??
      AgentAppDrawerResult(
        drawerId: spec.drawerId,
        action: 'cancel',
        values: const {},
      );
}

class _AgentAppDrawerSheetBody extends StatefulWidget {
  const _AgentAppDrawerSheetBody({required this.spec});

  final AgentAppDrawerSpec spec;

  @override
  State<_AgentAppDrawerSheetBody> createState() =>
      _AgentAppDrawerSheetBodyState();
}

class _AgentAppDrawerSheetBodyState extends State<_AgentAppDrawerSheetBody> {
  final _formKey = GlobalKey<FormState>();
  final Map<String, TextEditingController> _textCtrls = {};
  final Map<String, dynamic> _values = {};
  final List<AgentAppDrawerField> _leafFields = [];
  String? _chipsError;

  @override
  void initState() {
    super.initState();
    _initFields(widget.spec.fields);
  }

  void _initFields(List<AgentAppDrawerField> fields) {
    for (final f in fields) {
      if (f.type == 'row') {
        _initFields(f.children);
        continue;
      }
      if (f.name.isEmpty) continue;
      _leafFields.add(f);
      switch (f.type) {
        case 'text':
        case 'textarea':
          final init = '${f.value ?? ''}';
          _values[f.name] = init;
          _textCtrls[f.name] = TextEditingController(text: init);
        case 'switch':
          _values[f.name] = f.value == true;
        case 'chips':
          if (f.multiple) {
            final list = f.value is List
                ? (f.value as List).map((e) => '$e').toList()
                : <String>[];
            _values[f.name] = list;
          } else {
            _values[f.name] = f.value != null ? '${f.value}' : '';
          }
        case 'select':
          final init = '${f.value ?? ''}';
          if (init.isNotEmpty) {
            _values[f.name] = init;
          } else if (f.options.isNotEmpty) {
            _values[f.name] = f.options.first.value;
          } else {
            _values[f.name] = '';
          }
        default:
          _values[f.name] = '${f.value ?? ''}';
      }
    }
  }

  @override
  void dispose() {
    for (final c in _textCtrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    setState(() => _chipsError = null);
    final valid = _formKey.currentState?.validate() ?? true;
    for (final f in _leafFields) {
      if (f.type == 'chips' && f.required) {
        final v = _values[f.name];
        final empty = v is List ? v.isEmpty : '$v'.trim().isEmpty;
        if (empty) {
          setState(() => _chipsError = '请选择${f.label.isEmpty ? '至少一项' : f.label}');
          return;
        }
      }
    }
    if (!valid) return;

    final out = <String, dynamic>{};
    for (final f in _leafFields) {
      if (f.type == 'text' || f.type == 'textarea') {
        out[f.name] = _textCtrls[f.name]?.text ?? '';
      } else {
        out[f.name] = _values[f.name];
      }
    }
    Navigator.of(context).pop(
      AgentAppDrawerResult(
        drawerId: widget.spec.drawerId,
        action: 'submit',
        values: out,
      ),
    );
  }

  void _cancel() {
    Navigator.of(context).pop(
      AgentAppDrawerResult(
        drawerId: widget.spec.drawerId,
        action: 'cancel',
        values: const {},
      ),
    );
  }

  void _destructive() {
    final act = widget.spec.destructiveAction;
    if (act == null) return;
    Navigator.of(context).pop(
      AgentAppDrawerResult(
        drawerId: widget.spec.drawerId,
        action: 'destructive',
        actionId: act.id,
        values: Map<String, dynamic>.from(_values),
      ),
    );
  }

  Future<void> _pickDate(AgentAppDrawerField f) async {
    final cur = '${_values[f.name] ?? ''}';
    final initial = DateTime.tryParse(cur) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2020),
      lastDate: DateTime(2035),
    );
    if (picked == null || !mounted) return;
    final iso =
        '${picked.year}-${picked.month.toString().padLeft(2, '0')}-${picked.day.toString().padLeft(2, '0')}';
    setState(() => _values[f.name] = iso);
  }

  Future<void> _pickTime(AgentAppDrawerField f) async {
    final cur = '${_values[f.name] ?? ''}';
    var initial = const TimeOfDay(hour: 14, minute: 0);
    final parts = cur.split(':');
    if (parts.length == 2) {
      final h = int.tryParse(parts[0]);
      final m = int.tryParse(parts[1]);
      if (h != null && m != null) {
        initial = TimeOfDay(hour: h.clamp(0, 23), minute: m.clamp(0, 59));
      }
    }
    final picked = await showTimePicker(context: context, initialTime: initial);
    if (picked == null || !mounted) return;
    final hhmm =
        '${picked.hour.toString().padLeft(2, '0')}:${picked.minute.toString().padLeft(2, '0')}';
    setState(() => _values[f.name] = hhmm);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.rc;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final maxH = MediaQuery.sizeOf(context).height * 0.88;

    return Container(
      key: const Key('proapp-drawer-sheet'),
      constraints: BoxConstraints(maxHeight: maxH),
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 36,
              height: 4,
              margin: const EdgeInsets.only(top: 10, bottom: 10),
              decoration: BoxDecoration(
                color: c.ax,
                borderRadius: BorderRadius.circular(4),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 12, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.spec.title,
                        style: TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: c.label,
                        ),
                      ),
                      if (widget.spec.subtitle.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          widget.spec.subtitle,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: c.sec,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  key: const Key('proapp-drawer-close'),
                  onPressed: _cancel,
                  icon: Icon(Icons.close, color: c.sec, size: 20),
                  tooltip: '关闭',
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.sep),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(
                20,
                14,
                20,
                RCDims.pageBottomPad + bottomInset,
              ),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final field in widget.spec.fields) ...[
                      _buildField(context, field),
                      const SizedBox(height: 14),
                    ],
                    if (_chipsError != null) ...[
                      Text(
                        _chipsError!,
                        style: TextStyle(fontSize: 12, color: c.danger),
                      ),
                      const SizedBox(height: 10),
                    ],
                    Row(
                      children: [
                        if (widget.spec.cancelLabel.isNotEmpty) ...[
                          Expanded(
                            child: OutlinedButton(
                              key: const Key('proapp-drawer-cancel'),
                              onPressed: _cancel,
                              style: OutlinedButton.styleFrom(
                                foregroundColor: c.label,
                                side: BorderSide(color: c.sep),
                                padding: const EdgeInsets.symmetric(
                                  vertical: 13,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(11),
                                ),
                              ),
                              child: Text(
                                widget.spec.cancelLabel,
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                        ],
                        Expanded(
                          flex: 2,
                          child: FilledButton(
                            key: const Key('proapp-drawer-submit'),
                            onPressed: _submit,
                            style: FilledButton.styleFrom(
                              backgroundColor: c.label,
                              foregroundColor: c.onLabel,
                              padding: const EdgeInsets.symmetric(vertical: 13),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(11),
                              ),
                            ),
                            child: Text(
                              widget.spec.submitLabel,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (widget.spec.destructiveAction != null) ...[
                      const SizedBox(height: 10),
                      TextButton(
                        key: const Key('proapp-drawer-destructive'),
                        onPressed: _destructive,
                        style: TextButton.styleFrom(
                          foregroundColor: c.danger,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                        child: Text(
                          widget.spec.destructiveAction!.label,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildField(BuildContext context, AgentAppDrawerField f) {
    final c = context.rc;
    switch (f.type) {
      case 'divider':
        return Divider(color: c.sep, height: 8);
      case 'info':
        return ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Container(
            decoration: BoxDecoration(
              color: c.bg,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: c.sep),
            ),
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (f.tone == 'quote') Container(width: 3, color: c.label),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                      child: Text(
                        f.text,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: f.tone == 'quote'
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: c.label,
                          height: 1.5,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      case 'row':
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < f.children.length; i++) ...[
              if (i > 0) const SizedBox(width: 10),
              Expanded(child: _buildField(context, f.children[i])),
            ],
          ],
        );
      case 'text':
      case 'textarea':
        final ctrl = _textCtrls[f.name];
        final isArea = f.type == 'textarea';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (f.label.isNotEmpty) ...[
              Text(
                f.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.ink,
                ),
              ),
              const SizedBox(height: 6),
            ],
            TextFormField(
              key: Key('proapp-drawer-field-${f.name}'),
              controller: ctrl,
              maxLines: isArea ? f.rows : 1,
              maxLength: f.maxLength,
              validator: f.required
                  ? (v) =>
                        (v == null || v.trim().isEmpty) ? '请填写${f.label}' : null
                  : null,
              style: TextStyle(fontSize: 13.5, color: c.label, height: 1.5),
              decoration: InputDecoration(
                hintText: f.placeholder.isEmpty ? null : f.placeholder,
                hintStyle: TextStyle(color: c.sec, fontSize: 13),
                filled: true,
                fillColor: c.bg,
                counterText: '',
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: c.sep),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: c.sep),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: c.label, width: 1.3),
                ),
              ),
            ),
            if (f.hint.isNotEmpty) ...[
              const SizedBox(height: 5),
              Text(
                f.hint,
                style: TextStyle(fontSize: 11.5, color: c.sec, height: 1.4),
              ),
            ],
          ],
        );
      case 'switch':
        final checked = _values[f.name] == true;
        return Material(
          color: c.bg,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
            side: BorderSide(color: c.sep),
          ),
          clipBehavior: Clip.antiAlias,
          child: SwitchListTile.adaptive(
            key: Key('proapp-drawer-field-${f.name}'),
            value: checked,
            onChanged: (v) => setState(() => _values[f.name] = v),
            activeTrackColor: c.label,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 2,
            ),
            title: Text(
              f.label,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: c.label,
              ),
            ),
            subtitle: f.subtitle.isEmpty
                ? null
                : Text(
                    f.subtitle,
                    style: TextStyle(fontSize: 11.5, color: c.sec),
                  ),
          ),
        );
      case 'select':
        final curVal = '${_values[f.name] ?? ''}';
        final validVal = f.options.any((o) => o.value == curVal)
            ? curVal
            : (f.options.isNotEmpty ? f.options.first.value : null);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (f.label.isNotEmpty) ...[
              Text(
                f.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.ink,
                ),
              ),
              const SizedBox(height: 6),
            ],
            DropdownButtonFormField<String>(
              key: Key('proapp-drawer-field-${f.name}'),
              initialValue: validVal,
              isExpanded: true,
              decoration: InputDecoration(
                filled: true,
                fillColor: c.bg,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: c.sep),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: c.sep),
                ),
              ),
              items: [
                for (final o in f.options)
                  DropdownMenuItem<String>(
                    value: o.value,
                    child: Text(
                      o.label,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 13.5, color: c.label),
                    ),
                  ),
              ],
              onChanged: (v) {
                if (v != null) setState(() => _values[f.name] = v);
              },
            ),
          ],
        );
      case 'chips':
        final selectedSet = f.multiple
            ? (_values[f.name] is List
                  ? (_values[f.name] as List).map((e) => '$e').toSet()
                  : <String>{})
            : {if ('${_values[f.name] ?? ''}'.isNotEmpty) '${_values[f.name]}'};
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (f.label.isNotEmpty) ...[
              Text(
                f.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.ink,
                ),
              ),
              const SizedBox(height: 8),
            ],
            Wrap(
              key: Key('proapp-drawer-field-${f.name}'),
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final o in f.options)
                  FilterChip(
                    label: Text(
                      o.label,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: selectedSet.contains(o.value)
                            ? c.onLabel
                            : c.ink,
                      ),
                    ),
                    selected: selectedSet.contains(o.value),
                    showCheckmark: false,
                    selectedColor: c.label,
                    backgroundColor: c.bg,
                    side: BorderSide(
                      color: selectedSet.contains(o.value) ? c.label : c.sep,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(999),
                    ),
                    onSelected: (on) {
                      setState(() {
                        if (f.multiple) {
                          final next = Set<String>.from(selectedSet);
                          if (on) {
                            next.add(o.value);
                          } else {
                            next.remove(o.value);
                          }
                          _values[f.name] = next.toList();
                        } else {
                          _values[f.name] = on ? o.value : '';
                        }
                      });
                    },
                  ),
              ],
            ),
          ],
        );
      case 'date':
      case 'time':
        final isDate = f.type == 'date';
        final cur = '${_values[f.name] ?? ''}';
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (f.label.isNotEmpty) ...[
              Text(
                f.label,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.ink,
                ),
              ),
              const SizedBox(height: 6),
            ],
            InkWell(
              key: Key('proapp-drawer-field-${f.name}'),
              onTap: () => isDate ? _pickDate(f) : _pickTime(f),
              borderRadius: BorderRadius.circular(10),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 11,
                ),
                decoration: BoxDecoration(
                  color: c.bg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: c.sep),
                ),
                child: Row(
                  children: [
                    Icon(
                      isDate ? Icons.calendar_today_outlined : Icons.access_time,
                      size: 16,
                      color: c.sec,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        cur.isEmpty ? (isDate ? '选择日期' : '选择时间') : cur,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: cur.isEmpty ? c.sec : c.label,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      default:
        return const SizedBox.shrink();
    }
  }
}
