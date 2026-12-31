// Mobile settings use the same restrained shell in both presentations.
// Windows retains its embedded archive/classic layout and all actions share
// the existing handlers.
import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../services/android_update_check.dart';
import '../services/app_build_info.dart';
import '../services/desktop_platform.dart'
    show isAndroidPlatform, isWindowsDesktop;
import '../services/windows_portable_update.dart';
import '../services/windows_update_check.dart';
import '../widgets/settings/android_update_settings.dart';
import '../widgets/external_url.dart';
import '../widgets/windows_portable_update_dialog.dart';
import '../widgets/app_ui/app_ui_scope.dart';
import '../widgets/home/home_design.dart';
import '../widgets/settings/classic_settings_icons.dart';
import '../widgets/settings/settings_adaptive.dart';
import '../widgets/settings/settings_archive_page.dart';
import '../widgets/settings/settings_presentation.dart';
import '../widgets/settings/settings_widgets.dart';
import '../widgets/wenku/wenku_ui.dart';

/// About and updates share their actions across settings presentations.
class AboutPage extends StatelessWidget {
  const AboutPage({
    super.key,
    this.windowsUpdate = const WindowsUpdateCheck(),
    this.androidUpdate,
  });

  final AndroidUpdateCheck? androidUpdate;

  final WindowsUpdateCheck windowsUpdate;

  static const versionText = AppBuildInfo.version;

  static const _sponsorUrl = 'https://afdian.com/a/ch6vip';

  /// Bundled WeChat reward code (赞赏码), shown large in a dialog from the
  /// support card. Copied from .github/wechat.png, the same image the repo's
  /// FUNDING.yml points at.
  static const _wechatRewardAsset = 'assets/images/wechat_reward.png';

  /// Keep the decode limit in sync with LOGO_SIZE in generate_app_icons.py.
  static const _logoPixelWidth = 384;

  @override
  Widget build(BuildContext context) {
    if (isAndroidPlatform) {
      return AndroidUpdateSettings(
        check: androidUpdate,
        builder: (context, updates, more) =>
            _page(context, updates: updates, more: more),
      );
    }
    return _page(context);
  }

  Widget _page(BuildContext context, {Widget? updates, Widget? more}) {
    final theme = Theme.of(context);
    final palette = HomePalette.of(context);
    final scheme = theme.colorScheme;
    final classic = AppUiScope.isClassic(context);
    final mobile = !isWindowsDesktop;

    final content = ListView(
      key: const ValueKey('about-scroll'),
      padding: mobile
          ? EdgeInsets.fromLTRB(
              16 + MediaQuery.paddingOf(context).left,
              8,
              16 + MediaQuery.paddingOf(context).right,
              24 + MediaQuery.paddingOf(context).bottom,
            )
          : featurePadding(context),
      children: [
        if (mobile) ...[
          const SettingsGroupLabel(title: '应用', first: true),
          SettingsGroupCard(
            children: [
              Semantics(
                label: '复制当前版本',
                child: SettingsRow(
                  leading: const _AboutLogo(size: 36),
                  title: '什锦铺',
                  subtitle: '版本 ${AppBuildInfo.label}',
                  showChevron: false,
                  onTap: () => _copyVersion(context),
                ),
              ),
              ..._projectRows(context),
            ],
          ),
          const SettingsGroupLabel(title: '更新', first: false),
          updates ?? SettingsGroupCard(children: [_ReleaseRow(windowsUpdate)]),
          const SettingsGroupLabel(title: '支持作者', first: false),
          SettingsGroupCard(
            children: [
              _InfoRow(
                icon: LucideIcons.heart,
                title: '前往爱发电',
                onTap: () => launchExternalUrl(context, _sponsorUrl),
              ),
              _InfoRow(
                icon: LucideIcons.qr_code,
                title: '微信赞赏',
                onTap: () => _showWechatReward(context),
              ),
            ],
          ),
          const SizedBox(height: 20),
          Text(
            '所有签名与解密都在你的手机本地完成。',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: palette.muted, height: 1.6),
          ),
        ] else ...[
          const _AboutLogo(),
          const SizedBox(height: 12),
          const _AboutHeading(),
          const SizedBox(height: 16),
          Text(
            '什锦铺把小说、短剧、漫剧、漫画和听书聚到一起。'
            '所有签名与解密都在你的手机本地完成，不依赖第三方服务。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              height: 1.7,
            ),
          ),
          const SizedBox(height: 12),
          if (!classic) ...[
            const SizedBox(height: 12),
            const SettingsSection(title: '应用信息', code: 'FQAPP / ABOUT'),
            const SizedBox(height: 14),
          ],
          _desktopInfo(context, classic),
          const SizedBox(height: 20),
          const _SupportCard(),
        ],
        SizedBox(height: mobile ? 6 : 24),
        Center(
          child: Text(
            mobile ? '仅限个人学习研究使用，请遵守相关法律法规' : '仅限个人学习研究使用\n请遵守相关法律法规',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: palette.muted, height: 1.5),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
    if (mobile) {
      final page = SettingsPresentation(
        spliced: true,
        child: SettingsScaffold(
          title: '关于',
          actions: more == null ? null : [more],
          showBack: Navigator.of(context).canPop(),
          body: content,
        ),
      );
      return classic ? page : WenkuScope(entrance: false, child: page);
    }
    return SettingsArchivePage(
      title: '关于',
      code: 'SYSTEM / ABOUT',
      child: content,
    );
  }

  Widget _desktopInfo(BuildContext context, bool classic) {
    final rows = [
      const _VersionRow(),
      _ReleaseRow(windowsUpdate),
      ..._projectRows(context),
    ];
    if (classic) return SettingsGroupCard(children: rows);
    return ContentPanel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    );
  }

