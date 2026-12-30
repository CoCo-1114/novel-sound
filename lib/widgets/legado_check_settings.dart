import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../services/legado_source_probe.dart';
import 'expressive/expressive_feedback.dart';
import 'home/home_design.dart';
import 'legado_source_manager_ui.dart';

class LegadoCheckSettings extends StatefulWidget {
  const LegadoCheckSettings({super.key, required this.options});
  final LegadoCheckOptions options;

  @override
  State<LegadoCheckSettings> createState() => _LegadoCheckSettingsState();
}

class _LegadoCheckSettingsState extends State<LegadoCheckSettings> {
  final _form = GlobalKey<FormState>();
  final _stepsKey = GlobalKey();
  final _errorKey = GlobalKey();
  final _stepsFocus = FocusNode();
  final _keywordFocus = FocusNode();
  final _concurrencyFocus = FocusNode();
  final _timeoutFocus = FocusNode();
  late final _steps = {...widget.options.steps};
  late var _mark = widget.options.markGroups;
  late var _keyword = widget.options.keyword;
  late var _concurrency = widget.options.concurrency.toString();
  late var _timeout = widget.options.timeout.inSeconds.toString();
  String? _error;
  bool _attempted = false;
  bool _saving = false;

  @override
  void dispose() {
    _stepsFocus.dispose();
    _keywordFocus.dispose();
    _concurrencyFocus.dispose();
    _timeoutFocus.dispose();
    super.dispose();
  }

  static String? _validateConcurrency(String? value) {
    final parsed = int.tryParse(value?.trim() ?? '');
    return parsed == null || parsed < 1 || parsed > 64
        ? '并发书源数须为 1–64 的整数'
        : null;
  }

  static String? _validateTimeout(String? value) {
    final parsed = int.tryParse(value?.trim() ?? '');
    return parsed == null || parsed < 1 || parsed > 600
        ? '单源超时须为 1–600 秒的整数'
        : null;
  }

  void _clearError() {
    if (_error != null) setState(() => _error = null);
  }

