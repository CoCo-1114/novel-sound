import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../models/related_series.dart';
import '../../services/api_client.dart';
import '../../services/backend_transport.dart';
import '../../services/user_facing_error.dart';
import '../home/home_design.dart';
import '../home/home_sheet.dart';
import '../wenku/sliver_masonry_grid.dart';
import 'player_side_panel.dart';

/// 同系列剧的双列区块（官方 `catalogdialog/view/s`，`enableDoubleRow`）。
///
/// 两种宿主：
/// * 选集弹层里**内嵌**（官方形态）——随弹层自己的滚动体一起滚；
/// * 独立底部弹层 [RelatedSeriesSheet]（详情页/播放器入口），以及播放页
///   横屏的右侧面板（[RelatedSeriesSheet.showSidePanel]）。
///
/// 两种宿主都提供滚动，所以这里的网格始终 `shrinkWrap` + 不自己滚动。
class RelatedSeriesBlock extends StatefulWidget {
  const RelatedSeriesBlock({
    super.key,
    required this.seriesId,
    this.loader,
    this.onSelected,
    this.title = '同系列剧',
    this.dark = false,
  });

  final String seriesId;
  final Future<List<RelatedSeries>> Function(String)? loader;
  final ValueChanged<RelatedSeries>? onSelected;
  final String title;

  /// 深色皮肤（播放页右侧面板）：文字翻白、占位块压暗。面板贴在黑底
  /// 播放页上，用 Material 默认的浅色表面会糊成一张白卡。
  final bool dark;

  @override
  State<RelatedSeriesBlock> createState() => _RelatedSeriesBlockState();
}

class _RelatedSeriesBlockState extends State<RelatedSeriesBlock> {
  BackendRequest? _request;
  bool _loading = true;
  String? _error;
  List<RelatedSeries> _items = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _request?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    _request?.cancel();
    final request = _request = BackendRequest();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final items = await ApiClient.instance
          .withCancellation(
            request,
            () =>
                widget.loader?.call(widget.seriesId) ??
                ApiClient.instance.relatedSeries(widget.seriesId),
          )
          .timeout(const Duration(seconds: 20));
      if (!mounted || !identical(request, _request)) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (error) {
      request.cancel();
      if (!mounted || !identical(request, _request)) return;
      setState(() {
        _error = userFacingError(error);
        _loading = false;
      });
    }
  }

  /// 深色皮肤（播放页右侧面板）下的次级文字色；其余宿主走 palette.muted。
  Color _mutedColor(HomePalette palette) =>
      widget.dark ? const Color(0xB3FFFFFF) : palette.muted;

  @override
  Widget build(BuildContext context) {
    final dark = widget.dark;
    final palette = HomePalette.of(context);
    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Center(
          child: CircularProgressIndicator(
            color: dark ? Colors.white70 : palette.accentText,
          ),
        ),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: TextStyle(color: _mutedColor(palette)),
            ),
            const SizedBox(height: 12),
            OutlinedButton(
              onPressed: _load,
              style: OutlinedButton.styleFrom(
                foregroundColor: dark ? Colors.white : palette.accentText,
              ),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_items.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Center(
          child: Text(
            '暂无可切换的同系列剧',
            style: TextStyle(color: _mutedColor(palette)),
          ),
        ),
      );
    }
    return Column(
      key: const ValueKey('related-series-block'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (widget.title.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              widget.title,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(
                color: dark ? Colors.white : palette.ink,
              ),
            ),
          ),
        CustomScrollView(
          shrinkWrap: true,
          primary: false,
          physics: const NeverScrollableScrollPhysics(),
          slivers: [
            SliverMasonryGrid(
              columns: 2,
              mainAxisSpacing: 14,
              crossAxisSpacing: 12,
              layoutKey: (_items, MediaQuery.textScalerOf(context)),
              delegate: SliverChildBuilderDelegate(
                (context, index) => _card(context, _items[index]),
                childCount: _items.length,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _card(BuildContext context, RelatedSeries item) {
    final dark = widget.dark;
    final palette = HomePalette.of(context);
    final placeholder = ColoredBox(
      color: dark ? const Color(0xFF2A2A2A) : palette.soft,
      child: Center(
        child: Icon(
          LucideIcons.clapperboard,
          color: dark ? const Color(0x8CFFFFFF) : palette.muted,
        ),
      ),
    );
    return Material(
      // 区块可能挂在非 Material 宿主上（测试的 MaterialApp.home），
      // InkWell 必须有自己的 Material 祖先。
      type: MaterialType.transparency,
      child: InkWell(
        key: ValueKey('related-series-${item.id}'),
        borderRadius: BorderRadius.circular(8),
        onTap: item.unavailable
            ? null
            : () {
                if (widget.onSelected != null) {
                  widget.onSelected!(item);
                } else {
                  Navigator.pop(context, item);
                }
              },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 3 / 4,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: item.cover.isEmpty
                    ? placeholder
                    : CachedNetworkImage(
                        imageUrl: ApiClient.instance.absoluteUrl(item.cover),
                        fit: BoxFit.cover,
                        errorWidget: (_, _, _) => placeholder,
                      ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: dark ? Colors.white : palette.ink,
              ),
            ),
            Text(
              item.unavailable
                  ? '暂不可播放'
                  : item.episodeCount > 0
                  ? '共 ${item.episodeCount} 集'
                  : '查看剧集',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: _mutedColor(palette)),
            ),
          ],
        ),
      ),
    );
  }
}

