import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/app_theme.dart';
import '../../services/audio_page_theme.dart';
import '../../services/poster_cache.dart';
import '../app_motion.dart';
import 'audio_floating_glyphs.dart';

/// The expanded dk5/hm.xml player; experimental edge folding stays disabled.
class AudioFloatingPlayer extends StatefulWidget {
  const AudioFloatingPlayer({
    super.key,
    required this.title,
    required this.cover,
    required this.progress,
    required this.readProgress,
    required this.playing,
    required this.loading,
    required this.canToggle,
    required this.visible,
    required this.bottomInset,
    required this.onOpen,
    this.onExpand,
    required this.onToggle,
    required this.onClose,
    this.onMore,
    this.canMore = true,
    this.inReaderMenu = false,
    this.monochrome = false,
    this.keyPrefix = 'audio-floating',
  });

  final String title;
  final String cover;

  /// Notifies when [readProgress] changes, without rebuilding the capsule.
  final Listenable progress;

  /// Played fraction of the current item, 0..1 (official `fa3/a` ring).
  final double Function() readProgress;
  final bool playing;
  final bool loading;
  final bool canToggle;
  final bool visible;
  final double bottomInset;
  final VoidCallback onOpen;
  final VoidCallback? onExpand;
  final VoidCallback onToggle;
  final VoidCallback onClose;

  /// 阅读菜单内那颗三点的动作。
  ///
  /// 语义随胶囊状态变：未播放是「选择播放引擎」，官方播放中是音色面板，
  /// 系统朗读中是朗读设置。桌面悬浮胶囊不传，那里没有菜单上下文。
  final VoidCallback? onMore;

  /// Keeps [onMore] visible but disabled while the action is in flight.
  final bool canMore;
  final bool inReaderMenu;
  final bool monochrome;

  /// 前缀给按钮的 key。悬浮胶囊与阅读菜单内那颗是同一个控件，同时存在时
  /// key 必须能区分，否则自动化只能靠出现顺序猜。
  final String keyPrefix;

  @override
  State<AudioFloatingPlayer> createState() => _AudioFloatingPlayerState();
}

