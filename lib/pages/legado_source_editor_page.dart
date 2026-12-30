import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../services/legado_source_editor.dart';
import '../services/legado_source_probe.dart';
import '../services/legado_source_store.dart';
import '../widgets/expressive/expressive_feedback.dart';
import '../widgets/home/home_design.dart';
import '../widgets/legado_editor_fields.dart';
import '../widgets/legado_editor_json.dart';
import '../widgets/legado_editor_navigation.dart';
import '../widgets/legado_source_manager_ui.dart';
import '../widgets/settings/settings_widgets.dart';
import 'legado_source_debug_page.dart';

class LegadoSourceEditorPage extends StatefulWidget {
  const LegadoSourceEditorPage({
    super.key,
    this.source,
    this.duplicate = false,
  });
  final LegadoBookSource? source;
  final bool duplicate;

  @override
  State<LegadoSourceEditorPage> createState() => _LegadoSourceEditorPageState();
}

class _LegadoSourceEditorPageState extends State<LegadoSourceEditorPage> {
  final _json = TextEditingController();
  late LegadoSourceDraft _draft;
  String _section = '基本';
  final _fields = GlobalKey<LegadoEditorFieldsState>();
  late final Map<String, dynamic> _initialData;
  bool _edited = false;
  bool _confirmingExit = false;
  bool get _raw => _section == 'JSON';
  int? _errorOffset;
  bool _saving = false;
  String? _error;

  LegadoBookSource? get _original => widget.duplicate ? null : widget.source;

  @override
  void initState() {
    super.initState();
    final source =
        widget.source ??
        const LegadoBookSource(bookSourceName: '', bookSourceUrl: '');
    _initialData = source.toJson();
    if (widget.duplicate) {
      final installed = LegadoSourceStore.instance.sources
          .map((s) => s.bookSourceUrl)
          .toSet();
      final base = '${source.bookSourceUrl}#copy';
      var address = base;
      var suffix = 1;
      while (installed.contains(address)) {
        address = '$base${++suffix}';
      }
      _initialData['bookSourceName'] =
          '${source.bookSourceName} 副本${suffix == 1 ? '' : suffix}';
      _initialData['bookSourceUrl'] = address;
    }
    _draft = LegadoSourceDraft(_initialData);
  }

  @override
  void dispose() {
    _json.dispose();
    super.dispose();
  }

  void _clearError() {
    _error = null;
    _errorOffset = null;
  }

  void _changed() {
    if (_edited && _error == null) return;
    setState(() {
      _edited = true;
      _clearError();
    });
  }

  LegadoSourceDraft _read() =>
      _raw ? LegadoSourceDraft.parse(_json.text) : _draft;

  // Restoring a cleared field re-inserts the key at the end of its map.
  // Key order and indentation are immaterial, list order is significant.
  static bool _sameJson(Object? a, Object? b) {
    if (a is Map && b is Map) {
      return a.length == b.length &&
          a.keys.every(
            (key) => b.containsKey(key) && _sameJson(a[key], b[key]),
          );
    }
    if (a is List && b is List) {
      return a.length == b.length &&
          a.asMap().entries.every(
            (entry) => _sameJson(entry.value, b[entry.key]),
          );
    }
    return a == b;
  }

  bool get _hasChanges {
    if (!_edited) return false;
    try {
      return !_sameJson(_read().data, _initialData);
    } on FormatException {
      // An incomplete JSON edit is still a draft worth protecting.
      return true;
    }
  }

  Future<void> _confirmExit() async {
    if (_saving || _confirmingExit) return;
    _confirmingExit = true;
    try {
      final discard =
          !_hasChanges ||
          await showSettingsConfirmDialog(
            context: context,
            title: '放弃未保存的修改？',
            message: '退出后，本次编辑的内容将丢失。',
            cancelLabel: '继续编辑',
            confirmLabel: '放弃修改',
            destructive: true,
            scrollable: true,
          );
      if (mounted && discard) Navigator.pop(context);
    } finally {
      _confirmingExit = false;
    }
  }

