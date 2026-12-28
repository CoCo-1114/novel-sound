import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

/// One scroll activity for a continuous read. Flutter can replace it with
/// a hold, drag or fling without the clock cancelling the gesture each frame.
class ReaderScrollController extends ScrollController {
  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _ReaderScrollPosition(
    physics: physics,
    context: context,
    oldPosition: oldPosition,
  );

  void advance(double delta) {
    (position as _ReaderScrollPosition).advance(delta);
  }

  void stopAutoScroll() {
    for (final position in positions) {
      (position as _ReaderScrollPosition).stopAutoScroll();
    }
  }
}

class _AutoScrollActivity extends ScrollActivity {
  _AutoScrollActivity(super.delegate);

  double remainder = 0;
  double _previous = 0;
  double _beforePrevious = 0;
  double _deferred = 0;

  // The ticker reports elapsed time, including missed frames. Spread an
  // isolated long frame over subsequent ticks instead of jumping ahead.
  // Use the larger of the last two raw steps so a single short interval
  // doesn't trigger smoothing and a sustained rate change takes effect.
  double smoothStep(double delta) {
    final typical = math.max(_previous, _beforePrevious);
    final warmedUp = _beforePrevious > 0;
    _beforePrevious = _previous;
    _previous = delta;
    if (!warmedUp) return delta;

    final step = math.min(2 * typical, delta + math.min(_deferred, delta / 4));
    // Limit recovery to four frames of travel. Never chase a long stall or
    // carry deferred movement into a new gesture or reading session.
    _deferred = (_deferred + (delta - step)).clamp(0, 4 * typical);
    return step;
  }

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity => 0;
}

class _ReaderScrollPosition extends ScrollPositionWithSingleContext {
  _ReaderScrollPosition({
    required super.physics,
    required super.context,
    super.oldPosition,
  });

  double _dragRemainder = 0;

  double _align(double target) {
    // Fractional extents must remain reachable, including the last sliver.
    if (target <= minScrollExtent || target >= maxScrollExtent) return target;
    // Restoring a text anchor or prepending a chapter can leave a fractional
    // origin. Snap the translation so the first frame preserves it too.
    final scale = devicePixelRatio;
    final delta = ((target - pixels) * scale).round() / scale;
    return (pixels + delta).clamp(minScrollExtent, maxScrollExtent);
  }

  void advance(double delta) {
    if (activity is IdleScrollActivity) {
      beginActivity(_AutoScrollActivity(this));
    }
    final current = activity;
    if (current is! _AutoScrollActivity) return;
    if (defaultTargetPlatform == TargetPlatform.android &&
        axis == Axis.vertical) {
      delta = current.smoothStep(delta);
    }
    // Integrate from the actual offset so a prepended chapter's layout
    // correction is retained. Only the display position is quantized.
    final target = (pixels + current.remainder + delta).clamp(
      minScrollExtent,
      maxScrollExtent,
    );
    final aligned = _align(target);
    current.remainder = target - aligned;
    setPixels(aligned);
  }

  void stopAutoScroll() {
    if (activity is _AutoScrollActivity) goIdle();
  }

  @override
  void beginActivity(ScrollActivity? newActivity) {
    _dragRemainder = 0;
    super.beginActivity(newActivity);
  }

  @override
  double setPixels(double newPixels) {
    if (defaultTargetPlatform == TargetPlatform.android &&
        axis == Axis.vertical) {
      if (activity is DragScrollActivity) {
        // Drag updates are deltas. Retain subpixel motion across events,
        // leaving overscroll to Flutter's original boundary physics.
        final target = newPixels + _dragRemainder;
        final aligned = _align(target);
        _dragRemainder = target - aligned;
        return super.setPixels(aligned);
      }
      if (activity is BallisticScrollActivity) {
        // The fling simulation already supplies absolute positions.
        return super.setPixels(_align(newPixels));
      }
    }
    return super.setPixels(newPixels);
  }
}
