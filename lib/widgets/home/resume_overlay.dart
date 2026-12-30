import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import 'package:flutter/rendering.dart' show ScrollDirection;
import '../../pages/audio_page.dart' show AudioPlaybackScope;
import '../app_lock_gate.dart';
import '../../services/resume_settings.dart';
import '../app_motion.dart';
import 'home_reading_row.dart';
import 'resume_card.dart';

/// The session claim deliberately survives home-page reconstruction.
class ResumeOverlay extends StatefulWidget {
  const ResumeOverlay({
    super.key,
    required this.child,
    required this.now,
    required this.active,
    required this.options,
    required this.onOpen,
    required this.bottomInset,
  });

  final Widget child;
  final ReadingNow? now;
  final bool active;
  final ResumeOptions options;
  final VoidCallback onOpen;
  final double bottomInset;

  static bool _shownThisLaunch = false;

  @visibleForTesting
  static void resetForTest() => _shownThisLaunch = false;

  @override
  State<ResumeOverlay> createState() => _ResumeOverlayState();
}

class _ResumeOverlayState extends State<ResumeOverlay> {
  Timer? _timer;
  ValueNotifier<bool>? _player;

  void _playerChanged() {
    if (mounted) setState(_sync);
  }

  bool _available = false;
  bool _visible = false;
  bool _styleChanged = false;
  bool _scrollPending = false;
  bool _collapsed = false;
  bool _right = true;
  double _bookmarkBottom = 0;
  double _dragX = 0;
  double _swipe = 0;
  bool _dragging = false;

  bool get _floating =>
      widget.options.style != ResumeStyle.off &&
      widget.options.style != ResumeStyle.banner;
  bool get _bookmark =>
      _collapsed || widget.options.style == ResumeStyle.bookmark;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final player = AudioPlaybackScope.homePlayer(context);
    if (!identical(_player, player)) {
      _player?.removeListener(_playerChanged);
      _player = player?..addListener(_playerChanged);
    }
    _sync();
  }

  @override
  void didUpdateWidget(ResumeOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    _styleChanged |= oldWidget.options.style != widget.options.style;
    _sync();
    if (oldWidget.options.seconds != widget.options.seconds) _armTimer();
  }

  void _sync() {
    final available =
        !AppLockGate.covers(context) &&
        _player?.value != true &&
        (ModalRoute.isCurrentOf(context) ?? true) &&
        widget.active &&
        widget.now != null &&
        _floating;
    if (!available) {
      _available = false;
      _visible = false;
      _timer?.cancel();
      return;
    }
    // A dismissed card stays hidden through pagination and history updates.
    // Choosing a new style explicitly requests one fresh presentation.
    if (_available && !_styleChanged) return;
    _available = true;
    _visible =
        _styleChanged ||
        !widget.options.oncePerLaunch ||
        !ResumeOverlay._shownThisLaunch;
    _styleChanged = false;
    if (!_visible) return;
    ResumeOverlay._shownThisLaunch = true;
    _collapsed = false;
    _armTimer();
  }

  void _armTimer() {
    _timer?.cancel();
    if (!_visible || _bookmark || widget.options.seconds <= 0) return;
    _timer = Timer(Duration(seconds: widget.options.seconds), _retire);
  }

  void _retire() {
    if (!mounted || !_visible || _bookmark) return;
    _timer?.cancel();
    setState(() {
      if (widget.options.keepBookmark) {
        _collapsed = true;
      } else {
        _visible = false;
      }
    });
  }

  void _dismiss() {
    _timer?.cancel();
    setState(() => _visible = false);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _player?.removeListener(_playerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final duration = AppMotion.enabled(context)
        ? const Duration(milliseconds: 180)
        : Duration.zero;
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (_visible &&
            !_bookmark &&
            widget.options.hideOnScroll &&
            ((notification is UserScrollNotification &&
                    notification.direction != ScrollDirection.idle) ||
                (notification is ScrollUpdateNotification &&
                    notification.dragDetails != null &&
                    (notification.scrollDelta ?? 0).abs() > 0))) {
          if (!_scrollPending) {
            _scrollPending = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              _scrollPending = false;
              _retire();
            });
          }
        }
        return false;
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final bottom = math.max(0.0, widget.bottomInset) + 10;
          final maxBottom = math.max(
            bottom,
            constraints.maxHeight - ResumeCard.bookmarkHeight - 10,
          );
          final bookmarkBottom = (bottom + _bookmarkBottom).clamp(
            bottom,
            maxBottom,
          );
          final edge = math.min(12.0, math.max(0.0, (width - 56) / 2));
          final bookmarkLeft = ((_right ? width - 56 - edge : edge) + _dragX)
              .clamp(edge, math.max(edge, width - 56 - edge))
              .toDouble();
          final cardWidth = math.min(520.0, math.max(0.0, width - 24));
          return Stack(
            fit: StackFit.expand,
            children: [
              widget.child,
              if (_visible)
                AnimatedPositioned(
                  key: const ValueKey('resume-overlay-position'),
                  duration: _dragging ? Duration.zero : duration,
                  bottom: _bookmark ? bookmarkBottom : bottom,
                  left: _bookmark ? bookmarkLeft : (width - cardWidth) / 2,
                  width: _bookmark ? math.min(56.0, width) : cardWidth,
                  child: GestureDetector(
                    key: const ValueKey('resume-overlay-gesture'),
                    behavior: HitTestBehavior.translucent,
                    onPanStart: _bookmark
                        ? (_) => setState(() => _dragging = true)
                        : null,
                    onPanUpdate: _bookmark
                        ? (details) => setState(() {
                            _dragX += details.delta.dx;
                            _bookmarkBottom =
                                (_bookmarkBottom - details.delta.dy).clamp(
                                  0.0,
                                  maxBottom - bottom,
                                );
                          })
                        : null,
                    onPanCancel: _bookmark
                        ? () => setState(() {
                            _dragX = 0;
                            _dragging = false;
                          })
                        : null,
                    onPanEnd: _bookmark
                        ? (_) => setState(() {
                            final left = (_right ? width - 56 : 0) + _dragX;
                            _right = left + 28 >= width / 2;
                            _dragX = 0;
                            _dragging = false;
                          })
                        : null,
                    onVerticalDragStart:
                        !_bookmark && widget.options.swipeToDismiss
                        ? (_) => _swipe = 0
                        : null,
                    onVerticalDragUpdate:
                        !_bookmark && widget.options.swipeToDismiss
                        ? (details) => _swipe += details.delta.dy
                        : null,
                    onVerticalDragEnd:
                        !_bookmark && widget.options.swipeToDismiss
                        ? (details) {
                            if (_swipe > 36 ||
                                (details.primaryVelocity ?? 0) > 500) {
                              _dismiss();
                            }
                          }
                        : null,
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 1, end: 0),
                      duration: duration,
                      builder: (context, value, child) => Transform.translate(
                        offset: Offset(0, 18 * value),
                        child: child,
                      ),
                      child: ResumeCard(
                        now: widget.now!,
                        style: _bookmark
                            ? ResumeStyle.bookmark
                            : widget.options.style,
                        onDismiss: _dismiss,
                        onOpen: () {
                          _dismiss();
                          widget.onOpen();
                        },
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
