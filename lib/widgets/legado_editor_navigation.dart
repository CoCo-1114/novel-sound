import 'package:material_ui/material_ui.dart';

import '../services/legado_source_editor.dart';
import 'home/home_chip.dart';
import 'home/home_design.dart';
import 'legado_source_manager_ui.dart';
import 'wenku/app_search_field.dart';

typedef EditorField = ({String section, String field});

/// Keeps the selected section in view, including jumps from search or debug.
class LegadoEditorNavigation extends StatefulWidget {
  const LegadoEditorNavigation({
    super.key,
    required this.selected,
    required this.onSelect,
    required this.vertical,
  });

  final String selected;
  final ValueChanged<String>? onSelect;
  final bool vertical;

  @override
  State<LegadoEditorNavigation> createState() => _LegadoEditorNavigationState();
}

class _LegadoEditorNavigationState extends State<LegadoEditorNavigation> {
  final _active = GlobalKey();

  @override
  void initState() {
    super.initState();
    _scrollToSelection();
  }

  @override
  void didUpdateWidget(LegadoEditorNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selected != oldWidget.selected ||
        widget.vertical != oldWidget.vertical) {
      _scrollToSelection();
    }
  }

  void _scrollToSelection() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _active.currentContext;
      if (mounted && target != null) {
        Scrollable.ensureVisible(target, alignment: .45);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final vertical = widget.vertical;
    final palette = HomePalette.of(context);
    final tokens = LegadoSourceManagerSurface.tokensOf(context);
    return SingleChildScrollView(
      scrollDirection: vertical ? Axis.vertical : Axis.horizontal,
      padding: EdgeInsets.symmetric(horizontal: tokens.pageGutter, vertical: 4),
      child: Flex(
        direction: vertical ? Axis.vertical : Axis.horizontal,
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: vertical
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.center,
        spacing: 6,
        children: [
          for (final section in [
            '基本',
            'JSON',
            ...sourceEditorSections.keys.skip(1),
          ])
            HomeChip(
              key: widget.selected == section ? _active : ValueKey(section),
              label: section,
              selected: widget.selected == section,
              style: palette.eink
                  ? HomeChipStyle.standard
                  : HomeChipStyle.inlineAccent,
              onTap: widget.onSelect == null
                  ? null
                  : () => widget.onSelect!(section),
            ),
        ],
      ),
    );
  }
}

/// Search only metadata. Rule values may contain credentials or long scripts.
class LegadoEditorFieldPicker extends StatefulWidget {
  const LegadoEditorFieldPicker({super.key});

  @override
  State<LegadoEditorFieldPicker> createState() =>
      _LegadoEditorFieldPickerState();
}

class _LegadoEditorFieldPickerState extends State<LegadoEditorFieldPicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final terms = _query.toLowerCase().split(RegExp(r'\s+'));
    final matches = <EditorField>[];
    for (final section in sourceEditorSections.entries) {
      for (final field in section.value.entries) {
        final parent = LegadoSourceDraft.container(section.key, field.key);
        final path = parent == null ? field.key : '$parent.${field.key}';
        final label = '${section.key} ${field.value} $path'.toLowerCase();
        if (terms.every(label.contains)) {
          matches.add((section: section.key, field: field.key));
        }
      }
    }
    final palette = HomePalette.of(context);
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        titleSpacing: 0,
        backgroundColor: palette.canvas,
        title: AppSearchField(
          inputKey: const ValueKey('editor-field-query'),
          hint: '字段名或规则路径',
          autofocus: true,
          embedded: true,
          showLeading: false,
          onChanged: (value) => setState(() => _query = value.trim()),
          onSubmitted: (_) {
            if (matches.length == 1) Navigator.pop(context, matches.single);
          },
        ),
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 800),
            child: matches.isEmpty
                ? const Text('没有匹配的字段')
                : ListView.builder(
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    itemCount: matches.length,
                    itemBuilder: (context, index) {
                      final match = matches[index];
                      final section = match.section;
                      final field = match.field;
                      final label = sourceEditorSections[section]![field]!;
                      return ListTile(
                        key: ValueKey('editor-hit-$section-$field'),
                        title: Text(label),
                        subtitle: Text('$section · $field'),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: () => Navigator.pop(context, match),
                      );
                    },
                  ),
          ),
        ),
      ),
    );
  }
}
