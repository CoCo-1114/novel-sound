import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/search_scope.dart';
import '../home/home_design.dart';

/// The single source picker in the search field. Its scope is independent of
/// the home page's active source, including when opened via a desktop shortcut.
class SearchScopePrefix extends StatelessWidget {
  const SearchScopePrefix({
    super.key,
    required this.scope,
    required this.onTap,
  });
  final SearchScope scope;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final compact =
        MediaQuery.sizeOf(context).width < 380 ||
        MediaQuery.textScalerOf(context).scale(14) > 18;
    final label = scope.kind == SearchScopeKind.all && compact
        ? '聚合'
        : scope.displayLabel;
    return Semantics(
      label: '当前搜索范围：${scope.displayLabel}，选择搜索范围',
      button: true,
      onTap: onTap,
      excludeSemantics: true,
      child: Tooltip(
        message: '选择搜索范围',
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            key: const Key('search-source-menu'),
            borderRadius: BorderRadius.circular(22),
            onTap: onTap,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: compact ? 82 : 116,
                minHeight: 44,
              ),
              child: Padding(
                padding: EdgeInsetsDirectional.only(
                  start: compact ? 8 : 12,
                  end: 6,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: palette.ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(
                      LucideIcons.chevron_down,
                      size: 14,
                      color: palette.muted,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
