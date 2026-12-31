part of 'book_source_switcher.dart';

class _HomeSourceOption {
  const _HomeSourceOption({
    required this.id,
    required this.title,
    required this.description,
    required this.kind,
    required this.icon,
    this.groups = const [],
    this.host = '',
    this.showHost = false,
  });

  final String id;
  final String title;
  final String description;
  final String kind;
  final IconData icon;
  final List<String> groups;
  final String host;
  final bool showHost;

  bool matches(String query) {
    final text = '$title $description $host ${groups.join(' ')}'.toLowerCase();
    return query.toLowerCase().split(RegExp(r'\s+')).every(text.contains);
  }
}

class _HomeSourcePicker extends StatefulWidget {
  const _HomeSourcePicker({
    required this.recent,
    required this.builtInSearch,
    required this.pluginInitFailed,
    required this.legadoInitFailed,
    required this.recentFailed,
  });
  final List<String> recent;
  final bool builtInSearch;
  final bool pluginInitFailed;
  final bool legadoInitFailed;
  final bool recentFailed;

  @override
  State<_HomeSourcePicker> createState() => _HomeSourcePickerState();
}

class _HomeSourcePickerState extends State<_HomeSourcePicker> {
  final _query = TextEditingController();
  // Preserve the focused text field when the keyboard moves it into the list.
  final _searchKey = GlobalKey();
  String _filter = 'all';
  late bool _pluginFailed = widget.pluginInitFailed;
  late bool _legadoFailed = widget.legadoInitFailed;
  bool _retrying = false;
  List<_HomeSourceOption>? _catalog;

  @override
  void initState() {
    super.initState();
    PluginManager.instance.addListener(_catalogChanged);
    LegadoSourceStore.instance.addListener(_catalogChanged);
  }

  void _catalogChanged() {
    if (!mounted) return;
    setState(() {
      _catalog = null;
      if (_filter.startsWith('group:') &&
          !_options().any(
            (option) => option.groups.contains(_filter.substring(6)),
          )) {
        _filter = 'all';
      }
    });
  }

  @override
  void dispose() {
    PluginManager.instance.removeListener(_catalogChanged);
    LegadoSourceStore.instance.removeListener(_catalogChanged);
    _query.dispose();
    super.dispose();
  }

  List<_HomeSourceOption> _options() {
    if (_catalog != null) return _catalog!;
    final plugins = PluginManager.instance;
    final sourceOptions = LegadoSourceStore.instance.enabledSources
        .where((source) => source.isTextSource)
        .toList(growable: false);
    final names = <String, int>{};
    for (final source in sourceOptions) {
      names.update(source.bookSourceName, (n) => n + 1, ifAbsent: () => 1);
    }
    return _catalog = [
      const _HomeSourceOption(
        id: 'fanqie',
        title: '内置默认（番茄）',
        description: '首页 / 搜索 / 分类 / 榜单 / 详情 / 评论',
        kind: 'builtin',
        icon: Icons.menu_book_outlined,
      ),
      for (final plugin in plugins.plugins)
        if (plugin.enabled &&
            !plugin.isRevoked &&
            !plugins.isPluginCorrupted(plugin))
          _HomeSourceOption(
            id: 'plugin:${plugin.id}',
            title: plugin.name,
            description:
                '${plugin.publisherTrustLabel} · v${plugin.version}\n'
                '${plugin.capabilityLabels.isEmpty ? '未声明能力' : plugin.capabilityLabels.join('、')}',
            kind: 'plugin',
            icon: plugin.isOfficial
                ? Icons.verified_outlined
                : Icons.extension_outlined,
          ),
      for (final source in sourceOptions)
        _HomeSourceOption(
          id: 'legado:${source.sourceId}',
          title: source.bookSourceName,
          description: [
            'Legado',
            if (source.supportsSearch) '搜索',
            if (source.supportsExplore) '发现',
            ...source.groups,
          ].join(' · '),
          kind: 'legado',
          icon: Icons.code,
          groups: source.groups,
          host: Uri.tryParse(source.sourceId)?.host ?? source.sourceId,
          showHost: names[source.bookSourceName]! > 1,
        ),
    ];
  }

