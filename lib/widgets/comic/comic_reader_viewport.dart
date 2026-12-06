import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/chapter_media.dart';
import '../../models/comic_reading_mode.dart';
import '../../services/comic_page_layout.dart';
import '../reader/reader_scroll_anchor.dart';
import 'comic_image_tile.dart';
import 'comic_page_sliver.dart';

class ComicReaderViewport extends StatefulWidget {
  const ComicReaderViewport({
    super.key,
    required this.images,
    required this.generation,
    required this.mode,
    required this.pageController,
    required this.ensurePageController,
    required this.scrollController,
    required this.layoutFor,
    required this.takeLayoutCorrection,
    required this.onPageChanged,
    required this.onImageReady,
    required this.onImageFailed,
    required this.onMenuTap,
    required this.onStripZoomAnchor,
    required this.pageNumberAt,
    this.chapterTail,
    this.providerFactory,
  });

  final List<ComicImage> images;
  final int generation;
  final ComicReadingMode mode;
  final PageController? pageController;
  final PageController Function() ensurePageController;
  final ScrollController scrollController;
  final ComicPageLayout Function(double width) layoutFor;
  final double Function() takeLayoutCorrection;
  final ValueChanged<int> onPageChanged;
  final void Function(int index, int width, int height) onImageReady;
  final ValueChanged<int> onImageFailed;
  final ValueChanged<Offset> onMenuTap;
  final void Function(double from, double to) onStripZoomAnchor;
  final int Function(int index) pageNumberAt;
  final Widget? chapterTail;
  final ImageProvider<Object> Function(ComicImage image)? providerFactory;

  @override
  State<ComicReaderViewport> createState() => _ComicReaderViewportState();
}

class _ComicReaderViewportState extends State<ComicReaderViewport> {
  final Map<int, Offset> _pointers = {};
  double _scale = 1;
  Offset _offset = Offset.zero;
  Offset? _lastTap;
  Timer? _menuTapTimer;

  bool get _pinching => _pointers.length >= 2;

