import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'expressive/expressive_feedback.dart';
import 'home/home_design.dart';
import 'legado_source_manager_ui.dart';

/// Edits the caller's JSON draft without replacing its controller or text.
class LegadoEditorJson extends StatefulWidget {
  const LegadoEditorJson({
    super.key,
    required this.controller,
    required this.enabled,
    required this.onChanged,
    required this.onFormat,
    required this.error,
    required this.errorOffset,
  });

  final TextEditingController controller;
  final bool enabled;
  final VoidCallback onChanged;
  final VoidCallback onFormat;
  final String? error;
  final int? errorOffset;

  @override
  State<LegadoEditorJson> createState() => _LegadoEditorJsonState();
}

class _LegadoEditorJsonState extends State<LegadoEditorJson> {
  final _focus = FocusNode();
  final _scroll = ScrollController();
  String _query = '';
  String? _searchMessage;
  TextSelection? _searchSelection;
  String? _indexedText;
  List<int> _lineStarts = const [0];

  @override
  void dispose() {
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Cache newlines, so moving the caret only performs a binary search.
  String _position(int offset) {
    final text = widget.controller.text;
    if (_indexedText != text) {
      _indexedText = text;
      _lineStarts = [0];
      for (
        var index = text.indexOf('\n');
        index >= 0;
        index = text.indexOf('\n', index + 1)
      ) {
        _lineStarts.add(index + 1);
      }
    }
    final caret = offset.clamp(0, text.length);
    var start = 0;
    var end = _lineStarts.length;
    while (start + 1 < end) {
      final middle = (start + end) ~/ 2;
      if (_lineStarts[middle] > caret) {
        end = middle;
      } else {
        start = middle;
      }
    }
    return '第 ${start + 1} 行 · 第 ${caret - _lineStarts[start] + 1} 列';
  }

  void _select(int start, int end) {
    if (!widget.enabled) return;
    final length = widget.controller.text.length;
    widget.controller.selection = TextSelection(
      baseOffset: start.clamp(0, length),
      extentOffset: end.clamp(0, length),
    );
    _focus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_focus.hasFocus) return;
      _focus.context
          ?.findAncestorStateOfType<EditableTextState>()
          ?.bringIntoView(widget.controller.selection.extent);
    });
  }

  void _jumpToError() {
    final offset = widget.errorOffset;
    if (offset == null) return;
    setState(() => _searchMessage = null);
    _select(offset, offset + 1);
  }

  void _format() {
    setState(() => _searchMessage = null);
    widget.onFormat();
  }

  Future<void> _find() async {
    if (!widget.enabled) return;
    final picked = await showDialog<({String query, bool previous})>(
      context: context,
      builder: (_) => _JsonFindDialog(initial: _query),
    );
    if (!mounted || picked == null || !widget.enabled) return;
    _query = picked.query;
    final text = widget.controller.text;
    final selection = widget.controller.selection;
    var index = -1;
    if (picked.previous) {
      final before = selection.isValid ? selection.start - 1 : text.length;
      if (before >= 0) index = text.lastIndexOf(_query, before);
      if (index < 0) index = text.lastIndexOf(_query);
    } else {
      final after = selection.isValid ? selection.end : 0;
      index = text.indexOf(_query, after);
      if (index < 0) index = text.indexOf(_query);
    }
    if (index < 0) {
      _searchSelection = selection;
      setState(() => _searchMessage = '未找到匹配内容');
      return;
    }
    _select(index, index + _query.length);
    _searchSelection = widget.controller.selection;
    setState(() => _searchMessage = '已定位，${_position(index)}');
  }

  Future<void> _showError() => showDialog<void>(
    context: context,
    builder: (context) => AppConfirmDialog(
      title: 'JSON 校验错误',
      scrollable: true,
      content: SelectableText(widget.error ?? ''),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final theme = Theme.of(context);
    final tokens = LegadoSourceManagerSurface.tokensOf(context);
    final monochrome = palette.eink || MediaQuery.highContrastOf(context);
    final errorInk = monochrome ? palette.ink : theme.colorScheme.error;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): _find,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): _find,
      },
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: tokens.pageGutter),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxHeight < 160;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!compact) const SizedBox(height: 4),
                if (!compact)
                  Row(
                    children: [
                      Expanded(
                        child: TextButton.icon(
                          onPressed: widget.enabled ? _format : null,
                          icon: const Icon(Icons.check, size: 18),
                          label: const Text(
                            '校验并格式化',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '查找 JSON 内容',
                        onPressed: widget.enabled ? _find : null,
                        icon: const Icon(Icons.search),
                      ),
                    ],
                  ),
                if (widget.error case final message?)
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: constraints.maxHeight * .25,
                    ),
                    child: SingleChildScrollView(
                      child: Row(
                        children: [
                          Expanded(
                            child: Semantics(
                              liveRegion: true,
                              child: TextButton(
                                onPressed: _showError,
                                style: TextButton.styleFrom(
                                  foregroundColor: errorInk,
                                  alignment: AlignmentDirectional.centerStart,
                                ),
                                child: Text(
                                  message,
                                  maxLines: compact ? 1 : 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            ),
                          ),
                          if (widget.errorOffset != null)
                            IconButton(
                              key: const ValueKey('source-json-error-jump'),
                              tooltip: '跳至 JSON 错误',
                              color: errorInk,
                              onPressed: widget.enabled ? _jumpToError : null,
                              icon: const Icon(Icons.my_location),
                            ),
                        ],
                      ),
                    ),
                  ),
                Expanded(
                  child: TextField(
                    key: const ValueKey('source-json'),
                    controller: widget.controller,
                    focusNode: _focus,
                    scrollController: _scroll,
                    enabled: widget.enabled,
                    expands: true,
                    maxLines: null,
                    minLines: null,
                    textAlignVertical: TextAlignVertical.top,
                    autocorrect: false,
                    enableSuggestions: false,
                    smartDashesType: SmartDashesType.disabled,
                    smartQuotesType: SmartQuotesType.disabled,
                    keyboardType: TextInputType.multiline,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontFamily: 'monospace',
                      color: palette.ink,
                      height: 1.5,
                    ),
                    decoration: InputDecoration(
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(tokens.panelRadius),
                      ),
                      filled: true,
                      fillColor: palette.surface,
                      hintText: '填写单个书源 JSON 对象',
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: compact ? 2 : 12,
                      ),
                    ),
                    onChanged: (_) {
                      if (_searchMessage != null) {
                        setState(() => _searchMessage = null);
                      }
                      widget.onChanged();
                    },
                  ),
                ),
                if (!compact)
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: widget.controller,
                    builder: (context, value, _) => Padding(
                      padding: const EdgeInsets.only(top: 6, bottom: 8),
                      child: Semantics(
                        liveRegion: _searchMessage != null,
                        child: Text(
                          _searchMessage != null &&
                                  value.selection == _searchSelection
                              ? _searchMessage!
                              : _position(value.selection.extentOffset),
                          key: const ValueKey('source-json-position'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: palette.muted,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _JsonFindDialog extends StatefulWidget {
  const _JsonFindDialog({required this.initial});
  final String initial;

  @override
  State<_JsonFindDialog> createState() => _JsonFindDialogState();
}

class _JsonFindDialogState extends State<_JsonFindDialog> {
  late final _input = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _pick(bool previous) {
    if (_input.text.isEmpty) return;
    Navigator.pop(context, (query: _input.text, previous: previous));
  }

  @override
  Widget build(BuildContext context) => AppConfirmDialog(
    title: '查找 JSON 内容',
    scrollable: true,
    content: TextField(
      key: const ValueKey('source-json-find'),
      controller: _input,
      autofocus: true,
      autocorrect: false,
      textInputAction: TextInputAction.search,
      decoration: const InputDecoration(labelText: '查找内容'),
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) => _pick(false),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      TextButton(
        onPressed: _input.text.isEmpty ? null : () => _pick(true),
        child: const Text('上一个'),
      ),
      FilledButton(
        onPressed: _input.text.isEmpty ? null : () => _pick(false),
        child: const Text('下一个'),
      ),
    ],
  );
}
