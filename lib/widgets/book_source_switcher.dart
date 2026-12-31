import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../pages/search_page.dart';
import '../models/search_scope.dart';
import '../pages/legado_source_manager_page.dart';
import '../pages/plugin_manager_page.dart';
import '../services/legado_source_store.dart';
import '../services/home_source_preferences.dart';
import '../services/plugin_manager.dart';
import 'home/home_design.dart';
import 'home/home_hero.dart';
import 'home/home_sheet.dart';

part 'home_source_picker.dart';

/// Compact first-class book source switcher for the home and search bars.
class BookSourceSwitcherChip extends StatelessWidget {
  const BookSourceSwitcherChip({
    super.key,
    this.embedded = false,
    this.inline = false,
    this.onChanged,
    this.searchQuery,
    this.builtInSearch = false,
  });

  final bool embedded;

  /// When true, renders borderless inside a parent search bar container
  /// instead of drawing its own bordered capsule.
  final bool inline;

  /// Called after a different book source is selected.
  final VoidCallback? onChanged;

  /// The built-in search route can be opened from aggregate results without
  /// changing the source selected on the home page.
  final bool builtInSearch;
  final String Function()? searchQuery;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([
        PluginManager.instance,
        LegadoSourceStore.instance,
      ]),
      builder: (context, _) {
        final activeLegado = builtInSearch
            ? null
            : LegadoSourceStore.instance.activeSource;
        final activePlugin = builtInSearch
            ? null
            : PluginManager.instance.activePlugin;
        final palette = HomePalette.of(context);
        final minimal = palette.isMinimal;
        final usesDefaultSource = activeLegado == null && activePlugin == null;
        final compactEmbedded = embedded && usesDefaultSource;
        final height = embedded
            ? HomeHero.searchBarHeight
            : minimal
            ? 44.0
            : 40.0;
        final radius = embedded
            ? HomeHero.searchBarRadius
            : minimal
            ? 16.0
            : 20.0;
        final border = inline
            ? null
            : embedded || minimal
            ? Border.all(color: palette.line, width: embedded ? 0.8 : 0.6)
            : null;

        final isLegado = activeLegado != null;
        final isPlugin = !isLegado && activePlugin != null;
        final label =
            activeLegado?.bookSourceName ?? activePlugin?.name ?? '默认书源';
        final icon = isLegado
            ? LucideIcons.code_xml
            : (isPlugin
                  ? (activePlugin.isOfficial
                        ? LucideIcons.badge_check
                        : LucideIcons.layers)
                  : LucideIcons.book_open);

        void openSwitcher() {
          showBookSourceSwitcherSheet(
            context,
            onSourceChanged: onChanged,
            searchQuery: searchQuery?.call() ?? '',
            builtInSearch: builtInSearch,
          );
        }

        return Semantics(
          button: true,
          label: '当前书源：$label，切换书源',
          onTap: openSwitcher,
          excludeSemantics: true,
          child: GestureDetector(
            key: const Key('home_source_switcher_button'),
            behavior: HitTestBehavior.opaque,
            onTap: openSwitcher,
            child: Container(
              width: compactEmbedded ? height : null,
              height: inline ? double.infinity : height,
              padding: compactEmbedded
                  ? EdgeInsets.zero
                  : inline
                  ? const EdgeInsetsDirectional.only(start: 10, end: 8)
                  : EdgeInsets.symmetric(
                      horizontal: embedded
                          ? 8
                          : minimal
                          ? 12
                          : 10,
                    ),
              decoration: inline
                  ? null
                  : BoxDecoration(
                      color: palette.searchBar,
                      borderRadius: BorderRadius.circular(radius),
                      border: border,
                    ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: compactEmbedded
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  Icon(
                    icon,
                    size: embedded || minimal ? 16 : 15,
                    color: embedded
                        ? palette.ink
                        : minimal
                        ? palette.muted
                        : palette.ink,
                  ),
                  SizedBox(
                    width: compactEmbedded
                        ? 2
                        : embedded
                        ? 4
                        : 5,
                  ),
                  if (!compactEmbedded)
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: embedded || minimal
                              ? FontWeight.w500
                              : null,
                          color: palette.ink,
                        ),
                      ),
                    ),
                  if (embedded) ...[
                    const SizedBox(width: 3),
                    Icon(
                      LucideIcons.chevron_down,
                      size: 11,
                      color: palette.muted,
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

Future<void> showBookSourceSwitcherSheet(
  BuildContext context, {
  VoidCallback? onSourceChanged,
  String searchQuery = '',
  bool builtInSearch = false,
}) async {
  final route = ModalRoute.of(context);
  var pluginInitFailed = false;
  var legadoInitFailed = false;
  var recentFailed = false;
  var recent = <String>[];
  await Future.wait([
    PluginManager.instance.init().catchError((Object _) {
      pluginInitFailed = true;
    }),
    LegadoSourceStore.instance.init().catchError((Object _) {
      legadoInitFailed = true;
    }),
    HomeSourcePreferences.recent()
        .then<void>((value) {
          recent = value;
        })
        .catchError((Object _) {
          recentFailed = true;
          recent = <String>[];
        }),
  ]);
  if (!context.mounted || route?.isCurrent == false) return;
  final choice = await showHomeSheet<String>(
    context: context,
    title: '切换书源',
    closeTooltip: '关闭书源切换',
    maxHeightFactor: .88,
    body: _HomeSourcePicker(
      recent: recent,
      builtInSearch: builtInSearch,
      pluginInitFailed: pluginInitFailed,
      legadoInitFailed: legadoInitFailed,
      recentFailed: recentFailed,
    ),
  );
  if (choice == null || !context.mounted || route?.isCurrent == false) return;
  if (choice.startsWith('action:')) {
    final Widget page = switch (choice) {
      'action:search' => SearchPage(
        initialScope: const SearchScope.all(),
        initialQuery: searchQuery,
      ),
      'action:plugins' => const PluginManagerPage(),
      _ => const LegadoSourceManagerPage(),
    };
    await Navigator.push(
      context,
      MaterialPageRoute<void>(builder: (_) => page),
    );
    return;
  }
  final store = LegadoSourceStore.instance;
  final plugins = PluginManager.instance;
  final activeLegado = builtInSearch ? null : store.activeSource;
  final activePlugin = builtInSearch ? null : plugins.activePlugin;
  var changed = false;
  try {
    if (choice == 'fanqie') {
      if (builtInSearch) return;
      changed = activeLegado != null || activePlugin != null;
      await plugins.setActiveSource(null);
      await store.setActiveSource(null);
    } else if (choice.startsWith('legado:')) {
      final id = choice.substring(7);
      final source = store.findByUrl(id);
      if (source == null || !source.enabled || !source.isTextSource) {
        throw const FormatException('书源已更新或停用，请重新选择');
      }
      changed = activePlugin != null || activeLegado?.sourceId != id;
      await store.setActiveSource(id);
      await plugins.setActiveSource(null);
    } else if (choice.startsWith('plugin:')) {
      final id = choice.substring(7);
      final plugin = plugins.plugins.where((p) => p.id == id).firstOrNull;
      if (plugin == null ||
          !plugin.enabled ||
          plugin.isRevoked ||
          plugins.isPluginCorrupted(plugin)) {
        throw const FormatException('插件已更新或停用，请重新选择');
      }
      changed = activeLegado != null || activePlugin?.id != id;
      await plugins.setActiveSource(id);
      await store.setActiveSource(null);
    } else {
      return;
    }
  } catch (error) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            error is FormatException ? error.message : '未能切换书源，请重试',
          ),
        ),
      );
    }
    return;
  }
  try {
    await HomeSourcePreferences.remember(choice);
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('书源已切换，最近使用记录未保存')));
    }
  }
  if (changed && context.mounted) {
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => onSourceChanged?.call(),
    );
  }
}
