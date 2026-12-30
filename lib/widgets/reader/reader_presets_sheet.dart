import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/reader_background_textures.dart';
import 'reader_custom_background.dart';
import '../../services/reader_preferences.dart';
import '../../services/reader_style_store.dart';
import '../system_insets_scope.dart';
import 'reader_theme.dart';

Future<void> showReaderPresetsSheet(
  BuildContext context, {
  required String bookId,
  required ReaderPreferences preferences,
  required ValueChanged<ReaderPreferences> onChanged,
  Future<void> Function()? beforeChange,
}) async {
  final store = ReaderStyleStore.instance;
  await store.load();
  if (!context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => RawSystemInsets(
      child: ReaderPresetStrip(
        management: true,
        beforeChange: beforeChange,
        bookId: bookId,
        preferences: preferences,
        onChanged: onChanged,
      ),
    ),
  );
}

class ReaderPresetStrip extends StatefulWidget {
  const ReaderPresetStrip({
    super.key,
    this.management = false,
    this.beforeChange,
    required this.bookId,
    required this.preferences,
    required this.onChanged,
  });
  final bool management;
  final Future<void> Function()? beforeChange;
  final String bookId;
  final ReaderPreferences preferences;
  final ValueChanged<ReaderPreferences> onChanged;
  @override
  State<ReaderPresetStrip> createState() => _ReaderPresetStripState();
}

