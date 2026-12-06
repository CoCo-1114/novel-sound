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

  /// Change this key when the items or styles before the viewport change.
  /// Appending items can keep the existing placements.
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

  (Axis, double)? _lastGeometry;
  final _placements = <({int column, double bottom, double furthestBottom})>[];
  // Keep column bottoms at regular index boundaries. Restoring an anchor
  // replays at most one block of placements, regardless of scroll depth.
  static const _checkpointStride = 32;
  final _columnCheckpoints = <List<double>>[];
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

  int _cachedAnchor(double scrollOffset) {
    var low = 0;
    var high = _placements.length;
    // Individual bottoms can be out of order. The largest bottom so far
    // also accounts for tall cards that overlap later, shorter cards.
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_placements[mid].furthestBottom <= scrollOffset) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return _placements.isEmpty ? 0 : math.min(low, _placements.length - 1);
  }

  List<double> _columnBottomsAt(int index) {
    if (index == 0) return List<double>.filled(_columns, 0);
    final block = (index - 1) ~/ _checkpointStride;
    final bottoms = List<double>.of(_columnCheckpoints[block]);
    for (var i = block * _checkpointStride; i < index; i++) {
      final placement = _placements[i];
      bottoms[placement.column] = placement.bottom + _mainAxisSpacing;
    }
    return bottoms;
  }

  void _discardPlacementsFrom(int index) {
    _placements.length = index;
    _columnCheckpoints.length =
        (index + _checkpointStride - 1) ~/ _checkpointStride;
  }

  void _recordPlacement(
    int index,
    int column,
    double bottom,
    List<double> columnBottoms,
  ) {
    if (index < _placements.length) _discardPlacementsFrom(index);
    if (index % _checkpointStride == 0) {
      _columnCheckpoints.add(List<double>.of(columnBottoms));
    }
    _placements.add((
      column: column,
      bottom: bottom,
      furthestBottom: _placements.isEmpty
          ? bottom
          : math.max(_placements.last.furthestBottom, bottom),
    ));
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

    final geometryKey = (constraints.axis, constraints.crossAxisExtent);
    final estimatedTotal = childManager.estimatedChildCount;
    if (_needsFullReset || _lastGeometry != geometryKey) {
      _lastGeometry = geometryKey;
      _needsFullReset = false;
      _discardPlacementsFrom(0);
      if (firstChild != null) collectGarbage(childCount, 0);
    } else if (estimatedTotal != null && estimatedTotal < _placements.length) {
      _discardPlacementsFrom(estimatedTotal);
    }
    if (estimatedTotal == 0) {
      if (firstChild != null) collectGarbage(childCount, 0);
      geometry = SliverGeometry.zero;
      childManager.didFinishLayout();
      return;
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

    final anchor = _cachedAnchor(scrollOffset);
    final oldFirst = firstChild;
    if (oldFirst != null) {
      final oldFirstIndex = indexOf(oldFirst);
      if (oldFirstIndex > _placements.length ||
          (estimatedTotal != null && oldFirstIndex >= estimatedTotal) ||
          anchor > indexOf(lastChild!) ||
          (anchor < oldFirstIndex &&
              (childScrollOffset(oldFirst) ?? 0) >= targetEndScrollOffset)) {
        collectGarbage(childCount, 0);
      }
    }
    if (firstChild == null && !addInitialChild(index: anchor)) {
      if (anchor != 0) {
        // A delegate without a child count can shrink behind the cache.
        _discardPlacementsFrom(0);
        addInitialChild();
      }
      if (firstChild == null) {
        geometry = SliverGeometry.zero;
        childManager.didFinishLayout();
        return;
      }
      childManager.setDidUnderflow(false);
    }

    while (indexOf(firstChild!) > anchor) {
      final inserted = insertAndLayoutLeadingChild(
        childConstraints,
        parentUsesSize: true,
      );
      if (inserted == null) break;
    }

    final firstIndex = indexOf(firstChild!);
    final columnBottoms = _columnBottomsAt(firstIndex);
    RenderBox? previousChild;
    RenderBox? child = firstChild;
    var index = firstIndex;
    var reachedEnd = false;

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

      final cached = index < _placements.length ? _placements[index] : null;
      final col = cached?.column ?? _shortestColumn(columnBottoms);
      final top = columnBottoms[col];
      final bottom = top + paintExtentOf(child);
      if (bottom != cached?.bottom) {
        _recordPlacement(index, col, bottom, columnBottoms);
      }
      columnBottoms[col] = bottom + _mainAxisSpacing;

      final parentData = child.parentData! as SliverGridParentData;
      parentData.layoutOffset = top;
      parentData.crossAxisOffset = col * (childCrossExtent + _crossAxisSpacing);

      previousChild = child;
      child = childAfter(child);
      index += 1;
      if (index == estimatedTotal) {
        reachedEnd = true;
        break;
      }
      if (targetEndScrollOffset.isFinite &&
          columnBottoms[_shortestColumn(columnBottoms)] >=
              targetEndScrollOffset) {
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
    while (firstIndex + leadingGarbage < index - 1 &&
        _placements[firstIndex + leadingGarbage].bottom <= scrollOffset) {
      leadingGarbage += 1;
    }

    collectGarbage(leadingGarbage, trailingGarbage);
    assert(debugAssertChildListIsNonEmptyAndContiguous());

    final firstKeptIndex = indexOf(firstChild!);
    final lastKeptIndex = indexOf(lastChild!);
    final leadingScrollOffset = childScrollOffset(firstChild!)!;
    final trailingScrollOffset = _placements[lastKeptIndex].furthestBottom;
    if (reachedEnd && index < _placements.length) {
      _discardPlacementsFrom(index);
    }

    final knownExtent = _placements.last.furthestBottom;
    final double estimatedTotalExtent =
        reachedEnd || estimatedTotal == _placements.length
        ? knownExtent
        : math.max(
            knownExtent,
            childManager.estimateMaxScrollOffset(
              constraints,
              firstIndex: firstKeptIndex,
              lastIndex: lastKeptIndex,
              leadingScrollOffset: leadingScrollOffset,
              trailingScrollOffset: trailingScrollOffset,
            ),
          );

    final double paintExtent = calculatePaintOffset(
      constraints,
      from: math.min(constraints.scrollOffset, leadingScrollOffset),
      to: trailingScrollOffset,
    );
    final double cacheExtent = calculateCacheOffset(
      constraints,
      from: leadingScrollOffset,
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

    if (reachedEnd) {
      childManager.setDidUnderflow(true);
    }
    childManager.didFinishLayout();
  }
}
