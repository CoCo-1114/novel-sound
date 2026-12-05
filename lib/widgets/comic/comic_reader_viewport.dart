import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../models/chapter_media.dart';
import '../../services/comic_page_layout.dart';
import '../reader/reader_scroll_anchor.dart';
import 'comic_image_tile.dart';
import 'comic_page_sliver.dart';

/// 漫画页面视图：条漫（连续滚动）与翻页（PageView）两种模式。
///
/// 只负责版式与手势，进度记录、布局缓存和图片尺寸回调都由调用方持有，
/// 行为与拆分前保持一致（同一组 ValueKey 与滚动控制器）。
class ComicReaderViewport extends StatelessWidget {
  const ComicReaderViewport({
    super.key,
    required this.images,
    required this.generation,
    required this.pagedMode,
    required this.pageController,
    required this.ensurePageController,
    required this.scrollController,
    required this.layoutFor,
    required this.takeLayoutCorrection,
    required this.onPageChanged,
    required this.onImageReady,
    required this.onImageFailed,
    required this.onOpenImage,
    required this.onMenuTap,
    this.providerFactory,
  });

  final List<ComicImage> images;
  final int generation;
  final bool pagedMode;
  final PageController? pageController;

  /// 翻页模式第一次构建时创建 [PageController]（章节切换后会重置）。
  final PageController Function() ensurePageController;
  final ScrollController scrollController;
  final ComicPageLayout Function(double width) layoutFor;
  final double Function() takeLayoutCorrection;
  final ValueChanged<int> onPageChanged;
  final void Function(int index, int width, int height) onImageReady;
  final ValueChanged<int> onImageFailed;
  final ValueChanged<int> onOpenImage;
  final bool Function(Offset globalPosition) onMenuTap;
  final ImageProvider<Object> Function(ComicImage image)? providerFactory;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = math.min(math.max(constraints.maxWidth, 1.0), 900.0);
      final decodeWidth = (width * MediaQuery.devicePixelRatioOf(context))
          .ceil();
      if (pagedMode) {
        return _pagedView(
          width,
          decodeWidth,
          pageController ?? ensurePageController(),
        );
      }
      return _stripView(width, decodeWidth, layoutFor(width));
    },
  );

  Widget _pagedView(double width, int decodeWidth, PageController controller) =>
      PageView.builder(
        key: const ValueKey('comic-reader-paged-view'),
        controller: controller,
        itemCount: images.length,
        onPageChanged: onPageChanged,
        itemBuilder: (context, index) => _tile(width, decodeWidth, index),
      );

  Widget _stripView(double width, int decodeWidth, ComicPageLayout layout) =>
      CustomScrollView(
        key: const ValueKey('comic-reader-pages'),
        controller: scrollController,
        semanticChildCount: images.length,
        scrollCacheExtent: const ScrollCacheExtent.viewport(0.75),
        slivers: [
          ReaderScrollAnchor(
            takeCorrection: takeLayoutCorrection,
            sliver: ComicPageSliver(
              layout: layout,
              delegate: SliverChildBuilderDelegate(
                (context, index) => _tile(width, decodeWidth, index),
                addAutomaticKeepAlives: false,
                childCount: images.length,
              ),
            ),
          ),
        ],
      );

  Widget _tile(double width, int decodeWidth, int index) => Center(
    child: SizedBox(
      width: width,
      child: Semantics(
        button: true,
        onTap: () => onOpenImage(index),
        child: GestureDetector(
          onTapUp: (details) {
            if (!onMenuTap(details.globalPosition)) onOpenImage(index);
          },
          child: ComicImageTile(
            key: ValueKey('comic-image-$generation-$index'),
            image: images[index],
            pageNumber: index + 1,
            decodeWidth: decodeWidth,
            providerFactory: providerFactory,
            onReady: (w, h) => onImageReady(index, w, h),
            onFailure: () => onImageFailed(index),
          ),
        ),
      ),
    ),
  );
}
