import 'package:material_ui/material_ui.dart';

import '../services/legado_source_editor.dart';
import 'expressive/expressive_feedback.dart';
import 'home/home_design.dart';
import 'legado_source_manager_ui.dart';

/// A section of the editor writes only to its in-memory JSON draft.
class LegadoEditorFields extends StatefulWidget {
  const LegadoEditorFields({
    super.key,
    required this.draft,
    required this.section,
    required this.enabled,
    required this.onChanged,
  });

  final LegadoSourceDraft draft;
  final String section;
  final bool enabled;
  final VoidCallback onChanged;

  @override
  State<LegadoEditorFields> createState() => LegadoEditorFieldsState();
}

class LegadoEditorFieldsState extends State<LegadoEditorFields> {
  final _controllers = <String, TextEditingController>{};
  final _focus = <String, FocusNode>{};
  final _anchors = <String, GlobalKey>{};
  final _expanded = <String, bool>{};
  final _scroll = ScrollController();

  String _groupId(String group) => '${widget.section}/$group';
  String _fieldId(String field) => '${widget.section}/$field';

  Map<String, List<String>> get _groups {
    final keys = sourceEditorSections[widget.section]!.keys.toSet();
    final groups = <String, List<String>>{};
    void take(String title, List<String> requested) {
      final fields = requested.where(keys.contains).toList();
      if (fields.isEmpty) return;
      groups[title] = fields;
      keys.removeAll(fields);
    }

    switch (widget.section) {
      case '基本':
        take('书源信息', [
          'bookSourceName',
          'bookSourceUrl',
          'bookSourceGroup',
          'bookSourceComment',
        ]);
        take('类型与开关', ['bookSourceType', 'enabled', 'enabledExplore']);
        take('匹配与排序', ['bookUrlPattern', 'customOrder', 'weight']);
        take('时间信息', ['lastUpdateTime', 'respondTime']);
      case '请求':
        take('请求设置', ['header', 'enabledCookieJar', 'concurrentRate']);
        take('登录设置', ['loginUrl', 'loginUi', 'loginCheckJs']);
        take('脚本与变量', ['jsLib', 'variableComment', 'coverDecodeJs']);
        take('阅读事件', ['eventListener', 'customButton']);
      case '搜索' || '发现':
        take('入口与列表', [
          'searchUrl',
          'checkKeyWord',
          'exploreUrl',
          'exploreScreen',
          'bookList',
          'bookUrl',
        ]);
        take('书籍信息', ['name', 'author', 'kind', 'coverUrl']);
        take('简介与更新', ['intro', 'lastChapter', 'updateTime', 'wordCount']);
      case '详情':
        take('页面与目录', ['init', 'tocUrl', 'canReName', 'downloadUrls']);
        take('书籍信息', ['name', 'author', 'kind', 'coverUrl']);
        take('简介与更新', ['intro', 'lastChapter', 'updateTime', 'wordCount']);
      case '目录':
        take('章节列表', ['chapterList', 'chapterName', 'chapterUrl']);
        take('分页与更新', ['nextTocUrl', 'updateTime']);
        take('章节状态', ['isVolume', 'isVip', 'isPay']);
        take('脚本处理', ['preUpdateJs', 'formatJs']);
      case '正文':
        take('正文与分页', ['content', 'subContent', 'title', 'nextContentUrl']);
        take('提取与替换', ['webJs', 'sourceRegex', 'replaceRegex']);
        take('图片处理', ['imageStyle', 'imageDecode']);
        take('购买与回调', ['payAction', 'callBackJs']);
      case '评论':
        take('评论内容', ['comments', 'chapterComments', 'reviews']);
        take('统计与回复', ['ideas', 'replies']);
      case '段评规则':
        take('段评内容', [
          'reviewUrl',
          'avatarRule',
          'contentRule',
          'postTimeRule',
        ]);
        take('回复与投票', ['reviewQuoteUrl', 'voteUpUrl', 'voteDownUrl']);
        take('发送与删除', ['postReviewUrl', 'postQuoteUrl', 'deleteUrl']);
    }
    if (keys.isNotEmpty) groups['其他规则'] = keys.toList();
    return groups;
  }