class _AudioFloatingPlayerState extends State<AudioFloatingPlayer>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const _width = 162.0;
  double get _capsuleWidth =>
      widget.inReaderMenu && widget.onMore != null ? 182.0 : _width;
  static const _height = 50.0;
  late final _rotation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 10),
  );
  late final _reveal = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 320),
  );
  // Let the expanding edge pass each glyph before bringing it into view.
  // The button rectangles (including the drag target) never move.
  late final _showPlay = _reveal.drive(
    CurveTween(curve: const Interval(.18, .48, curve: Curves.easeOut)),
  );
  late final _showClose = _reveal.drive(
    CurveTween(curve: const Interval(.4, .75, curve: Curves.easeOut)),
  );
  Color? _coverTint;
  bool _right = false;
  double _vertical = 1;
  Offset? _drag;
  bool _closing = false;
  Timer? _closeTimer;
  bool _systemReducedMotion = false;
  bool get _eink => widget.monochrome || einkModeNotifier.value;
  bool get _reducedMotion => _systemReducedMotion || _eink;
  bool _active =
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    einkModeNotifier.addListener(_motionChanged);
    unawaited(_loadColor());
  }

  void _motionChanged() {
    setState(() => _systemReducedMotion = !AppMotion.enabled(context));
    _syncMotion();
  }

  Future<void> _loadColor() async {
    final cover = widget.cover;
    // 官方 GlobalPlayerView 取 Palette swatch 的色相，再套固定的饱和度/明度。
    final hue = await fetchCoverPaletteHue(cover);
    if (!mounted || widget.cover != cover || hue == null) return;
    setState(() {
      _coverTint = HSVColor.fromAHSV(252 / 255, hue, 0.23, 0.54).toColor();
    });
  }

  Color _capsuleBackground({required bool dark, required bool highContrast}) {
    if (_eink) return Colors.white;
    if (highContrast) return Colors.black;
    // 无封面、取色中或取色失败时，主题默认灰已经是最终底色。
    final tint = _coverTint;
    if (tint == null) {
      return dark ? const Color(0xFB4A4A4A) : const Color(0xFC666666);
    }
    return Color.alphaBlend(
      Colors.black.withValues(alpha: dark ? .54 : .24),
      tint,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _systemReducedMotion = !AppMotion.enabled(context);
    _syncMotion();
  }

  @override
  void didUpdateWidget(AudioFloatingPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cover != widget.cover) {
      _coverTint = null;
      unawaited(_loadColor());
    }
    _syncMotion();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (_active == active) return;
    setState(() => _active = active);
    _syncMotion();
  }

  void _syncMotion() {
    // Hidden routes mute tickers. Reset explicitly so the next appearance
    // starts at the cover, even if the route was hidden for just one frame.
    if (!widget.visible) {
      _reveal.reset();
    } else if (_reducedMotion || !_active) {
      _reveal.value = 1;
    } else if (_closing) {
      _reveal.stop();
    } else if (_reveal.isDismissed) {
      _reveal.forward();
    }
    if (_active &&
        widget.visible &&
        widget.cover.isNotEmpty &&
        widget.playing &&
        !widget.loading &&
        !_reducedMotion &&
        !_closing) {
      if (!_rotation.isAnimating) _rotation.repeat();
    } else {
      _rotation.stop();
    }
  }

  void _close() {
    if (_closing) return;
    if (_reducedMotion) {
      widget.onClose();
      return;
    }
    setState(() => _closing = true);
    _syncMotion();
    // A route may hide/mute the widget during the dismissal animation.
    _closeTimer = Timer(const Duration(milliseconds: 300), () {
      _closeTimer = null;
      widget.onClose();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    einkModeNotifier.removeListener(_motionChanged);
    if (_closeTimer != null) {
      _closeTimer!.cancel();
      // Returning the menu's borrowed view must not cancel a requested stop.
      widget.onClose();
    }
    _reveal.dispose();
    _rotation.dispose();
    super.dispose();
  }

  // Officially plain click targets: no ripple, no tooltip.
  Widget _button({
    required Key key,
    required String label,
    required double width,
    required VoidCallback? onTap,
    VoidCallback? onLongPress,
    String longPressHint = '全屏朗读',
    Animation<double>? entrance,
    required Widget child,
  }) {
    final opacity = widget.inReaderMenu ? null : entrance;
    final button = Semantics(
      key: key,
      container: true,
      button: true,
      enabled: onTap != null,
      label: label,
      onLongPressHint: onLongPress == null ? null : longPressHint,
      onLongPress: onLongPress,
      onTap: onTap,
      child: JellyPress(
        enabled: !_reducedMotion && onTap != null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onLongPress: onLongPress,
          onTap: onTap,
          child: SizedBox(
            width: width,
            height: _height,
            child: Center(
              child: ExcludeSemantics(
                child: opacity == null
                    ? child
                    : FadeTransition(opacity: opacity, child: child),
              ),
            ),
          ),
        ),
      ),
    );
    if (opacity == null) return button;
    return AnimatedBuilder(
      animation: opacity,
      child: button,
      builder: (context, child) {
        // The clip can expose a button before its glyph fades in. Keep the
        // area draggable without passing taps through to the page below.
        final hidden = opacity.value == 0;
        return AbsorbPointer(
          absorbing: hidden,
          child: ExcludeSemantics(excluding: hidden, child: child),
        );
      },
    );
  }

  Widget _capsule(BuildContext context, {double closeProgress = 0}) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final eink = _eink;
    final more = widget.inReaderMenu ? widget.onMore : null;
    // The free floating TTS cover expands the player. Inside the reader menu
    // keep its existing shortcut to return to the book.
    final player = widget.onExpand != null && !widget.inReaderMenu;
    // Background and cover fade linearly across the 300ms dismissal; the
    // play/close icons finish their 200ms fade earlier.
    final fade = (1 - closeProgress).clamp(0.0, 1.0);
    final controlFade =
        (1 -
                const Cubic(
                  0.25,
                  1,
                  0.25,
                  1,
                ).transform((closeProgress * 1.5).clamp(0.0, 1.0)))
            .clamp(0.0, 1.0);
    final contrast = MediaQuery.highContrastOf(context);
    final background = _capsuleBackground(dark: dark, highContrast: contrast);
    final ink = eink ? Colors.black : Colors.white;
    final hasPlate = player && !eink;
    final ringInk = hasPlate ? Colors.black87 : ink;
    final controlInk = ringInk.withValues(alpha: ink.a * controlFade);
    // Local books can have no cover. Keep the entry identifiable even when
    // it is the only visible part of the island.
    final scheme = Theme.of(context).colorScheme;
    final placeholder = ColoredBox(
      color: eink || contrast ? Colors.white : scheme.primaryContainer,
      child: Center(
        child: Icon(
          widget.onExpand == null ? Icons.headphones_rounded : Icons.graphic_eq,
          size: 22,
          color: eink || contrast ? Colors.black : scheme.onPrimaryContainer,
        ),
      ),
    );
    final cover = ClipOval(
      child: SizedBox.square(
        dimension: 42,
        child: RotationTransition(
          turns: _rotation,
          child: widget.cover.isEmpty
              ? placeholder
              : CachedNetworkImage(
                  imageUrl: widget.cover,
                  cacheManager: PosterCache.instance,
                  fit: BoxFit.cover,
                  memCacheWidth: (42 * MediaQuery.devicePixelRatioOf(context))
                      .ceil(),
                  fadeInDuration: Duration.zero,
                  placeholder: (_, _) => placeholder,
                  errorWidget: (_, _, _) => placeholder,
                  color: dark ? const Color(0x33000000) : null,
                  colorBlendMode: BlendMode.darken,
                ),
        ),
      ),
    );
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: background),
      // 官方用 TransitionDrawable 做 300ms 交叉淡入；夜间/墨水屏保持瞬切。
      duration: _reducedMotion || dark
          ? Duration.zero
          : const Duration(milliseconds: 300),
      builder: (context, color, child) {
        final tint = color ?? background;
        return Material(
          color: tint.withValues(alpha: tint.a * fade),
          shape: StadiumBorder(
            side: eink
                ? const BorderSide()
                : BorderSide(
                    color: Colors.white.withValues(
                      alpha: (contrast ? 1 : .20) * fade,
                    ),
                    width: contrast ? 1.5 : .75,
                  ),
          ),
          animationDuration: Duration.zero,
          child: child,
        );
      },
      child: Row(
        children: [
          const SizedBox(width: 4),
          _button(
            key: ValueKey("${widget.keyPrefix}-open"),
            label: player ? '全屏朗读 ${widget.title}' : '打开听书：${widget.title}',
            width: 42,
            onTap: player ? widget.onExpand : widget.onOpen,
            onLongPress: player ? widget.onOpen : widget.onExpand,
            longPressHint: player ? '返回书页' : '全屏朗读',
            child: Opacity(opacity: fade, child: cover),
          ),
          SizedBox(width: more == null ? 8 : 2),
          _button(
            key: ValueKey("${widget.keyPrefix}-toggle"),
            label: widget.loading
                ? '\u6b63\u5728\u52a0\u8f7d'
                : widget.playing
                ? '\u6682\u505c\u64ad\u653e'
                : '\u7ee7\u7eed\u64ad\u653e',
            width: 32,
            // Buffering keeps the button live, as on the listening page.
            onTap: widget.canToggle ? widget.onToggle : null,
            entrance: _showPlay,
            child: SizedBox.square(
              dimension: 32,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (hasPlate)
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(
                          alpha: .92 * controlFade,
                        ),
                        shape: BoxShape.circle,
                      ),
                      child: const SizedBox.square(dimension: 31),
                    ),
                  // Official LOADING keeps the icon and swaps the ring for a
                  // rotating white sweep (`fa3/a.java:48-58`). The ring frame
                  // is not faded on close (`pn2/b0.java:288-314`).
                  if (widget.loading)
                    LoadingRing(
                      color: ringInk,
                      animate:
                          !_reducedMotion &&
                          _active &&
                          widget.visible &&
                          !_closing,
                    )
                  else
                    ListenableBuilder(
                      listenable: widget.progress,
                      builder: (context, _) {
                        final value = widget.readProgress();
                        return CustomPaint(
                          size: const Size.square(32),
                          painter: RingPainter(
                            progress: value.isFinite
                                ? value.clamp(0.0, 1.0)
                                : 0,
                            color: ringInk,
                          ),
                        );
                      },
                    ),
                  CustomPaint(
                    size: const Size.square(16),
                    painter: widget.playing
                        ? PauseGlyph(controlInk)
                        : PlayGlyph(controlInk),
                  ),
                ],
              ),
            ),
          ),
          if (more != null) ...[
            const SizedBox(width: 2),
            _button(
              key: ValueKey("${widget.keyPrefix}-more"),
              label: '更多选项',
              width: 36,
              onTap: widget.canMore ? more : null,
              child: CustomPaint(
                size: const Size.square(16),
                painter: MoreGlyph(
                  widget.canMore
                      ? controlInk
                      : controlInk.withValues(alpha: controlInk.a * .45),
                ),
              ),
            ),
            const SizedBox(width: 2),
          ] else
            const SizedBox(width: 6),
          _button(
            key: ValueKey("${widget.keyPrefix}-close"),
            label: '\u5173\u95ed\u64ad\u653e',
            width: 36,
            onTap: _close,
            entrance: _showClose,
            // Official swaps `cav` for the 16dp `alh` cross in code.
            child: Opacity(
              opacity: controlFade,
              child: CustomPaint(
                size: const Size.square(16),
                painter: CloseGlyph(ink),
              ),
            ),
          ),
          SizedBox(width: more == null ? 6 : 2),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.inReaderMenu) return _readerMenuPlayer();
    final media = MediaQuery.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        // Rest rect: 1dp inset on each side (still respecting safe areas),
        // 142dp from the top, bottom margin = 18 + bottom safe area / IME.
        final left = math.max(1.0, media.viewPadding.left);
        final right = width - math.max(1.0, media.viewPadding.right) - _width;
        final top = 142.0;
        final bottom =
            height -
            _height -
            18 -
            math.max(
              media.viewPadding.bottom + widget.bottomInset,
              media.viewInsets.bottom,
            );
        if (right < left || bottom < top) return const SizedBox.shrink();
        final rest = Offset(
          _right ? right : left,
          top + (bottom - top) * _vertical,
        );
        // While dragging the capsule may leave the rest rect: horizontally
        // -12dp..width+12dp (folding is off) and vertically the whole container.
        final dragLeft = -12.0;
        final dragRight = math.max(dragLeft, width + 12 - _width);
        final dragBottom = math.max(0.0, height - _height);
        Offset dragBounded(Offset value) => Offset(
          value.dx.clamp(dragLeft, dragRight),
          value.dy.clamp(0.0, dragBottom),
        );
        final position = _drag == null ? rest : dragBounded(_drag!);
        void snap() {
          final released = _drag ?? position;
          setState(() {
            _right = released.dx + _width / 2 >= width / 2;
            _vertical = bottom == top
                ? 1
                : ((released.dy - top) / (bottom - top)).clamp(0.0, 1.0);
            _drag = null;
          });
        }

        return Visibility(
          visible: widget.visible,
          maintainState: true,
          child: Stack(
            children: [
              AnimatedPositioned(
                duration: _drag != null || _reducedMotion
                    ? Duration.zero
                    : const Duration(milliseconds: 200),
                curve: const Cubic(0.445, 0.05, 0.55, 0.95),
                left: position.dx,
                top: position.dy,
                width: _width,
                height: _height,
                child: IgnorePointer(
                  ignoring: _closing,
                  child: GestureDetector(
                    // The pan target is the full 162dp slot from frame one.
                    // Only controls already revealed by the clip accept taps.
                    behavior: HitTestBehavior.translucent,
                    onPanStart: (_) => setState(() => _drag = position),
                    onPanUpdate: (details) => setState(() {
                      _drag = dragBounded((_drag ?? position) + details.delta);
                    }),
                    onPanEnd: (_) => snap(),
                    onPanCancel: snap,
                    child: _dismissal(),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _readerMenuPlayer() => Visibility(
    visible: widget.visible,
    maintainState: true,
    maintainSize: true,
    maintainAnimation: true,
    child: SizedBox(
      width: _capsuleWidth,
      height: _height,
      child: IgnorePointer(ignoring: _closing, child: _dismissal()),
    ),
  );

  /// Official close (`pn2/b0.java:288-314`): 162→74dp over 300ms, always
  /// anchored to the left; the capsule fades its own parts inside.
  Widget _dismissal() => TweenAnimationBuilder<double>(
    tween: Tween(end: _closing ? 1 : 0),
    duration: _reducedMotion
        ? Duration.zero
        : const Duration(milliseconds: 300),
    builder: (context, value, child) {
      final shrink = const Cubic(0.25, 0.1, 0.25, 1.0).transform(value);
      return Align(
        alignment: Alignment.centerLeft,
        child: ClipRect(
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1 - shrink * (_capsuleWidth - 74) / _capsuleWidth,
            child: RepaintBoundary(
              child: Padding(
                // Leave a 12dp gutter on each side so the morph never
                // encroaches on the reader's adjacent listen button.
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: TweenAnimationBuilder<double>(
                  tween: Tween(end: widget.playing && !widget.loading ? 1 : 0),
                  duration: _reducedMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 260),
                  curve: Curves.easeInOutCubic,
                  builder: (context, state, child) {
                    // A brief squeeze marks a playback change, including a
                    // change from a headset. Never move the drag/tap targets.
                    final pulse = _reducedMotion || _closing
                        ? 0.0
                        : math.sin(math.pi * state);
                    return Transform.scale(
                      scaleX: 1 + .035 * pulse,
                      scaleY: 1 - .055 * pulse,
                      transformHitTests: false,
                      child: child,
                    );
                  },
                  child: ClipRRect(
                    key: ValueKey('${widget.keyPrefix}-island'),
                    clipper: _IslandEdge(_reveal, shrink),
                    child: _capsule(context, closeProgress: value),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Grow the rounded edge away from the cover. Only the clip changes during
/// arrival, so the image, progress ring and buttons retain their layout.
class _IslandEdge extends CustomClipper<RRect> {
  _IslandEdge(this.reveal, this.shrink) : super(reclip: reveal);

  final Animation<double> reveal;
  final double shrink;

  @override
  RRect getClip(Size size) {
    final t = Curves.easeOutCubic.transform(reveal.value) * (1 - shrink);
    final width = size.height + (size.width - size.height) * t;
    return RRect.fromLTRBR(
      0,
      0,
      width,
      size.height,
      Radius.circular(size.height / 2),
    );
  }

  @override
  bool shouldReclip(_IslandEdge oldClipper) =>
      oldClipper.reveal != reveal || oldClipper.shrink != shrink;
}
