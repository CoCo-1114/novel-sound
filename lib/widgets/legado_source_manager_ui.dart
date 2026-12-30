import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../services/app_style_tokens.dart';
import 'app_ui/app_ui_scope.dart';
import 'home/home_design.dart';
import 'settings/settings_widgets.dart';
import 'theme_backdrop.dart';

class LegadoSourceManagerBackdrop extends StatelessWidget {
  const LegadoSourceManagerBackdrop({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) =>
      MediaQuery.highContrastOf(context) ? child : ThemeBackdrop(child: child);
}

/// Manager rows and notices use the selected presentation's own geometry.
/// Keeping rows separate preserves lazy building for large source catalogues.
class LegadoSourceManagerSurface extends StatelessWidget {
  const LegadoSourceManagerSurface({
    super.key,
    required this.child,
    this.selected = false,
    this.index,
    this.length,
  });

  final Widget child;
  final bool selected;
  final int? index;
  final int? length;

  static AppStyleTokens tokensOf(BuildContext context) =>
      HomePalette.of(context).custom == null
      ? AppUiScope.presentationOf(context).tokens
      : AppStyleTokens.of(context);

  static bool expressiveOf(BuildContext context) =>
      AppUiScope.isExpressive(context) &&
      HomePalette.of(context).custom == null &&
      !HomePalette.of(context).eink &&
      !MediaQuery.highContrastOf(context);

  static double gapOf(BuildContext context) => expressiveOf(context)
      ? SettingsGroupCard.gap
      : tokensOf(context).entryGap;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final expressive = expressiveOf(context);
    final monochrome = palette.eink || MediaQuery.highContrastOf(context);
    final tokens = tokensOf(context);
    final grouped = expressive && index != null && length != null;
    final radius = grouped
        ? BorderRadius.vertical(
            top: Radius.circular(
              index == 0
                  ? SettingsGroupCard.outerRadius
                  : SettingsGroupCard.innerRadius,
            ),
            bottom: Radius.circular(
              index == length! - 1
                  ? SettingsGroupCard.outerRadius
                  : SettingsGroupCard.innerRadius,
            ),
          )
        : BorderRadius.circular(tokens.panelRadius);
    final surface = expressive
        ? settingsGroupSurface(context, palette)
        : palette.surface;
    final color = selected && !monochrome
        ? Color.alphaBlend(palette.accentFill.withValues(alpha: .10), surface)
        : surface;
    final flat =
        (expressive || palette.useMinimalLayout(context)) &&
        !monochrome &&
        !selected;
    final customized =
        ThemeContainerSurface.activeSpecOf(
          context,
          'panel',
          enabled: !monochrome,
        ) !=
        null;
    return ThemeContainerSurface(
      slot: 'panel',
      enabled: !monochrome,
      borderRadius: radius,
      surfaceColor: color,
      child: Material(
        color: customized ? Colors.transparent : color,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: flat
              ? BorderSide.none
              : BorderSide(
                  color: selected
                      ? (monochrome ? palette.ink : palette.accentText)
                      : palette.line,
                  width: selected ? 1.5 : (monochrome ? 1 : .6),
                ),
        ),
        child: child,
      ),
    );
  }
}

/// Explicit symbols and labels keep outcomes distinct with red seed colours,
/// monochrome displays and theme packages that share the same accent.
class LegadoSourceCheckStatus extends StatelessWidget {
  const LegadoSourceCheckStatus({
    super.key,
    required this.label,
    this.result,
    this.running = false,
  });

  final String label;
  final LegadoSourceCheckResult? result;
  final bool running;

  IconData get _icon {
    if (running) return Icons.pending_outlined;
    final value = result;
    if (value == null) return Icons.info_outline;
    if (value.searchMissed) return Icons.search_off_outlined;
    if (value.ok) return Icons.check_circle_outline;
    return switch (value.issue) {
      LegadoCheckIssue.rule => Icons.error_outline,
      LegadoCheckIssue.network => Icons.cloud_off_outlined,
      LegadoCheckIssue.verification => Icons.lock_outline,
      LegadoCheckIssue.cancelled => Icons.stop_circle_outlined,
      _ => Icons.info_outline,
    };
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final theme = Theme.of(context);
    final expressive = LegadoSourceManagerSurface.expressiveOf(context);
    final monochrome = palette.eink || MediaQuery.highContrastOf(context);
    final failed = result?.failed == true;
    final useError = failed && !monochrome && palette.custom == null;
    final ink = useError
        ? (expressive
              ? theme.colorScheme.onErrorContainer
              : theme.colorScheme.error)
        : palette.ink;
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Container(
          padding: expressive
              ? const EdgeInsets.symmetric(horizontal: 8, vertical: 5)
              : EdgeInsets.zero,
          decoration: expressive
              ? BoxDecoration(
                  color: useError
                      ? theme.colorScheme.errorContainer
                      : palette.soft,
                  borderRadius: BorderRadius.circular(8),
                )
              : null,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(_icon, size: 16, color: ink),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  label,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(color: ink),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Keep the full-row hit target and expose a single toggle to screen readers.
class LegadoSwitchRow extends StatelessWidget {
  const LegadoSwitchRow({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final toggle = onChanged == null ? null : () => onChanged!(!value);
    return Semantics(
      container: true,
      excludeSemantics: true,
      label: title,
      hint: subtitle,
      toggled: value,
      enabled: onChanged != null,
      onTap: toggle,
      child: SettingsRow(
        title: title,
        subtitle: subtitle,
        enabled: onChanged != null,
        showChevron: false,
        onTap: toggle,
        trailing: ExcludeFocus(
          child: SettingsSwitch(
            semanticLabel: title,
            value: value,
            onChanged: onChanged,
          ),
        ),
      ),
    );
  }
}