  /// 版本行点按：把版本号写进剪贴板，并用 SnackBar 明示已复制。
  static void _copyVersion(BuildContext context) {
    unawaited(Clipboard.setData(ClipboardData(text: AppBuildInfo.label)));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已复制版本号')));
  }

  /// 微信赞赏码弹窗：大图 + 一句扫码提示，点遮罩或「关闭」退出。
  static Future<void> _showWechatReward(BuildContext context) {
    final palette = HomePalette.of(context);
    return showDialog<void>(
      context: context,
      builder: (context) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.asset(
                  _wechatRewardAsset,
                  width: 240,
                  height: 240,
                  fit: BoxFit.contain,
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '微信扫一扫，赞赏作者',
                style: TextStyle(fontSize: 14, color: palette.muted),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('关闭'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _VersionRow extends StatelessWidget {
  const _VersionRow();

  /// Fixed chrome around the version row: card gutters, the 38dp icon tile (or
  /// the 21dp archive glyph), the gaps and the trailing copy glyph/chevron.
  static const _classicChrome = 16 + 16 + 38 + 12 + 12 + 6 + 15;
  static const _archiveChrome = 16 + 16 + 21 + 12 + 8 + 8 + 14 + 6 + 15;

  static double _textWidth(BuildContext context, String text, TextStyle style) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  @override
  Widget build(BuildContext context) {
    final classic = AppUiScope.isClassic(context);
    final scheme = Theme.of(context).colorScheme;
    final palette = HomePalette.of(context);
    final versionStyle = const TextStyle(fontSize: 13);
    final titleStyle = const TextStyle(
      fontSize: 15,
      fontWeight: FontWeight.w600,
    );
    final muted = classic ? palette.muted : scheme.onSurfaceVariant;
    return LayoutBuilder(
      builder: (context, constraints) {
        // Keep the version inline while it and the row title fit; otherwise
        // move it to the subtitle so 320dp / 2× text cannot overflow the row
        // (the trailing row has natural width and cannot shrink).
        final chrome = classic ? _classicChrome : _archiveChrome;
        final needed =
            chrome +
            _textWidth(context, '当前版本', titleStyle) +
            _textWidth(context, AppBuildInfo.label, versionStyle);
        final inline = constraints.maxWidth >= needed;
        final copyIcon = Icon(
          LucideIcons.copy,
          size: 15,
          color: classic ? palette.muted : scheme.onSurfaceVariant,
        );
        return _InfoRow(
          icon: LucideIcons.badge_check,
          title: '当前版本',
          subtitle: inline ? null : AppBuildInfo.label,
          trailing: inline
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      AppBuildInfo.label,
                      style: TextStyle(fontSize: 13, color: muted),
                    ),
                    const SizedBox(width: 6),
                    copyIcon,
                  ],
                )
              : copyIcon,
          onTap: () => AboutPage._copyVersion(context),
        );
      },
    );
  }
}

class _ReleaseRow extends StatelessWidget {
  const _ReleaseRow(this.windowsUpdate);
  final WindowsUpdateCheck windowsUpdate;

  @override
  Widget build(BuildContext context) {
    var updateLabel = '前往 GitHub 发布页查看新版本';
    if (isWindowsDesktop && windowsUpdate.supported) {
      updateLabel =
          '检查 Windows ${AppBuildInfo.channelLabelFor(windowsUpdate.channel)}更新';
    }
    return _InfoRow(
      icon: LucideIcons.square_arrow_out_up_right,
      title: '检查更新',
      subtitle: updateLabel,
      onTap: () async {
        if (isWindowsDesktop) {
          await _checkWindowsUpdate(context, windowsUpdate);
          return;
        }
        await launchExternalUrl(
          context,
          'https://github.com/ch6vip/novel-sound/releases',
        );
      },
    );
  }
}

List<Widget> _projectRows(BuildContext context) => [
  _InfoRow(
    icon: isWindowsDesktop ? LucideIcons.scale : Icons.file_open_outlined,
    title: '开源许可',
    subtitle: isWindowsDesktop ? 'GPL-3.0 与第三方组件许可' : null,
    onTap: () => showLicensePage(
      context: context,
      applicationName: '什锦铺',
      applicationVersion: AboutPage.versionText,
      applicationLegalese:
          '什锦铺基于 GPL-3.0 协议开源，第三方组件遵循其各自的许可协议。'
          'Wenku8 Flutter 界面来源与许可文本见 assets/licenses/wenku8。',
    ),
  ),
  _InfoRow(
    icon: isWindowsDesktop ? LucideIcons.code_xml : Icons.link_rounded,
    title: isWindowsDesktop ? '源代码' : '项目主页',
    subtitle: isWindowsDesktop ? 'github.com/ch6vip/novel-sound' : null,
    onTap: () =>
        launchExternalUrl(context, 'https://github.com/ch6vip/novel-sound'),
  ),
  _InfoRow(
    icon: isWindowsDesktop
        ? LucideIcons.message_square
        : Icons.chat_bubble_outline_rounded,
    title: '问题反馈',
    subtitle: isWindowsDesktop ? '前往 GitHub Issues 提交' : null,
    onTap: () => launchExternalUrl(
      context,
      'https://github.com/ch6vip/novel-sound/issues',
    ),
  ),
];

/// Information row: leading icon, title/subtitle and an optional trailing
/// value. The whole row is the tap target.
///
/// Windows keeps the classic icon tiles or the Wenku8 archive row.
class _InfoRow extends StatelessWidget {
  const _InfoRow({
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final classic = AppUiScope.isClassic(context);
    if (classic || !isWindowsDesktop) {
      return SettingsRow(
        icon: isWindowsDesktop ? classicSettingsIcon(title, icon) : icon,
        iconTile: classic,
        title: title,
        subtitle: subtitle,
        trailing: trailing,
        onTap: onTap,
      );
    }
    final scheme = Theme.of(context).colorScheme;
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          ArchiveIcon(icon, size: 21),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AppText(
                  title,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 5),
                  AppText(
                    subtitle!,
                    style: TextStyle(
                      fontSize: 12,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          if (onTap != null) ...[
            const SizedBox(width: 8),
            const ArchiveIcon(CupertinoIcons.chevron_right, size: 14),
          ],
        ],
      ),
    );
    if (onTap == null) return content;
    return Semantics(
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: content,
      ),
    );
  }
}

/// 头部 logo：全幅图片，圆角与投影跟随图版的 15% 板式圆角。
class _AboutLogo extends StatelessWidget {
  const _AboutLogo({this.size = 80});
  final double size;

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final radius = BorderRadius.circular(size * .15);
    return Center(
      child: Container(
        key: const ValueKey('about-logo-plate'),
        decoration: BoxDecoration(
          borderRadius: radius,
          // 墨水屏没有彩色投影可投；留一圈阴影只会糊成一团黑。
          boxShadow: !isWindowsDesktop || palette.eink
              ? null
              : [
                  BoxShadow(
                    color: palette.accentText.withValues(alpha: 0.20),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
        ),
        child: ClipRRect(
          borderRadius: radius,
          child: Image.asset(
            'assets/images/app_logo.webp',
            width: size,
            height: size,
            // Decode at the physical display size, capped at the source width.
            cacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                .round()
                .clamp(size.toInt(), AboutPage._logoPixelWidth),
            fit: BoxFit.contain,
            excludeFromSemantics: true,
          ),
        ),
      ),
    );
  }
}

/// 头部应用名与一行定位副标题。
class _AboutHeading extends StatelessWidget {
  const _AboutHeading();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      children: [
        AppText(
          '什锦铺',
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 22,
            height: 1.25,
            fontWeight: FontWeight.bold,
            letterSpacing: -0.3,
            color: scheme.onSurface,
          ),
        ),
        if (isWindowsDesktop) ...[
          const SizedBox(height: 6),
          AppText(
            '小说 / 短剧 / 漫剧 / 漫画 / 听书聚合客户端',
            textAlign: TextAlign.center,
            style: TextStyle(color: scheme.onSurfaceVariant, fontSize: 13),
          ),
        ],
      ],
    );
  }
}

