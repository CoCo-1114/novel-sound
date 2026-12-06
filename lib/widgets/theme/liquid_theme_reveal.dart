import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'liquid_reveal_path.dart';

/// Reveals the existing widget tree over a raster of its previous appearance.
/// [onApply] changes the controlled theme immediately behind the clip.
/// [onCommit] is called once after the reveal or an interruption.
class LiquidThemeReveal extends StatefulWidget {
  const LiquidThemeReveal({
    super.key,
    required this.child,
    required this.systemOverlayStyle,
    required this.onApply,
    required this.onCommit,
    this.duration = const Duration(milliseconds: 1450),
    this.reduceMotion = false,
  });

  final Widget child;
  final SystemUiOverlayStyle systemOverlayStyle;
  final ValueChanged<Brightness> onApply;
  final ValueChanged<Brightness> onCommit;
  final Duration duration;
  final bool reduceMotion;

  /// Returns false when there is no reveal host in the current widget tree.
  static bool request(BuildContext anchor, Brightness target) {
    final scope = anchor.getInheritedWidgetOfExactType<_RevealScope>();
    if (scope == null) return false;
    final box = anchor.findRenderObject();
    final origin = box is RenderBox && box.hasSize
        ? box.localToGlobal(Offset(box.size.width / 2, box.size.height))
        : null;
    unawaited(scope.host.reveal(origin, target));
    return true;
  }

  @override
  State<LiquidThemeReveal> createState() => _LiquidThemeRevealState();
}