  void _reveal(String section, String field) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _section == section) _fields.currentState?.reveal(field);
    });
  }

  void _report(Object error) {
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = false;
      _errorOffset = null;
      if (error is FormatException) {
        final offset = error.offset;
        if (_raw && offset != null && error.source == _json.text) {
          _errorOffset = offset;
          final line =
              '\n'.allMatches(_json.text.substring(0, offset)).length + 1;
          final hint = switch (error.message) {
            'Unexpected character' => '请检查此处的字符、引号或逗号',
            'Unexpected end of input' => '内容不完整，请检查引号和括号是否成对',
            'Unterminated string' => '字符串缺少结束引号',
            'Unrecognized string escape' => '转义字符无效',
            _ => error.message,
          };
          _error = 'JSON 第 $line 行格式错误，$hint';
        } else {
          _error = error.message;
        }
        if (!_raw && error is LegadoFieldError) {
          _section = error.section;
          _reveal(error.section, error.field);
        }
      } else {
        _error = error is StateError ? error.message : error.toString();
      }
    });
  }

  void _format() {
    try {
      final parsed = _read()..validate();
      _json.text = parsed.pretty();
      setState(_clearError);
      showAppNotice(context, 'JSON 格式正确');
    } on FormatException catch (error) {
      _report(error);
    }
  }

  void _select(String section, {String? field}) {
    if (_saving || (section == _section && field == null)) return;
    FocusScope.of(context).unfocus();
    try {
      // Do not leave the JSON editor or replace the draft on a parse error.
      if (_raw) _draft = _read();
      if (section == 'JSON') _json.text = _draft.pretty();
      setState(() {
        _section = section;
        _clearError();
      });
      if (field != null) _reveal(section, field);
    } on FormatException catch (error) {
      _report(error);
    }
  }

  Future<void> _findField() async {
    FocusScope.of(context).unfocus();
    final target = await Navigator.push<EditorField>(
      context,
      MaterialPageRoute(builder: (_) => const LegadoEditorFieldPicker()),
    );
    if (mounted && target != null) {
      _select(target.section, field: target.field);
    }
  }

  static const _debugSteps = {
    '请求': LegadoCheckStep.domain,
    '搜索': LegadoCheckStep.search,
    '发现': LegadoCheckStep.explore,
    '详情': LegadoCheckStep.info,
    '目录': LegadoCheckStep.toc,
    '正文': LegadoCheckStep.content,
  };

  Future<void> _submit({bool debug = false}) async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(_clearError);
    try {
      var source = _read().source();
      final old = _original;
      final changedUrl =
          old != null && source.bookSourceUrl != old.bookSourceUrl;
      if (debug) {
        if (!changedUrl && old != null) {
          source = source.copyWith(variantName: old.variantName);
        }
        LegadoCheckStep? editStep;
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => LegadoSourceDebugPage(
              source: source,
              initialStep: _debugSteps[_section],
              onEditStep: (step) => editStep = step,
            ),
          ),
        );
        final target = editStep;
        if (mounted && target != null) {
          _select(_debugSteps.entries.firstWhere((e) => e.value == target).key);
        }
        return;
      }
      if (changedUrl) {
        final confirmed = await showSettingsConfirmDialog(
          context: context,
          title: '地址已更改',
          message: '将另存为新书源，原书源及书架记录继续保留。',
          cancelLabel: '返回编辑',
          confirmLabel: '另存',
          scrollable: true,
        );
        if (!confirmed || !mounted) return;
      }
      setState(() => _saving = true);
      if (source.lastUpdateTime == (widget.source?.lastUpdateTime ?? 0)) {
        source = source.copyWith(
          lastUpdateTime: DateTime.now().millisecondsSinceEpoch,
        );
      }
      await LegadoSourceStore.instance.saveEdited(source, original: old);
      if (mounted) Navigator.pop(context, true);
    } catch (error) {
      if (mounted) _report(error);
    }
  }

  Widget _editor(BuildContext context, {required double availableHeight}) {
    if (_raw) {
      return LegadoEditorJson(
        controller: _json,
        enabled: !_saving,
        onChanged: _changed,
        onFormat: _format,
        error: _error,
        errorOffset: _errorOffset,
      );
    }
    return Column(
      children: [
        if (_error case final message?)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: availableHeight / 3),
            child: SingleChildScrollView(
              child: Semantics(
                liveRegion: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 4,
                  ),
                  child: Text(
                    message,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              ),
            ),
          ),
        Expanded(
          child: LegadoEditorFields(
            key: _fields,
            draft: _draft,
            section: _section,
            enabled: !_saving,
            onChanged: _changed,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final title = widget.duplicate
        ? '复制书源'
        : widget.source == null
        ? '新建书源'
        : '编辑书源';
    return PopScope<Object?>(
      canPop: !_edited && !_saving,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _confirmExit();
      },
      child: Scaffold(
        backgroundColor: palette.canvas,
        appBar: AppBar(
          backgroundColor: palette.canvas,
          surfaceTintColor: Colors.transparent,
          titleSpacing: 4,
          title: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(title, maxLines: 1),
          ),
          actions: [
            IconButton(
              tooltip: '查找字段',
              onPressed: _saving ? null : _findField,
              icon: const Icon(Icons.search),
            ),
            IconButton(
              tooltip: '调试书源',
              onPressed: _saving ? null : () => _submit(debug: true),
              icon: const Icon(Icons.bug_report_outlined),
            ),
            TextButton(
              onPressed: _saving ? null : _submit,
              child: const Text('保存'),
            ),
          ],
          bottom: _saving
              ? const PreferredSize(
                  preferredSize: Size.fromHeight(4),
                  child: LinearProgressIndicator(semanticsLabel: '正在保存书源'),
                )
              : null,
        ),
        body: LegadoSourceManagerBackdrop(
          child: SafeArea(
            top: false,
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1140),
                child: LayoutBuilder(
                  builder: (context, bounds) {
                    // Keep the input in place as the keyboard animates in.
                    // Short landscape windows have room beside it, not above it.
                    final short = bounds.maxHeight < 200;
                    final wide =
                        bounds.maxWidth >= 840 ||
                        (short && bounds.maxWidth >= 600);
                    final navigation = LegadoEditorNavigation(
                      vertical: wide,
                      selected: _section,
                      onSelect: _saving ? null : _select,
                    );
                    return Flex(
                      direction: wide ? Axis.horizontal : Axis.vertical,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (wide)
                          SizedBox(width: 190, child: navigation)
                        else if (!short ||
                            MediaQuery.viewInsetsOf(context).bottom == 0)
                          navigation,
                        Expanded(
                          child: _editor(
                            context,
                            availableHeight: bounds.maxHeight,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
