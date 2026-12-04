import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// A lazy multi-column waterfall (masonry) sliver.
///
/// Each item is placed into whichever column currently has the smallest bottom
/// offset, avoiding row-level blank gaps when cards in neighbouring columns
/// have different heights.
class SliverMasonryGrid extends SliverMultiBoxAdaptorWidget {
  const SliverMasonryGrid({
    super.key,
    required super.delegate,
    required this.columns,
    this.mainAxisSpacing = 0.0,
    this.crossAxisSpacing = 0.0,
    this.layoutKey,
  }) : assert(columns >= 1),
       assert(mainAxisSpacing >= 0.0),
       assert(crossAxisSpacing >= 0.0);

  final int columns;
  final double mainAxisSpacing;
  final double crossAxisSpacing;

  /// When this key changes, cached offscreen child heights are discarded so
  /// replaced datasets or text styles re-measure from index 0.
  final Object? layoutKey;

  @override
  RenderSliverMasonryGrid createRenderObject(BuildContext context) {
    final element = context as SliverMultiBoxAdaptorElement;
    return RenderSliverMasonryGrid(
      childManager: element,
      columns: columns,
      mainAxisSpacing: mainAxisSpacing,
      crossAxisSpacing: crossAxisSpacing,
      layoutKey: layoutKey,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    RenderSliverMasonryGrid renderObject,
  ) {
    renderObject
      ..columns = columns
      ..mainAxisSpacing = mainAxisSpacing
      ..crossAxisSpacing = crossAxisSpacing
      ..layoutKey = layoutKey;
  }
}

/// Render object for [SliverMasonryGrid].
class RenderSliverMasonryGrid extends RenderSliverMultiBoxAdaptor {
  RenderSliverMasonryGrid({
    required super.childManager,
    required this._columns,
    this._mainAxisSpacing = 0.0,
    this._crossAxisSpacing = 0.0,
    this._layoutKey,
  });

  int _columns;
  int get columns => _columns;
  set columns(int value) {
    if (_columns == value) return;
    _columns = value;
    _needsFullReset = true;
    markNeedsLayout();
  }

  double _mainAxisSpacing;
  double get mainAxisSpacing => _mainAxisSpacing;
  set mainAxisSpacing(double value) {
    if (_mainAxisSpacing == value) return;
    _mainAxisSpacing = value;
    _needsFullReset = true;
    markNeedsLayout();
  }

  double _crossAxisSpacing;
  double get crossAxisSpacing => _crossAxisSpacing;
  set crossAxisSpacing(double value) {
    if (_crossAxisSpacing == value) return;
    _crossAxisSpacing = value;
    _needsFullReset = true;
    markNeedsLayout();
  }

  Object? _layoutKey;
  Object? get layoutKey => _layoutKey;
  set layoutKey(Object? value) {
    if (_layoutKey == value) return;
    _layoutKey = value;
    _needsFullReset = true;
    markNeedsLayout();
  }