class _LiquidThemeRevealState extends State<LiquidThemeReveal>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final _paintKey = GlobalKey();
  late final _animation = AnimationController(
    vsync: this,
    animationBehavior: AnimationBehavior.preserve,
  )..addStatusListener(_onAnimationStatus);
  ({ui.Image image, SystemUiOverlayStyle overlayStyle})? _old;
  _LiquidClipper? _clipper;
  Size? _viewportSize;
  Brightness? _target;
  bool _applied = false;
  int _revealId = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(LiquidThemeReveal oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.reduceMotion && widget.reduceMotion && _target != null) {
      _interruptAfterFrame();
    }
  }

  RenderRepaintBoundary? get _boundary =>
      _paintKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;

  Future<void> reveal(Offset? globalOrigin, Brightness target) async {
    if (_target != null) return;
    final id = ++_revealId;
    _target = target;
    _applied = false;

    final boundary = _boundary;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (widget.reduceMotion ||
        MediaQuery.disableAnimationsOf(context) ||
        widget.duration <= Duration.zero ||
        globalOrigin == null ||
        boundary == null ||
        !boundary.hasSize ||
        boundary.size.isEmpty ||
        lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      _finish();
      return;
    }
    final size = boundary.size;
    final origin = boundary.globalToLocal(globalOrigin);
    if (!origin.isFinite) {
      _finish();
      return;
    }
    final view = View.of(context);
    _viewportSize = view.physicalSize / view.devicePixelRatio;
    setState(() {});

    final ui.Image snapshot;
    final SystemUiOverlayStyle overlayStyle;
    try {
      // Cap the single old frame at about 4 megapixels on high-DPI desktops.
      final ratio = math.min(
        view.devicePixelRatio,
        math.sqrt(4000000 / (size.width * size.height)),
      );
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || _revealId != id) return;
      overlayStyle = widget.systemOverlayStyle;
      snapshot = await boundary.toImage(pixelRatio: ratio);
    } catch (_) {
      if (mounted && _revealId == id) _finish();
      return;
    }
    if (!mounted || _revealId != id) {
      snapshot.dispose();
      return;
    }
    if (!boundary.hasSize || boundary.size != size) {
      snapshot.dispose();
      _finish();
      return;
    }

    _animation
      ..duration = widget.duration
      ..value = 0;
    setState(() {
      _old = (image: snapshot, overlayStyle: overlayStyle);
      _clipper = _LiquidClipper(_animation, origin);
    });
    _applyTarget();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _revealId != id || _old == null) return;
      _animation.forward();
    });
  }

  void _onAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _finish();
  }

  void _applyTarget() {
    if (_applied || _target == null) return;
    _applied = true;
    widget.onApply(_target!);
  }

  void _finish() {
    final target = _target;
    if (target == null) return;
    _applyTarget();
    ++_revealId;
    _animation.stop();
    _viewportSize = null;
    final old = _old;
    setState(() {
      _old = null;
      _clipper = null;
      _target = null;
    });
    if (old != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => old.image.dispose());
    }
    widget.onCommit(target);
  }

  @override
  void didChangeMetrics() {
    final viewportSize = _viewportSize;
    if (viewportSize == null) return;
    final view = View.of(context);
    if (view.physicalSize / view.devicePixelRatio != viewportSize) {
      _finish();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _finish();
  }

  void _interruptAfterFrame() {
    final id = _revealId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _revealId == id && _target != null) {
        _finish();
      }
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _animation.dispose();
    _old?.image.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _RevealScope(
    host: this,
    child: Stack(
      fit: StackFit.expand,
      children: [
        if (_old case final old?)
          Positioned.fill(
            key: const ValueKey('old-theme-frame'),
            child: IgnorePointer(
              child: ExcludeSemantics(
                // The screenshot carries pixels only. Give Flutter the old
                // system bar style wherever the live clip has yet to arrive.
                child: AnnotatedRegion<SystemUiOverlayStyle>(
                  value: old.overlayStyle,
                  child: RawImage(image: old.image, fit: BoxFit.fill),
                ),
              ),
            ),
          ),
        Positioned.fill(
          key: const ValueKey('live-theme-content'),
          child: CustomPaint(
            foregroundPainter: _clipper == null
                ? null
                : _LiquidEdgePainter(_clipper!, _target!),
            child: ClipPath(
              clipper: _clipper,
              clipBehavior: _clipper == null ? Clip.none : Clip.antiAlias,
              child: AbsorbPointer(
                absorbing: _target != null,
                child: RepaintBoundary(
                  key: _paintKey,
                  child: ColoredBox(
                    color: Theme.of(context).scaffoldBackgroundColor,
                    child: AnnotatedRegion<SystemUiOverlayStyle>(
                      value: widget.systemOverlayStyle,
                      child: widget.child,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

class _RevealScope extends InheritedWidget {
  const _RevealScope({required this.host, required super.child});
  final _LiquidThemeRevealState host;

  @override
  bool updateShouldNotify(_RevealScope oldWidget) => false;
}

class _LiquidClipper extends CustomClipper<Path> {
  _LiquidClipper(this.progress, this.origin) : super(reclip: progress);
  final Animation<double> progress;
  final Offset origin;
  Size? _lastSize;
  double? _lastProgress;
  late Path _path;

  @override
  Path getClip(Size size) {
    final value = progress.value;
    if (size != _lastSize || value != _lastProgress) {
      _path = liquidRevealPath(size, origin, value);
      _lastSize = size;
      _lastProgress = value;
    }
    return _path;
  }

  @override
  bool shouldReclip(_LiquidClipper oldClipper) => origin != oldClipper.origin;
}

class _LiquidEdgePainter extends CustomPainter {
  _LiquidEdgePainter(this.clipper, this.target)
    : super(repaint: clipper.progress);

  final _LiquidClipper clipper;
  final Brightness target;

  @override
  void paint(Canvas canvas, Size size) {
    final progress = clipper.progress.value;
    if (progress <= 0 || progress >= 1) return;
    final opacity = math.min(1.0, (1 - progress) / .10);
    final path = clipper.getClip(size);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeWidth = 3
      ..color = const Color(0xFF172637).withValues(alpha: .65 * opacity);
    canvas.drawPath(path, stroke);
    stroke
      ..strokeWidth = 1.25
      ..color =
          (target == Brightness.dark
                  ? const Color(0xFFAFD8FF)
                  : const Color(0xFFFFF2CE))
              .withValues(alpha: .95 * opacity);
    canvas.drawPath(path, stroke);
  }

  @override
  bool shouldRepaint(_LiquidEdgePainter oldDelegate) =>
      oldDelegate.clipper != clipper || oldDelegate.target != target;
}
