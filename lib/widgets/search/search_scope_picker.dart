import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../models/search_scope.dart';
import '../../pages/legado_source_manager_page.dart';
import '../../pages/plugin_manager_page.dart';
import '../../services/legado_source_store.dart';
import '../../services/plugin_manager.dart';
import '../../services/search_scope_store.dart';

Future<SearchScope?> showSearchScopePicker(
  BuildContext context, {
  required SearchScope current,
  List<SearchScopeSource>? sources,
  SearchScopeStore? store,
}) {
  FocusScope.of(context).unfocus();
  return showModalBottomSheet<SearchScope>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) =>
        SearchScopePicker(current: current, sources: sources, store: store),
  );
}

/// Source data is snapshotted once when the sheet opens. Search progress never
/// rebuilds thousands of rows, and only visible source rows are built.
class SearchScopePicker extends StatefulWidget {
  const SearchScopePicker({
    super.key,
    required this.current,
    this.sources,
    this.store,
  });

  final SearchScope current;
  final List<SearchScopeSource>? sources;
  final SearchScopeStore? store;

  @override
  State<SearchScopePicker> createState() => _SearchScopePickerState();
}

class _SearchScopePickerState extends State<SearchScopePicker> {
  late final _store = widget.store ?? SearchScopeStore.instance;
  final _queryController = TextEditingController();
  late SearchScopeKind _kind = widget.current.kind;
  late Set<String> _selected = {...widget.current.ids};
  List<SearchScopeSource> _sources = const [];
  List<SearchScopeSource> _visible = const [];
  List<String> _groups = const [];
  Map<String, Set<String>> _groupIds = const {};
  Set<String> _knownIds = const {};
  SearchScopePreferences _preferences = const SearchScopePreferences();
  String _category = 'all';
  String _query = '';
  String? _selectionLabel;
  String? _error;
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _selectionLabel = widget.current.kind == SearchScopeKind.selection
        ? widget.current.label
        : null;
    _load();
  }

  @override
  void dispose() {
    _queryController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_loading && mounted) setState(() => _loading = true);
    try {
      final entries = widget.sources;
      List<SearchScopeSource> sources;
      if (entries != null) {
        sources = entries;
      } else {
        await Future.wait([
          LegadoSourceStore.instance.init(),
          PluginManager.instance.init(),
        ]);
        sources = [
          const SearchScopeSource(
            id: 'fanqie',
            name: SearchScope.fanqieLabel,
            groups: ['内置来源'],
            description: '内置搜索',
          ),
          const SearchScopeSource(
            id: 'shuqi',
            name: SearchScope.shuqiLabel,
            groups: ['内置来源'],
            description: '内置搜索',
          ),
          for (final source in LegadoSourceStore.instance.searchableSources)
            SearchScopeSource(
              id: 'legado:${source.sourceId}',
              name: source.bookSourceName,
              domain: Uri.tryParse(source.bookSourceUrl)?.host ?? '',
              groups: source.groups,
              description: 'Legado',
            ),
          for (final plugin in PluginManager.instance.plugins)
            if (plugin.enabled && plugin.supportsSearch && !plugin.isRevoked)
              SearchScopeSource(
                id: 'plugin:${plugin.id}',
                name: plugin.name,
                domain: plugin.httpHosts.join(' · '),
                groups: ['ZIP 插件'],
                description: plugin.isOfficial ? '官方插件' : 'ZIP 插件',
              ),
        ];
      }
      final preferences = await _store.preferences();
      if (!mounted) return;
      final unique = {for (final entry in sources) entry.id: entry};
      setState(() {
        _sources = unique.values.toList(growable: false);
        _knownIds = unique.keys.toSet();
        final groups = <String, Set<String>>{};
        for (final entry in _sources) {
          for (final group in entry.groups) {
            groups.putIfAbsent(group, () => <String>{}).add(entry.id);
          }
        }
        _groupIds = groups;
        _groups = groups.keys.toList()..sort();
        _preferences = preferences;
        if (_kind == SearchScopeKind.all) _selected = unique.keys.toSet();
        _loading = false;
        _error = null;
        _filter();
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '来源读取失败，未更改搜索范围。请重试。';
        });
      }
    }
  }

  Set<String> get _known => _knownIds;

  void _filter() {
    final recent = _preferences.recent.expand((scope) => scope.ids).toSet();
    _visible = _sources
        .where((entry) {
          if (!entry.matches(_query)) return false;
          return switch (_category) {
            'selected' => _selected.contains(entry.id),
            'pinned' => _preferences.pinnedIds.contains(entry.id),
            'recent' => recent.contains(entry.id),
            'all' || 'combinations' => true,
            _ => entry.groups.contains(_category.substring(6)),
          };
        })
        .toList(growable: false);
  }

  void _choose(SearchScope scope) {
    setState(() {
      _kind = scope.kind;
      _selectionLabel = scope.kind == SearchScopeKind.selection
          ? scope.label
          : null;
      _selected = scope.kind == SearchScopeKind.all
          ? {..._known}
          : {...scope.ids};
      _error = null;
      _filter();
    });
  }

  void _toggle(String id, bool value) {
    setState(() {
      _kind = SearchScopeKind.selection;
      _selectionLabel = null;
      value ? _selected.add(id) : _selected.remove(id);
      _filter();
    });
  }

  void _toggleGroup(String group, bool value) {
    final ids = _groupIds[group] ?? const <String>{};
    setState(() {
      _kind = SearchScopeKind.selection;
      _selectionLabel = null;
      value ? _selected.addAll(ids) : _selected.removeAll(ids);
      _filter();
    });
  }

  Future<void> _pin(SearchScopeSource entry) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await _store.pin(entry.id, !_preferences.pinnedIds.contains(entry.id));
      final prefs = await _store.preferences();
      if (mounted) {
        setState(() {
          _preferences = prefs;
          _filter();
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '常用来源未能保存，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _saveCombination() async {
    if (_selected.isEmpty || _saving) return;
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _SaveCombinationDialog(),
    );
    if (name == null || !mounted) return;
    setState(() => _saving = true);
    try {
      await _store.saveCombination(
        SearchScope.selection(ids: {..._selected}, label: name),
      );
      final prefs = await _store.preferences();
      if (mounted) {
        setState(() {
          _preferences = prefs;
          _category = 'combinations';
          _filter();
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '搜索组合未能保存，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _removeCombination(SearchScope scope) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await _store.removeCombination(scope.label);
      final prefs = await _store.preferences();
      if (mounted) setState(() => _preferences = prefs);
    } catch (_) {
      if (mounted) setState(() => _error = '组合删除失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  SearchScope _result() => switch (_kind) {
    SearchScopeKind.fanqie => const SearchScope.fanqie(),
    SearchScopeKind.shuqi => const SearchScope.shuqi(),
    SearchScopeKind.all => const SearchScope.all(),
    SearchScopeKind.selection => SearchScope.selection(
      ids: Set.unmodifiable(_selected),
      label:
          _selectionLabel ??
          (_selected.length == 1
              ? _sources
                        .where((entry) => _selected.contains(entry.id))
                        .firstOrNull
                        ?.name ??
                    '来源已移除'
              : '自选 ${_selected.length} 个来源'),
    ),
  };

  Widget _categoryTile(String id, String label, {String? group}) {
    final groupIds = group == null
        ? const <String>{}
        : _groupIds[group] ?? const <String>{};
    final selected = groupIds.intersection(_selected).length;
    return Material(
      color: _category == id
          ? Theme.of(context).colorScheme.secondaryContainer
          : Colors.transparent,
      child: InkWell(
        onTap: () => setState(() {
          _category = id;
          _filter();
        }),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, maxLines: 3, overflow: TextOverflow.ellipsis),
              if (group != null)
                Checkbox(
                  visualDensity: VisualDensity.compact,
                  tristate: true,
                  value: selected == 0
                      ? false
                      : selected == groupIds.length
                      ? true
                      : null,
                  semanticLabel: '$group 全组选择',
                  onChanged: (_) =>
                      _toggleGroup(group, selected != groupIds.length),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sourceRow(SearchScopeSource entry) {
    final checked = _selected.contains(entry.id);
    final pinned = _preferences.pinnedIds.contains(entry.id);
    return ListTile(
      key: ValueKey('search-scope-source:${entry.id}'),
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      leading: Checkbox(
        value: checked,
        onChanged: (value) => _toggle(entry.id, value ?? false),
        semanticLabel: '选择 ${entry.name}',
      ),
      titleTextStyle: Theme.of(context).textTheme.titleMedium,
      subtitleTextStyle: Theme.of(context).textTheme.bodySmall,
      title: Text(entry.name, maxLines: 3, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          entry.description,
          entry.domain,
        ].where((part) => part.isNotEmpty).join(' · '),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: IconButton(
        tooltip: pinned ? '取消常用 ${entry.name}' : '设为常用 ${entry.name}',
        icon: Icon(pinned ? Icons.star : Icons.star_border),
        onPressed: _saving ? null : () => _pin(entry),
      ),
      onTap: () => _toggle(entry.id, !checked),
    );
  }

  Widget _list() {
    if (_category == 'combinations') {
      final combinations = _preferences.combinations;
      return combinations.isEmpty
          ? const Center(
              child: Padding(
                padding: EdgeInsets.all(12),
                child: Text('选择来源后，可保存为搜索组合'),
              ),
            )
          : ListView.builder(
              itemCount: combinations.length,
              itemBuilder: (context, index) {
                final scope = combinations[index];
                return ListTile(
                  title: Text(scope.label),
                  subtitle: Text('${scope.ids.length} 个来源'),
                  trailing: IconButton(
                    tooltip: '删除组合 ${scope.label}',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: _saving ? null : () => _removeCombination(scope),
                  ),
                  onTap: () => _choose(scope),
                );
              },
            );
    }
    return _visible.isEmpty
        ? const Center(
            child: Padding(
              padding: EdgeInsets.all(12),
              child: Text('没有符合条件的可搜索来源'),
            ),
          )
        : ListView.builder(
            key: ValueKey('search-scope-list:$_category:$_query'),
            itemCount: _visible.length,
            itemBuilder: (context, index) => _sourceRow(_visible[index]),
          );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final maxHeight = math.max(
      160.0,
      media.size.height - media.viewInsets.bottom - media.padding.top,
    );
    final height = math.min(media.size.height * .9, maxHeight);
    final missing = _selected.difference(_known).length;
    return Padding(
      padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
      child: SizedBox(
        height: height,
        child: SafeArea(
          top: false,
          child: Column(
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: height * .55),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
                        child: Row(
                          children: [
                            const Expanded(
                              child: Text(
                                '搜索范围',
                                style: TextStyle(
                                  fontSize: 20,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            PopupMenuButton<String>(
                              tooltip: '来源管理',
                              onSelected: (target) {
                                Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                    builder: (_) => target == 'legado'
                                        ? const LegadoSourceManagerPage()
                                        : const PluginManagerPage(),
                                  ),
                                ).then((_) {
                                  if (mounted) _load();
                                });
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: 'legado',
                                  child: Text('社区书源管理'),
                                ),
                                PopupMenuItem(
                                  value: 'plugins',
                                  child: Text('ZIP 插件管理'),
                                ),
                              ],
                              child: const Padding(
                                padding: EdgeInsets.all(12),
                                child: Text('管理'),
                              ),
                            ),
                            IconButton(
                              tooltip: '关闭搜索范围',
                              onPressed: () => Navigator.pop(context),
                              icon: const Icon(Icons.close),
                            ),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Wrap(
                            spacing: 8,
                            children: [
                              for (final scope in [
                                const SearchScope.fanqie(),
                                const SearchScope.shuqi(),
                                const SearchScope.all(),
                              ])
                                ChoiceChip(
                                  label: Text(scope.label),
                                  selected: _kind == scope.kind,
                                  onSelected: (_) =>
                                      Navigator.pop(context, scope),
                                ),
                            ],
                          ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                        child: TextField(
                          controller: _queryController,
                          key: const Key('search-scope-query'),
                          decoration: const InputDecoration(
                            hintText: '搜索书源、分组或域名',
                            prefixIcon: Icon(Icons.search),
                            isDense: true,
                          ),
                          onChanged: (value) => setState(() {
                            _query = value;
                            _filter();
                          }),
                        ),
                      ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                _error!,
                                style: TextStyle(
                                  color: Theme.of(context).colorScheme.error,
                                ),
                              ),
                              TextButton(
                                onPressed: _loading ? null : _load,
                                child: const Text('重新加载来源'),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (_loading)
                const Expanded(
                  child: Center(child: CircularProgressIndicator()),
                )
              else
                Expanded(
                  child: LayoutBuilder(
                    builder: (context, constraints) => Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: (constraints.maxWidth * .27).clamp(
                            90.0,
                            160.0,
                          ),
                          child: ListView.builder(
                            itemCount: 6 + _groups.length,
                            itemBuilder: (context, index) => switch (index) {
                              0 => _categoryTile('all', '全部来源'),
                              1 => _categoryTile('pinned', '常用来源'),
                              2 => _categoryTile('recent', '最近使用'),
                              3 => _categoryTile(
                                'selected',
                                '已选择 ${_selected.length}',
                              ),
                              4 => _categoryTile('combinations', '搜索组合'),
                              5 => const Divider(),
                              _ => _categoryTile(
                                'group:${_groups[index - 6]}',
                                _groups[index - 6],
                                group: _groups[index - 6],
                              ),
                            },
                          ),
                        ),
                        const VerticalDivider(width: 1),
                        Expanded(
                          child: Column(
                            children: [
                              if (_category != 'combinations')
                                Wrap(
                                  spacing: 4,
                                  children: [
                                    TextButton(
                                      onPressed: () => setState(() {
                                        _kind = SearchScopeKind.selection;
                                        _selectionLabel = null;
                                        _selected.addAll(
                                          _visible.map((entry) => entry.id),
                                        );
                                        _filter();
                                      }),
                                      child: const Text('全选当前'),
                                    ),
                                    TextButton(
                                      onPressed: () => setState(() {
                                        _kind = SearchScopeKind.selection;
                                        _selectionLabel = null;
                                        for (final entry in _visible) {
                                          _selected.contains(entry.id)
                                              ? _selected.remove(entry.id)
                                              : _selected.add(entry.id);
                                        }
                                        _filter();
                                      }),
                                      child: const Text('反选当前'),
                                    ),
                                  ],
                                ),
                              Expanded(child: _list()),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: height * .35),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!_loading && missing > 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          child: Wrap(
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text('$missing 个已选来源已停用或移除，搜索时将跳过，不会扩大范围'),
                              TextButton(
                                onPressed: () => setState(() {
                                  _kind = SearchScopeKind.selection;
                                  _selectionLabel = null;
                                  _selected.retainAll(_knownIds);
                                  _filter();
                                }),
                                child: const Text('移除不可用来源'),
                              ),
                            ],
                          ),
                        ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                        child: Wrap(
                          spacing: 12,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text('已选择 ${_selected.length} 个来源'),
                            TextButton(
                              onPressed:
                                  _selected.isEmpty || _saving || _loading
                                  ? null
                                  : _saveCombination,
                              child: const Text('保存组合'),
                            ),
                            FilledButton(
                              key: const Key('search-scope-confirm'),
                              onPressed:
                                  _loading || _saving || _selected.isEmpty
                                  ? null
                                  : () => Navigator.pop(context, _result()),
                              child: const Text('确定范围'),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SaveCombinationDialog extends StatefulWidget {
  const _SaveCombinationDialog();

  @override
  State<_SaveCombinationDialog> createState() => _SaveCombinationDialogState();
}

class _SaveCombinationDialogState extends State<_SaveCombinationDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final name = _controller.text.trim();
    if (name.isNotEmpty) Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('保存搜索组合'),
    content: TextField(
      controller: _controller,
      autofocus: true,
      maxLength: 40,
      decoration: const InputDecoration(labelText: '组合名称'),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      TextButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}