  double? _lastCrossAxisExtent;
  final List<double> _childExtents = <double>[];
  bool _needsFullReset = false;

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! SliverGridParentData) {
      child.parentData = SliverGridParentData();
    }
  }

  @override
  double childCrossAxisPosition(RenderBox child) {
    final parentData = child.parentData! as SliverGridParentData;
    return parentData.crossAxisOffset ?? 0.0;
  }

  int _shortestColumn(List<double> columnBottoms) {
    var best = 0;
    for (var col = 1; col < columnBottoms.length; col++) {
      if (columnBottoms[col] < columnBottoms[best]) {
        best = col;
      }
    }
    return best;
  }

  void _recordExtent(int index, double extent) {
    if (index < _childExtents.length) {
      _childExtents[index] = extent;
    } else if (index == _childExtents.length) {
      _childExtents.add(extent);
    }
  }

  BoxConstraints _childBoxConstraints(double childCrossExtent) {
    return switch (constraints.axis) {
      Axis.vertical => BoxConstraints(
        minWidth: childCrossExtent,
        maxWidth: childCrossExtent,
      ),
      Axis.horizontal => BoxConstraints(
        minHeight: childCrossExtent,
        maxHeight: childCrossExtent,
      ),
    };
  }

  @override
  void performLayout() {
    final constraints = this.constraints;
    childManager.didStartLayout();
    childManager.setDidUnderflow(false);

    if (_lastCrossAxisExtent != constraints.crossAxisExtent) {
      _lastCrossAxisExtent = constraints.crossAxisExtent;
      _needsFullReset = true;
    }

    final estimatedTotal = childManager.estimatedChildCount;
    if (estimatedTotal == 0) {
      if (firstChild != null) collectGarbage(childCount, 0);
      _childExtents.clear();
      _needsFullReset = false;
      geometry = SliverGeometry.zero;
      childManager.didFinishLayout();
      return;
    }

    if (_needsFullReset ||
        (firstChild != null &&
            (indexOf(firstChild!) > _childExtents.length ||
                (estimatedTotal != null &&
                    indexOf(firstChild!) >= estimatedTotal)))) {
      _needsFullReset = false;
      _childExtents.clear();
      if (firstChild != null) {
        collectGarbage(childCount, 0);
      }
    }

    final double scrollOffset = math.max(
      0.0,
      constraints.scrollOffset + constraints.cacheOrigin,
    );
    final double targetEndScrollOffset =
        scrollOffset + constraints.remainingCacheExtent;
    final double childCrossExtent = math.max(
      0.0,
      (constraints.crossAxisExtent - (_columns - 1) * _crossAxisSpacing) /
          _columns,
    );
    final BoxConstraints childConstraints = _childBoxConstraints(
      childCrossExtent,
    );

    if (firstChild == null) {
      if (!addInitialChild()) {
        geometry = SliverGeometry.zero;
        childManager.didFinishLayout();
        return;
      }
    }

    // Recompute column bottoms for any offscreen leading items using cached
    // extents, and re-insert leading children if scrollOffset moved back up.
    int firstIndex = indexOf(firstChild!);
    final preTops = List<double>.filled(_columns, 0.0);
    int earliestNeeded = firstIndex;
    for (var i = 0; i < firstIndex; i++) {
      final col = _shortestColumn(preTops);
      final top = preTops[col];
      final bottom = top + _childExtents[i];
      if (bottom > scrollOffset && earliestNeeded == firstIndex) {
        earliestNeeded = i;
      }
      preTops[col] = bottom + _mainAxisSpacing;
    }

    while (firstIndex > earliestNeeded) {
      final inserted = insertAndLayoutLeadingChild(
        childConstraints,
        parentUsesSize: true,
      );
      if (inserted == null) break;
      firstIndex = indexOf(firstChild!);
    }

    final columnBottoms = List<double>.filled(_columns, 0.0);
    for (var i = 0; i < firstIndex; i++) {
      final col = _shortestColumn(columnBottoms);
      columnBottoms[col] = columnBottoms[col] + _childExtents[i] + _mainAxisSpacing;
    }

    var reachedEnd = false;

    final mountedTops = <double>[];
    final mountedBottoms = <double>[];

    RenderBox? previousChild;
    RenderBox? child = firstChild;
    var index = firstIndex;

    while (true) {
      if (child == null || indexOf(child) != index) {
        child = previousChild == null
            ? firstChild
            : insertAndLayoutChild(
                childConstraints,
                after: previousChild,
                parentUsesSize: true,
              );
        if (child == null) {
          reachedEnd = true;
          break;
        }
      } else {
        child.layout(childConstraints, parentUsesSize: true);
      }

      final extent = paintExtentOf(child);
      _recordExtent(index, extent);

      final col = _shortestColumn(columnBottoms);
      final top = columnBottoms[col];
      final bottom = top + extent;
      columnBottoms[col] = bottom + _mainAxisSpacing;

      final parentData = child.parentData! as SliverGridParentData;
      parentData.layoutOffset = top;
      parentData.crossAxisOffset = col * (childCrossExtent + _crossAxisSpacing);

      mountedTops.add(top);
      mountedBottoms.add(bottom);

      previousChild = child;
      child = childAfter(child);
      index += 1;

      var minNextTop = columnBottoms[0];
      for (var c = 1; c < _columns; c++) {
        if (columnBottoms[c] < minNextTop) minNextTop = columnBottoms[c];
      }
      if (minNextTop >= targetEndScrollOffset && !targetEndScrollOffset.isInfinite) {
        break;
      }
    }

    // Count trailing garbage (previously mounted children beyond `previousChild`).
    var trailingGarbage = 0;
    while (child != null) {
      trailingGarbage += 1;
      child = childAfter(child);
    }

    // Count leading garbage from the head until the first child still intersecting
    // [scrollOffset, ...]. Keep at least one child if scrolled past the end.
    var leadingGarbage = 0;
    while (leadingGarbage < mountedBottoms.length - 1 &&
        mountedBottoms[leadingGarbage] <= scrollOffset) {
      leadingGarbage += 1;
    }

    collectGarbage(leadingGarbage, trailingGarbage);
    assert(debugAssertChildListIsNonEmptyAndContiguous());

    final firstKeptIndex = indexOf(firstChild!);
    final lastKeptIndex = indexOf(lastChild!);
    var leadingScrollOffset = double.infinity;
    var trailingScrollOffset = 0.0;
    for (var i = leadingGarbage; i < mountedTops.length; i++) {
      leadingScrollOffset = math.min(leadingScrollOffset, mountedTops[i]);
      trailingScrollOffset = math.max(trailingScrollOffset, mountedBottoms[i]);
    }

    // Trim cached extents beyond the last kept item if the item count shrank.
    if (reachedEnd && _childExtents.length > lastKeptIndex + 1) {
      _childExtents.removeRange(lastKeptIndex + 1, _childExtents.length);
    }

    final double estimatedTotalExtent = reachedEnd
        ? trailingScrollOffset
        : childManager.estimateMaxScrollOffset(
            constraints,
            firstIndex: firstKeptIndex,
            lastIndex: lastKeptIndex,
            leadingScrollOffset: leadingScrollOffset,
            trailingScrollOffset: trailingScrollOffset,
          );

    final double safeLeading = leadingScrollOffset.isFinite
        ? leadingScrollOffset
        : 0.0;
    final double paintExtent = calculatePaintOffset(
      constraints,
      from: math.min(constraints.scrollOffset, safeLeading),
      to: trailingScrollOffset,
    );
    final double cacheExtent = calculateCacheOffset(
      constraints,
      from: safeLeading,
      to: trailingScrollOffset,
    );

    geometry = SliverGeometry(
      scrollExtent: estimatedTotalExtent,
      paintExtent: paintExtent,
      maxPaintExtent: estimatedTotalExtent,
      cacheExtent: cacheExtent,
      hasVisualOverflow:
          estimatedTotalExtent > paintExtent ||
          constraints.scrollOffset > 0.0 ||
          constraints.overlap != 0.0,
    );

    if (estimatedTotalExtent == trailingScrollOffset) {
      childManager.setDidUnderflow(true);
    }
    childManager.didFinishLayout();
  }
}
