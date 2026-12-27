import 'dart:async';
import 'dart:math' as math;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import '../expressive/expressive_motion.dart';

import '../../services/app_theme.dart';
import '../../services/audio_page_theme.dart';
import '../../services/book_cover_preferences.dart';
import '../../services/poster_cache.dart';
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

class _AudioFloatingPlayerState extends State<AudioFloatingPlayer> {
  static const _width = 162.0;
  double get _capsuleWidth =>
      widget.inReaderMenu && widget.onMore != null ? 182.0 : _width;
  static const _height = 50.0;
  Color _background = const Color(0xFC666666);
  bool _right = false;
  double _vertical = 1;
  Offset? _drag;
  bool _closing = false;
  Timer? _closeTimer;
  bool _systemReducedMotion = false;
  bool get _eink => widget.monochrome || einkModeNotifier.value;
  bool get _reducedMotion => _systemReducedMotion || _eink;
  @override
  void initState() {
    super.initState();
    einkModeNotifier.addListener(_motionChanged);
  }

  bool _offlineOnly = true;

  void _motionChanged() {
    setState(() {});
  }

  Future<void> _loadColor() async {
    final cover = widget.cover;
    // 官方 GlobalPlayerView 取 Palette swatch 的色相，再套固定的饱和度/明度。
    final hue = await fetchCoverPaletteHue(cover);
    if (!mounted || widget.cover != cover) return;
    setState(() {
      _background = hue == null
          ? const Color(0xFC666666)
          : HSVColor.fromAHSV(252 / 255, hue, 0.23, 0.54).toColor();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final offlineOnly = BookCoverScope.of(context).offlineOnly;
    if (_offlineOnly && !offlineOnly) unawaited(_loadColor());
    _offlineOnly = offlineOnly;
    final media = MediaQuery.of(context);
    _systemReducedMotion =
        media.disableAnimations || media.accessibleNavigation;
  }

  @override
  void didUpdateWidget(AudioFloatingPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cover != widget.cover) {
      _background = const Color(0xFC666666);
      if (!_offlineOnly) unawaited(_loadColor());
    }
  }

  void _close() {
    if (_closing) return;
    if (_reducedMotion) {
      widget.onClose();
      return;
    }
    setState(() => _closing = true);
    // A route may hide/mute the widget during the dismissal animation.
    _closeTimer = Timer(const Duration(milliseconds: 300), () {
      _closeTimer = null;
      widget.onClose();
    });
  }

  @override
  void dispose() {
    einkModeNotifier.removeListener(_motionChanged);
    if (_closeTimer != null) {
      _closeTimer!.cancel();
      // Returning the menu's borrowed view must not cancel a requested stop.
      widget.onClose();
    }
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
    required Widget child,
  }) => Semantics(
    key: key,
    container: true,
    button: true,
    enabled: onTap != null,
    label: label,
    onLongPressHint: onLongPress == null ? null : longPressHint,
    onLongPress: onLongPress,
    onTap: onTap,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      excludeFromSemantics: true,
      onLongPress: onLongPress,
      onTap: onTap,
      child: SizedBox(
        width: width,
        height: _height,
        child: Center(child: ExcludeSemantics(child: child)),
      ),
    ),
  );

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
    final background = eink
        ? Colors.white
        : dark
        ? const Color(0xFB4A4A4A)
        : _background;
    final ink = eink
        ? Colors.black
        : const Color(0xFFF6F6F6).withValues(alpha: dark ? 0.8 : 1);
    final controlInk = (player ? Colors.black87 : ink).withValues(
      alpha: ink.a * controlFade,
    );
    // Official skin_loading_book_cover_light: a flat grey cover, no glyph.
    final placeholder = ColoredBox(
      color: dark ? const Color(0xFF3A3A3A) : const Color(0xFFE8E8E8),
      child: widget.onExpand == null
          ? null
          : Center(
              child: Icon(
                Icons.graphic_eq,
                size: 22,
                color: dark ? Colors.white : Colors.black87,
              ),
            ),
    );
    final cover = ClipOval(
      child: SizedBox.square(
        dimension: 42,
        child: _RotatingCover(
          animate:
              widget.visible &&
              widget.playing &&
              !widget.loading &&
              !_reducedMotion &&
              !_closing,
          child: widget.cover.isEmpty
              ? placeholder
              : ColoredBox(
                  color: placeholder.color,
                  // A square inscribed in the disc keeps all four corners
                  // visible at every rotation, including square album art.
                  child: FractionallySizedBox(
                    widthFactor: math.sqrt1_2,
                    heightFactor: math.sqrt1_2,
                    child: CachedNetworkImage(
                      key: ValueKey(_offlineOnly),
                      imageUrl: widget.cover,
                      cacheManager: PosterCache.instance,
                      httpHeaders: PosterCacheFileService.coverHeaders,
                      fit: BoxFit.contain,
                      memCacheWidth:
                          (42 * MediaQuery.devicePixelRatioOf(context)).ceil(),
                      fadeInDuration: Duration.zero,
                      placeholder: (_, _) => placeholder,
                      errorWidget: (_, _, _) => placeholder,
                      color: dark ? const Color(0x33000000) : null,
                      colorBlendMode: BlendMode.darken,
                    ),
                  ),
                ),
        ),
      ),
    );
    return TweenAnimationBuilder<Color?>(
      tween: ColorTween(end: background),
      // 官方用 TransitionDrawable 做 300ms 交叉淡入；夜间/墨水屏保持瞬切。
      duration: eink || dark
          ? Duration.zero
          : const Duration(milliseconds: 300),
      builder: (context, color, child) {
        final tint = color ?? background;
        return Material(
          color: tint.withValues(alpha: tint.a * fade),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
            side: eink ? const BorderSide() : BorderSide.none,
          ),
          clipBehavior: Clip.antiAlias,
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
            child: SizedBox.square(
              dimension: 32,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (player)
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
                    LoadingRing(color: ink, animate: !_reducedMotion)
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
                            color: ink,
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
    final expressive = expressiveControls(context) && !_reducedMotion;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        final wide = expressive && width - media.viewPadding.horizontal >= 332;
        final barWidth = wide ? 316.0 : _width;
        // Rest rect: 1dp inset on each side (still respecting safe areas),
        // 142dp from the top, bottom margin = 18 + bottom safe area / IME.
        final left = math.max(1.0, media.viewPadding.left);
        final right = width - math.max(1.0, media.viewPadding.right) - barWidth;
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
        final dragRight = math.max(dragLeft, width + 12 - barWidth);
        final dragBottom = math.max(0.0, height - _height);
        Offset dragBounded(Offset value) => Offset(
          value.dx.clamp(dragLeft, dragRight),
          value.dy.clamp(0.0, dragBottom),
        );
        final position = _drag == null ? rest : dragBounded(_drag!);
        void snap() {
          final released = _drag ?? position;
          setState(() {
            _right = released.dx + barWidth / 2 >= width / 2;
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
                width: barWidth,
                height: _height,
                child: IgnorePointer(
                  ignoring: _closing,
                  child: GestureDetector(
                    onPanStart: (_) => setState(() => _drag = position),
                    onPanUpdate: (details) => setState(() {
                      _drag = dragBounded((_drag ?? position) + details.delta);
                    }),
                    onPanEnd: (_) => snap(),
                    onPanCancel: snap,
                    child: wide ? _nowPlaying(context) : _dismissal(),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _nowPlaying(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final expand = widget.onExpand;
    return AnimatedOpacity(
      duration: const Duration(milliseconds: 200),
      opacity: _closing ? 0 : 1,
      child: Material(
        elevation: 4,
        color: colors.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(widget.playing ? 18 : 25),
        clipBehavior: Clip.antiAlias,
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                key: ValueKey('${widget.keyPrefix}-open'),
                onTap: expand ?? widget.onOpen,
                onLongPress: expand == null ? null : widget.onOpen,
                child: Padding(
                  padding: const EdgeInsets.only(left: 6, right: 10),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: SizedBox.square(
                          dimension: 38,
                          child: widget.cover.isEmpty
                              ? const Icon(Icons.graphic_eq)
                              : CachedNetworkImage(
                                  imageUrl: widget.cover,
                                  cacheManager: PosterCache.instance,
                                  fit: BoxFit.cover,
                                  memCacheWidth: 112,
                                  errorWidget: (_, _, _) =>
                                      const Icon(Icons.graphic_eq),
                                ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              // Leave room for the gap and progress track in the 50dp bar.
                              textScaler: MediaQuery.textScalerOf(
                                context,
                              ).clamp(maxScaleFactor: 2),
                              style: Theme.of(context).textTheme.labelLarge,
                            ),
                            const SizedBox(height: 5),
                            ListenableBuilder(
                              listenable: widget.progress,
                              builder: (context, _) => LinearProgressIndicator(
                                value: widget.readProgress().clamp(0.0, 1.0),
                                minHeight: 3,
                                borderRadius: BorderRadius.circular(3),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            IconButton.filled(
              key: ValueKey('${widget.keyPrefix}-toggle'),
              tooltip: widget.loading
                  ? '正在加载'
                  : widget.playing
                  ? '暂停播放'
                  : '继续播放',
              onPressed: widget.canToggle ? widget.onToggle : null,
              style: IconButton.styleFrom(
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(widget.playing ? 12 : 24),
                ),
              ),
              icon: AnimatedSwitcher(
                duration: const Duration(milliseconds: 220),
                child: widget.loading
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(
                        widget.playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        key: ValueKey(widget.playing),
                      ),
              ),
            ),
            IconButton(
              key: ValueKey('${widget.keyPrefix}-close'),
              tooltip: '关闭播放',
              onPressed: _close,
              icon: const Icon(Icons.close_rounded, size: 19),
            ),
          ],
        ),
      ),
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
    duration: const Duration(milliseconds: 300),
    builder: (context, value, child) {
      final shrink = const Cubic(0.25, 0.1, 0.25, 1.0).transform(value);
      return Align(
        alignment: Alignment.centerLeft,
        child: ClipRect(
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1 - shrink * (_width - 74) / _width,
            child: RepaintBoundary(
              child: Padding(
                // The four-control reader variant keeps the official 138dp
                // content footprint instead of growing toward the right-hand
                // f7s listen button.
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: _capsule(context, closeProgress: value),
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// The wide now-playing bar has a static cover and must not schedule frames.
class _RotatingCover extends StatefulWidget {
  const _RotatingCover({required this.animate, required this.child});
  final bool animate;
  final Widget child;

  @override
  State<_RotatingCover> createState() => _RotatingCoverState();
}

class _RotatingCoverState extends State<_RotatingCover>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final _rotation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 10),
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncRotation(WidgetsBinding.instance.lifecycleState);
  }

  @override
  void didUpdateWidget(_RotatingCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncRotation(WidgetsBinding.instance.lifecycleState);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _syncRotation(state);

  void _syncRotation(AppLifecycleState? state) {
    final run =
        widget.animate && (state == null || state == AppLifecycleState.resumed);
    if (_rotation.isAnimating == run) return;
    if (run) {
      _rotation.repeat();
    } else {
      _rotation.stop();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _rotation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      RotationTransition(turns: _rotation, child: widget.child);
}