/// 独立底部弹层形态（详情页/播放器入口）：标题行 + [RelatedSeriesBlock]。
///
/// 播放页横屏走 [showSidePanel]：宽屏上的底部弹层会被拉成一条通栏，
/// 与选集抽屉/视频设置同一份右侧面板几何。
///
/// Note: 选集弹层里已改为内嵌区块，不再从这里开二级弹层 — 见
/// .agents/notes/implemented/feature/2026-10-15-related-series.md
class RelatedSeriesSheet extends StatelessWidget {
  const RelatedSeriesSheet({super.key, required this.seriesId, this.loader});

  final String seriesId;
  final Future<List<RelatedSeries>> Function(String)? loader;

  /// 详情页 / 播放器的底部弹层入口：统一走 [showHomeSheet]（22 圆角 +
  /// 拖拽柄 + Lucide 关闭，配色取 HomePalette）。
  static Future<RelatedSeries?> show(
    BuildContext context,
    String seriesId, {
    Future<List<RelatedSeries>> Function(String)? loader,
  }) => showHomeSheet<RelatedSeries>(
    context: context,
    title: '同系列剧',
    children: [
      RelatedSeriesBlock(seriesId: seriesId, loader: loader, title: ''),
    ],
  );

  /// 播放页横屏形态：右侧面板，宽度/位置与选集抽屉、视频设置一致。
  static Future<RelatedSeries?> showSidePanel(
    BuildContext context,
    String seriesId, {
    Future<List<RelatedSeries>> Function(String)? loader,
  }) => PlayerSidePanel.show<RelatedSeries>(
    context: context,
    background: const Color(0xFF1C1C1C),
    builder: (_) => _RelatedSeriesPanel(seriesId: seriesId, loader: loader),
  );

  @override
  Widget build(BuildContext context) => HomeSheetFrame(
    title: '同系列剧',
    children: [
      RelatedSeriesBlock(seriesId: seriesId, loader: loader, title: ''),
    ],
  );
}

/// 播放页横屏的「同系列」右侧面板：深色底 + 标题行 + 双列网格。
class _RelatedSeriesPanel extends StatelessWidget {
  const _RelatedSeriesPanel({required this.seriesId, this.loader});

  final String seriesId;
  final Future<List<RelatedSeries>> Function(String)? loader;

  @override
  Widget build(BuildContext context) => SafeArea(
    // 面板贴右缘，左边那条安全区是屏幕另一侧的挖孔，不能让。
    left: false,
    child: Column(
      children: [
        // 与选集抽屉/视频设置/弹幕设置同一标题行。
        PlayerSidePanelHeader(
          title: '同系列剧',
          onClose: () => Navigator.pop(context),
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: RelatedSeriesBlock(
              seriesId: seriesId,
              loader: loader,
              title: '',
              dark: true,
            ),
          ),
        ),
      ],
    ),
  );
}