Future<void> _checkWindowsUpdate(
  BuildContext context,
  WindowsUpdateCheck update,
) async {
  final portable = WindowsPortableUpdate.enabled && update.supported
      ? WindowsPortableUpdate()
      : null;
  final openPage = await showDialog<bool>(
    context: context,
    barrierDismissible: portable == null,
    builder: (_) => WindowsUpdateDialog(check: update, portable: portable),
  );
  if (openPage == true && context.mounted) {
    await launchExternalUrl(context, update.releasePage);
  }
}

class _SupportCard extends StatelessWidget {
  const _SupportCard();

  @override
  Widget build(BuildContext context) {
    final p = HomePalette.of(context);
    final brand = p.eink ? p.ink : const Color(0xFF946CE6);
    return Material(
      color: brand.withValues(alpha: p.eink ? .06 : (p.dark ? .20 : .10)),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SettingsGroupCard.radius),
        side: BorderSide(color: brand.withValues(alpha: .35), width: .6),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SupportHeader(
              brand: brand,
              onBrand: p.eink ? p.canvas : Colors.white,
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: () =>
                  launchExternalUrl(context, AboutPage._sponsorUrl),
              icon: const Icon(LucideIcons.heart, size: 18),
              label: const Text('前往爱发电'),
              style: FilledButton.styleFrom(
                backgroundColor: brand,
                foregroundColor: p.eink ? p.canvas : Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: () => AboutPage._showWechatReward(context),
              icon: const Icon(LucideIcons.qr_code, size: 18),
              label: const Text('微信赞赏'),
              style: OutlinedButton.styleFrom(
                foregroundColor: brand,
                side: BorderSide(color: brand.withValues(alpha: .55)),
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 支持卡头部：品牌色图标块 + 标题与一句说明。
class _SupportHeader extends StatelessWidget {
  final Color brand;
  final Color onBrand;

  const _SupportHeader({required this.brand, required this.onBrand});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: brand,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(LucideIcons.hand_heart, size: 20, color: onBrand),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '支持作者',
                style: TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 15,
                  color: scheme.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                '如果这个项目对你有帮助，欢迎在爱发电支持我',
                style: TextStyle(
                  fontSize: 12.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