  void _reveal(FocusNode? focus, [GlobalKey? key]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      focus?.requestFocus();
      final target = key?.currentContext ?? focus?.context;
      if (target != null) {
        unawaited(Scrollable.ensureVisible(target, alignment: .15));
      }
    });
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _attempted = true;
      _error = null;
    });
    if (!(_form.currentState?.validate() ?? false)) {
      if (_steps.isEmpty) {
        _reveal(_stepsFocus, _stepsKey);
      } else if (_validateConcurrency(_concurrency) != null) {
        _reveal(_concurrencyFocus);
      } else {
        _reveal(_timeoutFocus);
      }
      return;
    }
    setState(() => _saving = true);
    try {
      final next = LegadoCheckOptions(
        steps: {..._steps},
        markGroups: _mark,
        keyword: _keyword.trim(),
        concurrency: int.parse(_concurrency.trim()),
        timeout: Duration(seconds: int.parse(_timeout.trim())),
      );
      await next.save();
      if (mounted) Navigator.pop(context, next);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error is FormatException ? error.message : error.toString();
          _saving = false;
        });
        _reveal(null, _errorKey);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = HomePalette.of(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(color: palette.muted);
    final heading = theme.textTheme.labelLarge?.copyWith(
      color: palette.accentText,
    );
    return AppConfirmDialog(
      title: '校验设置',
      scrollable: true,
      content: SizedBox(
        width: 360,
        child: FocusTraversalGroup(
          policy: WidgetOrderTraversalPolicy(),
          child: Form(
            key: _form,
            autovalidateMode: _attempted
                ? AutovalidateMode.onUserInteraction
                : AutovalidateMode.disabled,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('用于“按设置校验”，其他检测方式使用各自预设。', style: secondary),
                if (_error != null) ...[
                  const SizedBox(height: 12),
                  Semantics(
                    key: _errorKey,
                    liveRegion: true,
                    child: Text(
                      _error!,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.error,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Semantics(header: true, child: Text('校验步骤', style: heading)),
                const SizedBox(height: 4),
                FormField<Set<LegadoCheckStep>>(
                  key: _stepsKey,
                  initialValue: {..._steps},
                  validator: (value) =>
                      value == null || value.isEmpty ? '至少选择一个校验步骤' : null,
                  builder: (field) => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final step in LegadoCheckStep.values)
                            FilterChip(
                              key: ValueKey('legado-check-step-${step.name}'),
                              focusNode: step == LegadoCheckStep.values.first
                                  ? _stepsFocus
                                  : null,
                              label: Text(step.label),
                              selected: _steps.contains(step),
                              selectedColor: palette.eink
                                  ? palette.ink
                                  : palette.accentFill.withValues(alpha: .12),
                              checkmarkColor: palette.eink
                                  ? palette.surface
                                  : palette.accentText,
                              labelStyle: TextStyle(
                                color: palette.eink && _steps.contains(step)
                                    ? palette.surface
                                    : palette.ink,
                              ),
                              side: BorderSide(color: palette.line),
                              materialTapTargetSize:
                                  MaterialTapTargetSize.padded,
                              onSelected: _saving
                                  ? null
                                  : (value) {
                                      setState(() {
                                        if (value) {
                                          _steps.add(step);
                                        } else {
                                          _steps.remove(step);
                                        }
                                        _error = null;
                                      });
                                      field.didChange({..._steps});
                                    },
                            ),
                        ],
                      ),
                      if (field.errorText case final message?)
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            message,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '只选域名时不检索书籍。其他步骤按需获取搜索或发现入口，正文校验会先获取目录。',
                  style: secondary,
                ),
                const SizedBox(height: 16),
                TextFormField(
                  key: const ValueKey('legado-check-keyword'),
                  focusNode: _keywordFocus,
                  initialValue: _keyword,
                  enabled: !_saving,
                  decoration: const InputDecoration(
                    labelText: '关键词',
                    helperText: '留空时优先使用书源关键词，否则使用“我的”',
                    helperMaxLines: 3,
                  ),
                  textInputAction: TextInputAction.next,
                  onFieldSubmitted: (_) => _concurrencyFocus.requestFocus(),
                  onChanged: (value) {
                    _keyword = value;
                    _clearError();
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  key: const ValueKey('legado-check-concurrency'),
                  focusNode: _concurrencyFocus,
                  initialValue: _concurrency,
                  enabled: !_saving,
                  decoration: const InputDecoration(
                    labelText: '并发书源数',
                    helperText: '1–64，同一主机最多并发 2 个',
                    helperMaxLines: 3,
                    errorMaxLines: 3,
                  ),
                  validator: _validateConcurrency,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.next,
                  onFieldSubmitted: (_) => _timeoutFocus.requestFocus(),
                  onChanged: (value) {
                    _concurrency = value;
                    _clearError();
                  },
                ),
                const SizedBox(height: 16),
                TextFormField(
                  key: const ValueKey('legado-check-timeout'),
                  focusNode: _timeoutFocus,
                  initialValue: _timeout,
                  enabled: !_saving,
                  decoration: const InputDecoration(
                    labelText: '单源超时',
                    helperText: '1–600 秒',
                    errorMaxLines: 3,
                  ),
                  validator: _validateTimeout,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.done,
                  onFieldSubmitted: (_) => _save(),
                  onChanged: (value) {
                    _timeout = value;
                    _clearError();
                  },
                ),
                const SizedBox(height: 12),
                LegadoSwitchRow(
                  title: '按失败阶段标记分组',
                  subtitle: '复测通过后清除对应标记，不自动禁用。',
                  value: _mark,
                  onChanged: _saving
                      ? null
                      : (value) => setState(() => _mark = value),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          key: const ValueKey('legado-check-save'),
          onPressed: _saving ? null : _save,
          child: Semantics(
            liveRegion: _saving,
            child: Text(_saving ? '正在保存' : '保存'),
          ),
        ),
      ],
    );
  }
}
