import 'package:material_ui/material_ui.dart';

import '../services/legado_book_service.dart';

typedef ExploreFilterSelection = ({
  Map<String, String> values,
  List<String> actions,
});

/// Keep edits private to the dialog. Closing it without applying must not
/// change the filters used for the current list's next page.
Future<ExploreFilterSelection?> showLegadoExploreFilters(
  BuildContext context, {
  required List<LegadoExploreControl> controls,
  required Map<String, String> current,
}) {
  final values = Map.of(current);
  return showDialog<ExploreFilterSelection>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        void apply([LegadoExploreControl? button]) {
          Navigator.pop<ExploreFilterSelection>(context, (
            values: values,
            actions: [
              for (final control in controls)
                if (control.action.isNotEmpty &&
                    (control == button ||
                        control.type != LegadoExploreControlType.button &&
                            current[control.title] != values[control.title]))
                  control.action,
            ],
          ));
        }

        Widget field(LegadoExploreControl control) {
          final title = control.title;
          final value = values[title] ?? control.initial;
          final key = ValueKey('legado-filter-$title');
          void set(String next) => update(() => values[title] = next);
          final choices = control.options;
          return switch (control.type) {
            LegadoExploreControlType.text => TextFormField(
              key: key,
              initialValue: value,
              autocorrect: false,
              enableSuggestions: false,
              decoration: InputDecoration(labelText: control.label),
              onChanged: (text) => values[title] = text,
            ),
            LegadoExploreControlType.select => DropdownButtonFormField<String>(
              key: key,
              initialValue: value,
              isExpanded: true,
              decoration: InputDecoration(labelText: control.label),
              items: [
                for (final option in choices)
                  DropdownMenuItem(
                    value: option,
                    child: Text(
                      option,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (option) {
                if (option != null) set(option);
              },
            ),
            LegadoExploreControlType.toggle when choices.length == 2 =>
              SwitchListTile(
                key: key,
                contentPadding: EdgeInsets.zero,
                title: Text(control.label),
                subtitle: Text(value),
                value: value == choices.last,
                onChanged: (checked) =>
                    set(checked ? choices.last : choices.first),
              ),
            LegadoExploreControlType.toggle => OutlinedButton(
              key: key,
              onPressed: () =>
                  set(choices[(choices.indexOf(value) + 1) % choices.length]),
              child: Text('${control.label} · $value'),
            ),
            LegadoExploreControlType.button => OutlinedButton(
              key: key,
              onPressed: () => apply(control),
              child: Text(control.label),
            ),
          };
        }

        return AlertDialog(
          scrollable: true,
          title: const Text('筛选发现频道'),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final control in controls)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: field(control),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(onPressed: apply, child: const Text('应用筛选')),
          ],
        );
      },
    ),
  );
}
