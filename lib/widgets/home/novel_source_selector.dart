import 'dart:async';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/novel_plugins.dart';
import 'home_design.dart';
import 'home_hero.dart';

class NovelSourceSelector extends StatelessWidget {
  const NovelSourceSelector({
    super.key,
    required this.triggerKey,
    required this.registry,
    required this.plugin,
    required this.palette,
    required this.tooltip,
    required this.onSelected,
    required this.onImport,
    this.emptyLabel = '导入插件',
  });

  final Key triggerKey;
  final NovelPluginRegistry registry;
  final NovelPlugin? plugin;
  final HomePalette palette;
  final String tooltip;
  final ValueChanged<String> onSelected;
  final VoidCallback onImport;
  final String emptyLabel;

  @override
  Widget build(BuildContext context) {
    final selected = plugin;
    final name = selected?.name ?? emptyLabel;
    final style = TextStyle(
      inherit: false,
      color: palette.ink,
      fontSize: 13,
      fontWeight: MediaQuery.boldTextOf(context)
          ? FontWeight.bold
          : FontWeight.w600,
    );
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: 1,
    );
    double measure(String text) {
      painter
        ..text = TextSpan(text: text, style: style)
        ..layout();
      return painter.width;
    }

    final labelWidth = measure(selected == null ? name : '书源');
    final nameWidth = measure(name);
    painter.dispose();
    final animate =
        nameWidth > labelWidth &&
        !palette.eink &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    final label = Text(
      name,
      style: style,
      maxLines: 1,
      softWrap: false,
      overflow: animate ? TextOverflow.clip : TextOverflow.ellipsis,
    );
    final pillRadius = BorderRadius.circular(HomeHero.searchBarRadius);
    final pill = Ink(
      height: HomeHero.searchBarHeight,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: palette.searchBar,
        borderRadius: pillRadius,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: labelWidth,
            child: animate
                ? Semantics(
                    label: name,
                    excludeSemantics: true,
                    child: _ScrollingSourceName(
                      key: ValueKey((name, labelWidth, nameWidth)),
                      nameWidth: nameWidth,
                      distance: nameWidth - labelWidth,
                      child: label,
                    ),
                  )
                : label,
          ),
          const SizedBox(width: 3),
          Icon(
            registry.plugins.isEmpty
                ? LucideIcons.plus
                : LucideIcons.chevron_down,
            size: 15,
            color: palette.ink,
          ),
        ],
      ),
    );
    if (registry.plugins.isEmpty) {
      return HomePressable(
        key: triggerKey,
        onTap: onImport,
        borderRadius: pillRadius,
        child: pill,
      );
    }
    return Material(
      color: Colors.transparent,
      borderRadius: pillRadius,
      clipBehavior: Clip.antiAlias,
      child: PopupMenuButton<String>(
        key: triggerKey,
        tooltip: nameWidth > labelWidth ? '$tooltip · $name' : tooltip,
        borderRadius: pillRadius,
        position: PopupMenuPosition.under,
        offset: const Offset(0, 6),
        constraints: const BoxConstraints(minWidth: 160, maxWidth: 216),
        menuPadding: const EdgeInsets.symmetric(vertical: 4),
        clipBehavior: Clip.antiAlias,
        color: palette.surface,
        onSelected: (id) {
          if (id.isEmpty) {
            onImport();
          } else {
            onSelected(id);
          }
        },
        itemBuilder: (_) => [
          for (final candidate in registry.plugins)
            PopupMenuItem<String>(
              value: candidate.id,
              child: Semantics(
                selected: selected?.id == candidate.id,
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        candidate.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (selected?.id == candidate.id)
                      Icon(LucideIcons.check, size: 16, color: palette.ink)
                    else
                      const SizedBox(width: 16),
                  ],
                ),
              ),
            ),
          if (selected == null)
            PopupMenuItem<String>(value: '', child: Text(emptyLabel)),
          for (final candidate in registry.legacyPlugins)
            PopupMenuItem<String>(
              enabled: false,
              child: Text(
                '${candidate.name} · 待更新',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
        child: pill,
      ),
    );
  }
}

class _ScrollingSourceName extends StatefulWidget {
  const _ScrollingSourceName({
    super.key,
    required this.nameWidth,
    required this.distance,
    required this.child,
  });

  final double nameWidth;
  final double distance;
  final Widget child;

  @override
  State<_ScrollingSourceName> createState() => _ScrollingSourceNameState();
}

class _ScrollingSourceNameState extends State<_ScrollingSourceName> {
  Timer? _pause;
  bool _showEnd = false;

  @override
  void initState() {
    super.initState();
    _waitAtEdge();
  }

  void _waitAtEdge() {
    _pause = Timer(const Duration(seconds: 1), () {
      setState(() => _showEnd = !_showEnd);
    });
  }

  @override
  void dispose() {
    _pause?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        AnimatedPositionedDirectional(
          duration: Duration(milliseconds: (widget.distance * 30).ceil()),
          onEnd: _waitAtEdge,
          start: _showEnd ? -widget.distance : 0,
          width: widget.nameWidth,
          top: 0,
          bottom: 0,
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: widget.child,
          ),
        ),
      ],
    );
  }
}