  @override
  void didUpdateWidget(covariant LegadoEditorFields oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.draft, widget.draft)) {
      for (final entry in _controllers.entries) {
        final separator = entry.key.indexOf('/');
        final section = entry.key.substring(0, separator);
        final key = entry.key.substring(separator + 1);
        final text = widget.draft.get(section, key)?.toString() ?? '';
        if (entry.value.text != text) entry.value.text = text;
      }
    }
    if (oldWidget.section != widget.section) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _scroll.hasClients) _scroll.jumpTo(0);
      });
    }
  }

  @override
  void dispose() {
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    for (final node in _focus.values) {
      node.dispose();
    }
    _scroll.dispose();
    super.dispose();
  }

  TextEditingController _controller(String key) =>
      _controllers.putIfAbsent(_fieldId(key), () {
        return TextEditingController(
          text: widget.draft.get(widget.section, key)?.toString() ?? '',
        );
      });

  /// Opens a collapsed group, brings a field into view, and focuses its input.
  /// Accepts the JSON key or the complete `source-section-key` widget key.
  Future<void> reveal(String fieldKey) async {
    final prefix = 'source-${widget.section}-';
    final key = fieldKey.startsWith(prefix)
        ? fieldKey.substring(prefix.length)
        : fieldKey;
    final section = widget.section;
    final groups = _groups;
    final matching = groups.entries.where((e) => e.value.contains(key));
    if (matching.isEmpty || !mounted) return;
    setState(() => _expanded[_groupId(matching.first.key)] = true);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || section != widget.section) return;
    final anchor = _anchors[_fieldId(key)]?.currentContext;
    if (anchor == null || !anchor.mounted) return;
    await Scrollable.ensureVisible(anchor, alignment: .15);
    if (mounted && widget.enabled && section == widget.section) {
      _focus[_fieldId(key)]?.requestFocus();
    }
  }

  void _write(String key, Object value) {
    final wasFilled = _filled(key);
    widget.draft.set(widget.section, key, value);
    // Text controllers repaint independently. Only the group count and
    // switches need to rebuild the section.
    if (value is bool || wasFilled != _filled(key)) setState(() {});
    widget.onChanged();
  }

  bool _filled(String key) {
    final value = widget.draft.get(widget.section, key);
    return value != null && value != '';
  }

  Future<void> _expandRule(String key, String label) async {
    if (!widget.enabled) return;
    final section = widget.section;
    final draft = widget.draft;
    final result = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => _LegadoRuleEditor(
          label: label,
          field: key,
          value: _controller(key).text,
        ),
      ),
    );
    if (!mounted ||
        !widget.enabled ||
        result == null ||
        section != widget.section ||
        !identical(draft, widget.draft)) {
      return;
    }
    final controller = _controller(key);
    if (result == controller.text) return;
    controller.text = result;
    _write(key, result);
  }

  Widget _field(String key) {
    final label = sourceEditorSections[widget.section]![key]!;
    final fieldKey = ValueKey('source-${widget.section}-$key');
    final anchor = _anchors.putIfAbsent(_fieldId(key), GlobalKey.new);
    if (LegadoSourceDraft.switches.contains(key)) {
      return Padding(
        key: anchor,
        padding: const EdgeInsets.only(bottom: 8),
        child: LegadoSwitchRow(
          key: fieldKey,
          title: label,
          subtitle: key,
          value: widget.draft.get(widget.section, key) == true,
          onChanged: widget.enabled ? (value) => _write(key, value) : null,
        ),
      );
    }
    final parenthesis = label.indexOf('（');
    final shortLabel = parenthesis < 0
        ? label
        : label.substring(0, parenthesis);
    final hint = parenthesis < 0
        ? key
        : '$key\n${label.substring(parenthesis + 1, label.length - 1)}';
    final numeric = LegadoSourceDraft.numbers.contains(key);
    final simple = numeric || ['bookSourceName', 'bookSourceUrl'].contains(key);
    return Padding(
      key: anchor,
      padding: const EdgeInsets.only(top: 8, bottom: 16),
      child: TextFormField(
        key: fieldKey,
        controller: _controller(key),
        focusNode: _focus.putIfAbsent(_fieldId(key), FocusNode.new),
        enabled: widget.enabled,
        autocorrect: false,
        enableSuggestions: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        minLines: 1,
        maxLines: simple ? 1 : 5,
        keyboardType: numeric
            ? const TextInputType.numberWithOptions(signed: true)
            : simple
            ? TextInputType.text
            : TextInputType.multiline,
        decoration: InputDecoration(
          labelText: shortLabel,
          helperText: hint,
          helperMaxLines: 8,
          alignLabelWithHint: true,
          border: const OutlineInputBorder(),
          suffixIcon: numeric
              ? null
              : IconButton(
                  tooltip: '展开编辑$label',
                  onPressed: widget.enabled
                      ? () => _expandRule(key, label)
                      : null,
                  icon: const Icon(Icons.open_in_full, size: 18),
                ),
        ),
        onChanged: (text) => _write(key, text),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final tokens = LegadoSourceManagerSurface.tokensOf(context);
    final groups = _groups;
    return SingleChildScrollView(
      key: PageStorageKey('source-editor-fields-${widget.section}'),
      controller: _scroll,
      padding: EdgeInsets.fromLTRB(
        tokens.pageGutter,
        12,
        tokens.pageGutter,
        32,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final entry in groups.entries) ...[
            Builder(
              builder: (context) {
                final expanded = _expanded[_groupId(entry.key)] ?? true;
                final fields = entry.value;
                final filled = fields.where(_filled).length;
                return LegadoSourceManagerSurface(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Semantics(
                        header: true,
                        button: true,
                        expanded: expanded,
                        child: InkWell(
                          key: ValueKey(
                            'source-group-${widget.section}-${entry.key}',
                          ),
                          onTap: () {
                            FocusScope.of(context).unfocus();
                            setState(() {
                              _expanded[_groupId(entry.key)] = !expanded;
                            });
                          },
                          child: Padding(
                            padding: EdgeInsets.all(tokens.panelPadding),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    entry.key,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleSmall
                                        ?.copyWith(color: palette.ink),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Text(
                                  '$filled/${fields.length}',
                                  style: Theme.of(context).textTheme.bodySmall
                                      ?.copyWith(color: palette.muted),
                                ),
                                const SizedBox(width: 8),
                                Icon(
                                  expanded
                                      ? Icons.expand_less
                                      : Icons.expand_more,
                                  color: palette.muted,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      if (expanded)
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            tokens.panelPadding,
                            0,
                            tokens.panelPadding,
                            0,
                          ),
                          child: Column(children: fields.map(_field).toList()),
                        ),
                    ],
                  ),
                );
              },
            ),
            SizedBox(height: tokens.entryGap),
          ],
        ],
      ),
    );
  }
}