  @override
  void didUpdateWidget(covariant ComicReaderViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.mode != widget.mode ||
        oldWidget.generation != widget.generation) {
      _pointers.clear();
      _scale = 1;
      _offset = Offset.zero;
      _cancelMenuTap();
    }
  }

  void _cancelMenuTap() {
    _menuTapTimer?.cancel();
    _lastTap = null;
  }

  void _handleTap(TapUpDetails details, Size viewport, double width) {
    final previous = _lastTap;
    final point = details.localPosition;
    _cancelMenuTap();
    if (previous != null && (point - previous).distance <= kDoubleTapSlop) {
      _zoom(_scale > 1 ? 1 : 2.5, point, point, viewport, width);
      return;
    }
    _lastTap = point;
    _menuTapTimer = Timer(kDoubleTapTimeout, () {
      _lastTap = null;
      widget.onMenuTap(details.globalPosition);
    });
  }

  @override
  void dispose() {
    _cancelMenuTap();
    super.dispose();
  }

  Offset _boundedOffset(Offset offset, Size viewport, double stripWidth) {
    if (widget.mode.isPaged) {
      return Offset(
        offset.dx.clamp(viewport.width * (1 - _scale), 0),
        offset.dy.clamp(viewport.height * (1 - _scale), 0),
      );
    }
    final extraWidth = viewport.width - stripWidth * _scale;
    return Offset(
      extraWidth >= 0 ? extraWidth / 2 : offset.dx.clamp(extraWidth, 0),
      0,
    );
  }

  void _zoom(
    double scale,
    Offset from,
    Offset to,
    Size viewport,
    double stripWidth,
  ) {
    final next = scale.clamp(1.0, 5.0);
    final ratio = next / _scale;
    final origin = _boundedOffset(_offset, viewport, stripWidth);
    if (!widget.mode.isPaged && next != _scale) {
      widget.onStripZoomAnchor(from.dy, to.dy);
    }
    setState(() {
      _scale = next;
      _offset = _boundedOffset(
        to - (from - origin) * ratio,
        viewport,
        stripWidth,
      );
    });
  }

  void _move(int pointer, Offset position, Size viewport, double stripWidth) {
    final previous = _pointers[pointer];
    if (previous == null) return;
    if (_pinching) {
      final first = _pointers.keys.first;
      final second = _pointers.keys.elementAt(1);
      final oldFirst = _pointers[first]!;
      final oldSecond = _pointers[second]!;
      _pointers[pointer] = position;
      if (pointer != first && pointer != second) return;
      final distance = (oldFirst - oldSecond).distance;
      if (distance < 1) return;
      final nextFirst = _pointers[first]!;
      final nextSecond = _pointers[second]!;
      _zoom(
        _scale * (nextFirst - nextSecond).distance / distance,
        (oldFirst + oldSecond) / 2,
        (nextFirst + nextSecond) / 2,
        viewport,
        stripWidth,
      );
    } else {
      _pointers[pointer] = position;
      if (_scale == 1) return;
      setState(() {
        _offset = _boundedOffset(
          _boundedOffset(_offset, viewport, stripWidth) + position - previous,
          viewport,
          stripWidth,
        );
      });
    }
  }

  void _removePointer(int pointer) {
    final wasPinching = _pinching;
    _pointers.remove(pointer);
    if (wasPinching != _pinching) setState(() {});
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final viewport = constraints.biggest;
      final width = math.min(math.max(viewport.width, 1.0), 900.0);
      final decodeWidth = (width * MediaQuery.devicePixelRatioOf(context))
          .ceil();
      final offset = _boundedOffset(_offset, viewport, width);
      final body = widget.mode.isPaged
          ? Transform.translate(
              offset: offset,
              child: Transform.scale(
                key: const ValueKey('comic-page-scale'),
                scale: _scale,
                alignment: Alignment.topLeft,
                child: _pagedView(width, decodeWidth),
              ),
            )
          : _stripView(width * _scale, decodeWidth, offset.dx);
      return ClipRect(
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (event) {
            _pointers[event.pointer] = event.localPosition;
            if (_pointers.length == 2) {
              _cancelMenuTap();
              setState(() {});
            }
          },
          onPointerMove: (event) =>
              _move(event.pointer, event.localPosition, viewport, width),
          onPointerUp: (event) => _removePointer(event.pointer),
          onPointerCancel: (event) => _removePointer(event.pointer),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) => _handleTap(details, viewport, width),
            child: body,
          ),
        ),
      );
    },
  );

  Widget _pagedView(double width, int decodeWidth) => PageView.builder(
    key: const ValueKey('comic-reader-paged-view'),
    controller: widget.pageController ?? widget.ensurePageController(),
    scrollDirection: widget.mode == ComicReadingMode.pageVertical
        ? Axis.vertical
        : Axis.horizontal,
    reverse: widget.mode == ComicReadingMode.pageRightToLeft,
    physics: _pinching || _scale > 1
        ? const NeverScrollableScrollPhysics()
        : null,
    itemCount: widget.images.length + (widget.chapterTail == null ? 0 : 1),
    onPageChanged: widget.onPageChanged,
    itemBuilder: (context, index) => index < widget.images.length
        ? Center(
            child: SizedBox(width: width, child: _tile(decodeWidth, index)),
          )
        : widget.chapterTail!,
  );

  Widget _stripView(double width, int decodeWidth, double left) =>
      CustomScrollView(
        key: const ValueKey('comic-reader-pages'),
        controller: widget.scrollController,
        physics: _pinching ? const NeverScrollableScrollPhysics() : null,
        semanticChildCount: widget.images.length,
        scrollCacheExtent: const ScrollCacheExtent.viewport(0.75),
        slivers: [
          ReaderScrollAnchor(
            takeCorrection: widget.takeLayoutCorrection,
            sliver: ComicPageSliver(
              layout: widget.layoutFor(width),
              delegate: SliverChildBuilderDelegate(
                (context, index) => Padding(
                  padding: EdgeInsets.only(
                    bottom: index < widget.images.length - 1
                        ? widget.mode.pageGap
                        : 0,
                  ),
                  child: OverflowBox(
                    alignment: Alignment.centerLeft,
                    minWidth: width,
                    maxWidth: width,
                    child: Transform.translate(
                      offset: Offset(left, 0),
                      child: _tile(decodeWidth, index),
                    ),
                  ),
                ),
                addAutomaticKeepAlives: false,
                childCount: widget.images.length,
              ),
            ),
          ),
          if (widget.chapterTail != null)
            SliverToBoxAdapter(child: widget.chapterTail),
        ],
      );

  Widget _tile(int decodeWidth, int index) => ComicImageTile(
    key: ValueKey('comic-image-${widget.generation}-$index'),
    image: widget.images[index],
    pageNumber: widget.pageNumberAt(index),
    decodeWidth: decodeWidth,
    providerFactory: widget.providerFactory,
    onReady: (width, height) => widget.onImageReady(index, width, height),
    onFailure: () => widget.onImageFailed(index),
  );
}