class _ReaderPresetStripState extends State<ReaderPresetStrip> {
  final store = ReaderStyleStore.instance;
  late ReaderPreferences current = widget.preferences;
  bool busy = false;
  String? error;
  bool get independent => store.isIndependent(widget.bookId);
  final scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    store.load().then((_) {
      if (mounted) {
        setState(() {});
        reveal();
      }
    });
  }

  @override
  void didUpdateWidget(covariant ReaderPresetStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.preferences != oldWidget.preferences) {
      current = widget.preferences;
    }
  }

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  void reveal() {
    if (widget.management) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scroll.hasClients) return;
      final index = store.presets.indexWhere(
        (p) => p.id == store.readStyleSelect,
      );
      if (index < 0 || independent) return;
      final position = scroll.position;
      final left = index * tileStride;
      final right = left + tileStride - 10;
      if (left < position.pixels ||
          right > position.pixels + position.viewportDimension) {
        scroll.jumpTo(
          (left - (position.viewportDimension - tileStride) / 2).clamp(
            0.0,
            position.maxScrollExtent,
          ),
        );
      }
    });
  }

  double tileStride = 76;
  Future<void> run(Future<void> Function() action) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await widget.beforeChange?.call();
      if (!mounted) return;
      await action();
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) {
        setState(() => busy = false);
        reveal();
      }
    }
  }

  Future<String?> name(String title, [String initial = '']) async {
    var input = initial;
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          onChanged: (s) => input = s,
          initialValue: initial,
          autofocus: true,
          decoration: const InputDecoration(labelText: '名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, input.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );

    return result == null || result.isEmpty ? null : result;
  }

  Future<void> apply() async {
    current = await store.resolve(widget.bookId, current);
    if (mounted) widget.onChanged(current);
  }

  Future<void> export(String? id) async {
    final text = store.exportJson(id: id);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('导出排版预设'),
        content: SizedBox(
          width: 520,
          height: 300,
          child: SingleChildScrollView(child: SelectableText(text)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (context.mounted) Navigator.pop(context);
            },
            child: const Text('复制 JSON'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> import() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '排版 JSON',
          extensions: ['json'],
          mimeTypes: ['application/json'],
          uniformTypeIdentifiers: ['public.json', 'public.plain-text'],
        ),
      ],
    );
    if (file != null) {
      await store.importJson(await file.readAsString());
    }
  }

  void changed(ReaderPreferences next) {
    current = next;
    if (mounted) widget.onChanged(next);
  }

  Future<void> choose(ReaderStylePreset p) => run(() async {
    final local = independent;
    final next = await store.select(
      p.id,
      bookId: widget.bookId,
      current: current,
    );
    changed(next);
    if (mounted && local) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(
          content: Text('已将「${p.name}」应用到本书'),
          duration: const Duration(seconds: 1),
        ),
      );
    }
  });

  Future<void> create([ReaderStylePreset? original]) => run(() async {
    // beforeChange can replace the saved preset while flushing pending edits.
    final source = original == null
        ? null
        : store.presets.firstWhere((p) => p.id == original.id);
    final label = await name(
      source == null ? '新建预设' : '复制预设',
      source == null ? '' : '${source.name} 副本',
    );
    if (label == null || !mounted) return;
    await store.create(
      label,
      source?.preferences ?? current,
      activate: !independent,
    );
    if (!independent) await apply();
  });

  Future<bool> confirm(String title, String body, String verb) async =>
      await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(verb),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> actions(ReaderStylePreset p) async {
    if (busy) return;
    final action = await showModalBottomSheet<String>(
      context: context,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(p.name, style: Theme.of(ctx).textTheme.titleMedium),
            ),
            for (final (icon, label) in [
              (LucideIcons.pencil, '应用并编辑'),
              (LucideIcons.square_pen, '重命名'),
              (LucideIcons.copy, '复制'),
              (LucideIcons.file_down, '导出'),
              (LucideIcons.rotate_ccw, '恢复此预设默认'),
              if (store.presets.length > 1) (LucideIcons.trash, '删除'),
            ])
              ListTile(
                leading: Icon(icon, size: 20),
                title: Text(label),
                onTap: () => Navigator.pop(ctx, label),
              ),
          ],
        ),
      ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case '应用并编辑':
        await choose(p);
        if (mounted && widget.management && error == null) {
          Navigator.pop(context);
        }
      case '重命名':
        await run(() async {
          final label = await name('重命名', p.name);
          if (label != null) await store.rename(p.id, label);
        });
      case '复制':
        await create(p);
      case '导出':
        await run(() => export(p.id));
      case '删除':
      case '恢复此预设默认':
        final deleting = action == '删除';
        if (!await confirm(
              deleting ? '删除「${p.name}」？' : '恢复「${p.name}」默认样式？',
              deleting ? '删除后无法撤销。' : '当前预设的背景和排版将被重置。',
              deleting ? '删除' : '恢复',
            ) ||
            !mounted) {
          return;
        }
        await run(() async {
          final active = store.readStyleSelect == p.id;
          if (deleting) {
            await store.delete(p.id);
          } else {
            await store.restoreCurrent(p.id);
          }
          if (active && !independent) await apply();
        });
    }
  }

  Future<void> manage() => run(() async {
    await showReaderPresetsSheet(
      context,
      bookId: widget.bookId,
      preferences: current,
      beforeChange: widget.beforeChange,
      onChanged: (v) {
        if (mounted) setState(() => changed(v));
      },
    );
  });

  @override
  Widget build(BuildContext context) {
    final presets = store.presets;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final scale = MediaQuery.textScalerOf(context);
    final message = error ?? store.warning;
    final info = message == null
        ? const SizedBox.shrink()
        : Text(message, style: TextStyle(color: colors.error));
    if (widget.management) {
      return SafeArea(
        top: false,
        child: FractionallySizedBox(
          heightFactor: .85,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 8, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '阅读预设',
                        style: theme.textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: '新建预设',
                      onPressed: () => create(),
                      icon: const Icon(LucideIcons.plus),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(LucideIcons.x),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: CustomScrollView(
                  slivers: [
                    SliverToBoxAdapter(
                      child: Column(
                        children: [
                          SwitchListTile(
                            title: const Text('本书独立排版'),
                            subtitle: Text(
                              independent
                                  ? '点击预设仅复制样式到本书，不影响其他书'
                                  : '使用全局预设，开启后可单独调整这本书',
                            ),
                            value: independent,
                            onChanged: (v) => run(() async {
                              changed(
                                await store.setIndependent(
                                  widget.bookId,
                                  v,
                                  current,
                                ),
                              );
                            }),
                          ),
                          info,
                        ],
                      ),
                    ),
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                      sliver: SliverGrid.builder(
                        gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                          maxCrossAxisExtent: 260,
                          mainAxisExtent: 178 + scale.scale(16),
                          mainAxisSpacing: 14,
                          crossAxisSpacing: 12,
                        ),
                        itemCount: presets.length + 1,
                        itemBuilder: (ctx, i) => i == presets.length
                            ? addTile(true)
                            : tile(presets[i], true),
                      ),
                    ),
                    SliverToBoxAdapter(
                      child: Wrap(
                        alignment: WrapAlignment.center,
                        children: [
                          TextButton(
                            onPressed: () => run(import),
                            child: const Text('从文件导入'),
                          ),
                          TextButton(
                            onPressed: () => run(() => export(null)),
                            child: const Text('导出全部'),
                          ),
                          TextButton(
                            onPressed: () => run(() async {
                              if (await confirm(
                                '恢复全部预设？',
                                '只重建预设列表。本书保存的独立样式会保留。',
                                '恢复',
                              )) {
                                await store.restoreAll();
                                await apply();
                              }
                            }),
                            child: const Text('恢复全部默认'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                independent ? '阅读预设 · 仅本书' : '阅读预设',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: colors.primary),
              onPressed: manage,
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text('管理'),
                  SizedBox(width: 3),
                  Icon(LucideIcons.chevron_right, size: 15),
                ],
              ),
            ),
          ],
        ),
        if (independent) const Text('点选后只复制样式到本书'),
        info,
        SizedBox(
          height: 78 + scale.scale(18),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final slots = ((width + 10) / 70).floor().clamp(2, 7);
              tileStride = ((width + 10) / slots).clamp(63.0, 94.0);
              return Row(
                children: [
                  Flexible(
                    child: ListView.separated(
                      controller: scroll,
                      primary: false,
                      shrinkWrap: true,
                      scrollDirection: Axis.horizontal,
                      itemCount: presets.length,
                      separatorBuilder: (_, _) => const SizedBox(width: 10),
                      itemBuilder: (ctx, i) => SizedBox(
                        width: tileStride - 10,
                        child: tile(presets[i], false),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  SizedBox(width: tileStride - 10, child: addTile(false)),
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 12),
      ],
    );
  }

  Widget addTile(bool large) {
    final colors = Theme.of(context).colorScheme;
    final plus = Container(
      decoration: BoxDecoration(
        color: colors.onSurface.withValues(alpha: .035),
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Center(
        child: Icon(
          LucideIcons.plus,
          size: large ? 28 : 23,
          color: colors.onSurfaceVariant,
        ),
      ),
    );
    return InkWell(
      key: ValueKey('reader-preset-add-$large'),
      borderRadius: BorderRadius.circular(14),
      onTap: () => create(),
      child: Column(
        children: [
          Expanded(child: plus),
          SizedBox(
            height: large ? 48 : null,
            child: Padding(
              padding: EdgeInsets.only(top: large ? 0 : 6),
              child: Center(
                child: Text(
                  large ? '新建预设' : '新建',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget tile(ReaderStylePreset p, bool large) {
    final selected = !independent && p.id == store.readStyleSelect;
    final colors = Theme.of(context).colorScheme;
    final prefs = selected ? current : p.preferences;
    final label = Text(
      p.name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: large ? 15 : 13,
        color: selected ? colors.primary : colors.onSurface,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
      ),
    );
    return Semantics(
      selected: selected,
      button: true,
      child: InkWell(
        key: ValueKey(
          large ? 'reader-preset-${p.id}' : 'reader-quick-preset-${p.id}',
        ),
        borderRadius: BorderRadius.circular(14),
        onTap: () => choose(p),
        onLongPress: () => actions(p),
        child: Column(
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(14),
                    child: _PresetPaper(prefs, large),
                  ),
                  DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        width: selected ? 2 : 1,
                        color: selected
                            ? colors.primary
                            : colors.onSurface.withValues(alpha: .14),
                      ),
                    ),
                  ),
                  if (selected)
                    Positioned(
                      top: 5,
                      right: 5,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: colors.primary,
                        ),
                        child: Padding(
                          padding: const EdgeInsets.all(3),
                          child: Icon(
                            LucideIcons.check,
                            size: 13,
                            color: colors.onPrimary,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (large)
              Row(
                children: [
                  const SizedBox(width: 4),
                  Expanded(child: label),
                  IconButton(
                    tooltip: '管理${p.name}',
                    onPressed: () => actions(p),
                    icon: const Icon(LucideIcons.ellipsis, size: 20),
                  ),
                ],
              )
            else
              Padding(padding: const EdgeInsets.only(top: 6), child: label),
          ],
        ),
      ),
    );
  }
}

class _PresetPaper extends StatelessWidget {
  const _PresetPaper(this.p, this.large);
  final ReaderPreferences p;
  final bool large;
  @override
  Widget build(BuildContext context) {
    final asset = p.activeBackgroundType == 1;
    final path = asset
        ? ReaderBackgroundTextures.resolveAssetPath(p.activeBackgroundPath) ??
              ''
        : p.activeBackgroundPath;
    final ink = p.effectiveTextColor;
    final paper = p.themePreset.backgroundColor;
    final style = TextStyle(
      color: ink,
      fontFamily: p.builtinSerifFont ? 'Home Serif' : null,
      fontWeight: FontWeight.values[(p.fontWeight ~/ 100 - 1).clamp(0, 8)],
      fontSize: large ? (p.fontSize * .72).clamp(11, 18) : 21,
      height: large ? p.lineHeight.clamp(1.15, 2.0) : 1.2,
    );
    return ExcludeSemantics(
      child: MediaQuery.withNoTextScaling(
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: path.isEmpty ? p.effectiveBackgroundColor : paper,
            ),
            if (path.isNotEmpty)
              Opacity(
                opacity: p.backgroundImageAlpha,
                child: ReaderCustomBackground(
                  isAsset: asset,
                  path: path,
                  fallbackColor: paper,
                  overlayMode: p.customImageOverlayMode,
                  overlayOpacity: p.useCustomImage
                      ? p.customImageOverlayOpacity
                      : 0,
                  lightText: ink.computeLuminance() > .4,
                  onError: () {},
                  previewWidth: large ? 240 : 90,
                ),
              ),
            if (!large)
              Center(child: Text('文Aa', style: style))
            else
              Padding(
                padding: const EdgeInsets.fromLTRB(13, 16, 13, 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (p.titleAlignment != ReaderTitleAlignment.hidden)
                      Text(
                        '山间清风',
                        textAlign:
                            p.titleAlignment == ReaderTitleAlignment.center
                            ? TextAlign.center
                            : TextAlign.start,
                        style: style.copyWith(
                          fontSize: (p.titleSize * .78).clamp(14, 20),
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    const SizedBox(height: 7),
                    Expanded(
                      child: Text(
                        '清晨的风掠过树梢，远处的山在薄雾中渐渐露出轮廓。',
                        style: style,
                        overflow: TextOverflow.clip,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}