class _LegadoRuleEditor extends StatefulWidget {
  const _LegadoRuleEditor({
    required this.label,
    required this.field,
    required this.value,
  });

  final String label;
  final String field;
  final String value;

  @override
  State<_LegadoRuleEditor> createState() => _LegadoRuleEditorState();
}

class _LegadoRuleEditorState extends State<_LegadoRuleEditor>
    implements PopEntry<String> {
  late final _text = TextEditingController(text: widget.value);
  ModalRoute<dynamic>? _route;
  bool _confirming = false;

  // Update the route synchronously. A back event can arrive after a text
  // edit but before a rebuilt PopScope would see the new value.
  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier(true);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (_route == route) return;
    _route?.unregisterPopEntry(this);
    _route = route;
    _route?.registerPopEntry(this);
  }

  @override
  void onPopInvoked(bool didPop) {
    if (!didPop) _confirmExit();
  }

  @override
  void onPopInvokedWithResult(bool didPop, String? result) {
    if (!didPop) _confirmExit();
  }

  Future<void> _confirmExit() async {
    if (_confirming) return;
    _confirming = true;
    FocusScope.of(context).unfocus();
    try {
      final apply = await showDialog<bool>(
        context: context,
        builder: (dialog) => AppConfirmDialog(
          title: '应用规则修改？',
          content: const Text('应用后会更新书源草稿，仍需在编辑页保存。'),
          scrollable: true,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('继续编辑'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('放弃修改'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('应用'),
            ),
          ],
        ),
      );
      if (mounted && apply != null) {
        Navigator.pop(context, apply ? _text.text : null);
      }
    } finally {
      _confirming = false;
    }
  }

  @override
  void dispose() {
    _route?.unregisterPopEntry(this);
    canPopNotifier.dispose();
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final tokens = LegadoSourceManagerSurface.tokensOf(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        backgroundColor: palette.canvas,
        leading: IconButton(
          tooltip: '取消规则编辑',
          onPressed: () => Navigator.maybePop(context),
          icon: const Icon(Icons.close),
        ),
        title: Text(widget.label, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, _text.text),
            child: const Text('应用'),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            tokens.pageGutter,
            8,
            tokens.pageGutter,
            12,
          ),
          child: TextField(
            key: const ValueKey('source-rule-expanded'),
            controller: _text,
            onChanged: (value) => canPopNotifier.value = value == widget.value,
            expands: true,
            minLines: null,
            maxLines: null,
            textAlignVertical: TextAlignVertical.top,
            autocorrect: false,
            enableSuggestions: false,
            smartDashesType: SmartDashesType.disabled,
            smartQuotesType: SmartQuotesType.disabled,
            keyboardType: TextInputType.multiline,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: palette.ink,
              fontFamily: 'monospace',
            ),
            decoration: InputDecoration(
              labelText: widget.field,
              alignLabelWithHint: true,
              filled: true,
              fillColor: palette.surface,
              border: const OutlineInputBorder(),
            ),
          ),
        ),
      ),
    );
  }
}