  Future<void> _retry() async {
    setState(() => _retrying = true);
    var pluginFailed = false;
    var legadoFailed = false;
    await Future.wait([
      if (_pluginFailed)
        PluginManager.instance.init().catchError((Object _) {
          pluginFailed = true;
        }),
      if (_legadoFailed)
        LegadoSourceStore.instance.init().catchError((Object _) {
          legadoFailed = true;
        }),
    ]);
    if (!mounted) return;
    setState(() {
      _pluginFailed = pluginFailed;
      _legadoFailed = legadoFailed;
      _retrying = false;
    });
  }

  Widget _search(BuildContext context, List<String> groups, int count) {
    final palette = HomePalette.of(context);
    final filters = <String, String>{
      'all': '全部书源',
      'recent': '最近使用',
      'builtin': '内置来源',
      'plugin': '内容源插件',
      'legado': '社区书源',
      for (final group in groups) 'group:$group': group,
    };
    return Padding(
      key: _searchKey,
      padding: const EdgeInsets.fromLTRB(20, 0, 8, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            key: const Key('home-source-query'),
            controller: _query,
            onChanged: (_) => setState(() {}),
            textInputAction: TextInputAction.search,
            decoration: InputDecoration(
              hintText: '搜索书源、分组或域名',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: _query.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空书源搜索',
                      onPressed: () => setState(_query.clear),
                      icon: const Icon(Icons.close),
                    ),
            ),
          ),
          Row(
            children: [
              Expanded(
                child: PopupMenuButton<String>(
                  key: const Key('home-source-filter'),
                  tooltip: '按分组筛选书源',
                  initialValue: _filter,
                  onSelected: (value) => setState(() => _filter = value),
                  itemBuilder: (_) => [
                    for (final entry in filters.entries)
                      CheckedPopupMenuItem(
                        value: entry.key,
                        checked: entry.key == _filter,
                        child: Text(entry.value),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Row(
                      children: [
                        Flexible(
                          child: Text(
                            filters[_filter] ?? '全部书源',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: palette.ink),
                          ),
                        ),
                        const Icon(Icons.arrow_drop_down),
                        const SizedBox(width: 4),
                        Text('$count', style: TextStyle(color: palette.muted)),
                      ],
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: '社区书源管理',
                onPressed: () => Navigator.pop(context, 'action:manage'),
                icon: const Icon(Icons.tune),
              ),
              PopupMenuButton<String>(
                tooltip: '书源管理与搜索',
                onSelected: (value) => Navigator.pop(context, value),
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'action:search', child: Text('聚合搜索')),
                  PopupMenuItem(value: 'action:plugins', child: Text('内容源插件')),
                ],
                icon: const Icon(Icons.more_horiz),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final store = LegadoSourceStore.instance;
    final current = widget.builtInSearch
        ? 'fanqie'
        : store.activeSource != null
        ? 'legado:${store.activeSource!.sourceId}'
        : PluginManager.instance.activePlugin != null
        ? 'plugin:${PluginManager.instance.activePlugin!.id}'
        : 'fanqie';
    final options = _options();
    final recentOrder = {
      for (final (index, id) in widget.recent.indexed) id: index,
    };
    final groups = options.expand((option) => option.groups).toSet().toList()
      ..sort();
    final visible = options.where((option) {
      if (!option.matches(_query.text.trim())) return false;
      return switch (_filter) {
        'all' => true,
        'recent' => recentOrder.containsKey(option.id),
        'builtin' || 'plugin' || 'legado' => option.kind == _filter,
        _ => option.groups.contains(_filter.substring(6)),
      };
    }).toList();
    if (_filter == 'recent') {
      visible.sort((a, b) => recentOrder[a.id]!.compareTo(recentOrder[b.id]!));
    }
    final sectioned = _filter == 'all' && _query.text.trim().isEmpty;
    final rows =
        <({String? label, _HomeSourceOption? option, String? action})>[];
    if (_pluginFailed || _legadoFailed) {
      rows.add((label: 'warning', option: null, action: null));
    }
    if (widget.recentFailed) {
      rows.add((label: '最近使用记录暂不可用，仍可选择书源', option: null, action: null));
    }
    rows.add((label: '切换书城来源，搜索范围单独设置。', option: null, action: null));
    if (sectioned) {
      for (final (kind, heading) in const [
        ('builtin', '内置来源'),
        ('plugin', '内容源插件（WASM）'),
        ('legado', '社区书源（Legado JSON）'),
      ]) {
        rows.add((label: heading, option: null, action: null));
        final section = visible.where((option) => option.kind == kind);
        for (final option in section) {
          rows.add((label: null, option: option, action: null));
        }
        if (section.isEmpty && kind == 'plugin') {
          rows.add((
            label: '导入 ZIP 插件',
            option: null,
            action: 'action:plugins',
          ));
        }
        if (section.isEmpty && kind == 'legado') {
          rows.add((label: '导入社区书源', option: null, action: 'action:manage'));
        }
      }
    } else {
      for (final option in visible) {
        rows.add((label: null, option: option, action: null));
      }
      if (visible.isEmpty) {
        rows.add((
          label: _filter == 'recent' ? '暂无最近使用的可用书源' : '没有符合条件的书源',
          option: null,
          action: null,
        ));
      }
    }
    final hidden = store.enabledSources
        .where((source) => !source.isTextSource)
        .length;
    if (hidden > 0 && (_filter == 'all' || _filter == 'legado')) {
      rows.add((
        label: '$hidden 个非文本书源仅供管理和导出，请在「社区书源管理」中查看。',
        option: null,
        action: null,
      ));
    }
    final search = _search(context, groups, visible.length);
    Widget row(BuildContext context, int index) {
      final entry = rows[index];
      if (entry.label == 'warning') {
        final failed = [if (_pluginFailed) '内容源插件', if (_legadoFailed) '社区书源'];
        return Material(
          key: const Key('book-source-init-warning'),
          color: Theme.of(context).colorScheme.errorContainer,
          child: ListTile(
            title: Text('${failed.join('、')}加载失败，内置书源不受影响。'),
            trailing: TextButton(
              key: const Key('book-source-init-retry'),
              onPressed: _retrying ? null : _retry,
              child: const Text('重试'),
            ),
          ),
        );
      }
      final option = entry.option;
      if (option == null) {
        return Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
          child: entry.action == null
              ? Text(
                  entry.label!,
                  style: TextStyle(
                    color: palette.muted,
                    fontSize: 12,
                    height: 1.5,
                  ),
                )
              : TextButton(
                  onPressed: () => Navigator.pop(context, entry.action),
                  child: Text(entry.label!),
                ),
        );
      }
      return ListTile(
        key: ValueKey('home-source-${option.id}'),
        contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 2),
        selected: option.id == current,
        selectedColor: palette.ink,
        selectedTileColor: palette.soft,
        leading: Icon(option.icon),
        title: Text(option.title, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          [
            if (option.showHost && option.host.isNotEmpty) option.host,
            option.description,
          ].join('\n'),
          maxLines: option.kind == 'plugin' || option.host.isNotEmpty ? 3 : 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: option.id == current
            ? Text(
                '当前',
                style: TextStyle(color: palette.accentText, fontSize: 12),
              )
            : null,
        onTap: () => Navigator.pop(context, option.id),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        // HomeSheetFrame has already deducted the header and keyboard insets.
        final compact =
            constraints.maxHeight < MediaQuery.textScalerOf(context).scale(260);
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!compact) search,
            Flexible(
              child: ListView.builder(
                key: const Key('home-source-list'),
                padding: const EdgeInsets.only(bottom: 16),
                shrinkWrap: true,
                itemCount: rows.length + (compact ? 1 : 0),
                itemBuilder: (context, index) => compact && index == 0
                    ? search
                    : row(context, index - (compact ? 1 : 0)),
              ),
            ),
          ],
        );
      },
    );
  }
}
