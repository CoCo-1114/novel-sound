import 'dart:async';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;

import '../../services/audio_page_theme.dart';
import '../../services/app_style_tokens.dart';
import '../../services/resume_settings.dart';
import '../shelf/shelf_cover_image.dart';
import 'home_design.dart';
import 'home_reading_row.dart';

/// Low saturation artwork colors with readable text in either appearance.
@visibleForTesting
({Color background, Color foreground, Color accent}) resumeTintColors(
  Color seed, {
  required bool dark,
}) {
  final hue = HSLColor.fromColor(seed).hue;
  return (
    background: HSLColor.fromAHSL(1, hue, .21, dark ? .17 : .93).toColor(),
    foreground: dark ? const Color(0xFFF5F5F5) : const Color(0xFF202124),
    accent: HSLColor.fromAHSL(1, hue, .36, dark ? .78 : .28).toColor(),
  );
}

/// Presentation only: placement, dragging and expiry belong to the home overlay.
class ResumeCard extends StatefulWidget {
  static const double _progressHeight = 16;
  static const double bookmarkHeight = 12 + 54 + 5 + _progressHeight;

  const ResumeCard({
    super.key,
    required this.now,
    required this.style,
    required this.onOpen,
    required this.onDismiss,
  });

  final ReadingNow now;
  final ResumeStyle style;
  final VoidCallback onOpen;
  final VoidCallback onDismiss;

  @override
  State<ResumeCard> createState() => _ResumeCardState();
}

class _ResumeCardState extends State<ResumeCard> {
  static const _coverWidth = 36.0;
  Future<Color?>? _coverColor;
  static final _colors = <String, Future<Color?>>{};
  String? _source;

  void _updateColor(bool disabled) {
    final artwork = widget.style == ResumeStyle.tinted && !disabled
        ? ShelfCoverImage.tintArtwork(context, widget.now.item, _coverWidth)
        : null;
    final source = artwork?.decoded?.url ?? artwork?.source;
    if (source == _source) return;
    _source = source;
    _coverColor = source == null || source.isEmpty
        ? null
        : _cachedColor(source, artwork?.decoded);
  }

  Future<Color?> _cachedColor(String cover, ImageProvider? decoded) {
    final existing = _colors.remove(cover);
    if (existing != null) {
      _colors[cover] = existing;
      return existing;
    }
    if (_colors.length >= 32) _colors.remove(_colors.keys.first);
    // Share in-flight work, but allow a later visit to retry after a
    // temporary download failure or a change in network policy.
    final pending = _colors[cover] = _loadColor(cover, decoded);
    pending.then((color) {
      if (color == null && identical(_colors[cover], pending)) {
        _colors.remove(cover);
      }
    });
    return pending;
  }

  // Read the same decoded frame as ShelfCoverImage. Do not download or
  // execute the source's image rule twice just to derive the card color.
  Future<Color?> _frameColor(ImageProvider provider) async {
    final stream = provider.resolve(createLocalImageConfiguration(context));
    final frame = Completer<ImageInfo>();
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        frame.complete(info);
      },
      onError: (error, stack) {
        stream.removeListener(listener);
        frame.completeError(error, stack);
      },
    );
    stream.addListener(listener);
    final info = await frame.future;
    try {
      final bytes = await info.image.toByteData(
        format: ImageByteFormat.rawRgba,
      );
      return bytes == null
          ? null
          : AudioPageTheme.dominantFromRgba(bytes.buffer.asUint8List());
    } finally {
      info.dispose();
    }
  }

  Future<Color?> _loadColor(String cover, ImageProvider? decoded) async {
    if (cover.trim().isEmpty) return null;
    try {
      if (decoded != null) return await _frameColor(decoded);
      if (isRemoteCover(cover)) return await fetchCoverDominant(cover);
      // Local artwork may be a missing file, SVG or imported document.
      if (!RegExp(
        r'\.(png|jpe?g|webp|gif|bmp|heic|heif|avif)$',
        caseSensitive: false,
      ).hasMatch(cover)) {
        return null;
      }
      final file = cover.toLowerCase().startsWith('file://')
          ? File.fromUri(Uri.parse(cover))
          : File(cover);
      if (await file.length() > 12 * 1024 * 1024) return null;
      return await coverDominantColor(await file.readAsBytes());
    } catch (_) {
      return null;
    }
  }

  int get _percent => (widget.now.progress.clamp(0.0, 1.0) * 100).round();

  Widget _cover(double width, double height) => ExcludeSemantics(
    child: ShelfCoverImage(
      item: widget.now.item,
      width: width,
      height: height,
      radius: 5,
    ),
  );

  @override
  Widget build(BuildContext context) {
    if (widget.style == ResumeStyle.off || widget.style == ResumeStyle.banner) {
      return const SizedBox.shrink();
    }
    final palette = HomePalette.of(context);
    final highContrast = palette.eink || MediaQuery.highContrastOf(context);
    _updateColor(highContrast);
    return FutureBuilder<Color?>(
      key: ValueKey(_source),
      future: _coverColor,
      builder: (context, snapshot) {
        final colors = resumeTintColors(
          snapshot.data ?? palette.accentFill,
          dark: palette.dark,
        );
        final tinted = widget.style == ResumeStyle.tinted && !highContrast;
        final background = tinted ? colors.background : palette.surface;
        final ink = tinted
            ? colors.foreground
            : highContrast
            ? palette.ink
            : background.computeLuminance() > .35
            ? const Color(0xFF202124)
            : const Color(0xFFF5F5F5);
        final accent = highContrast ? palette.ink : colors.accent;
        final radius = BorderRadius.circular(
          widget.style == ResumeStyle.capsule
              ? 32
              : AppStyleTokens.of(context).panelRadius,
        );
        final content = widget.style == ResumeStyle.bookmark
            ? _bookmark(ink)
            : _horizontal(ink, accent, palette);
        return Semantics(
          container: true,
          button: true,
          excludeSemantics: true,
          label: [
            widget.now.verb,
            widget.now.item.title,
            widget.now.detail,
            if (widget.now.progressKnown && !widget.now.detailIsProgress)
              '$_percent%',
          ].join('，'),
          onTap: widget.onOpen,
          onLongPress: widget.onDismiss,
          customSemanticsActions: {
            const CustomSemanticsAction(label: '隐藏继续阅读'): widget.onDismiss,
          },
          child: Material(
            color: background,
            elevation: highContrast ? 0 : 7,
            shadowColor: Colors.black.withValues(alpha: .18),
            shape: RoundedRectangleBorder(
              borderRadius: radius,
              side: BorderSide(
                color: highContrast ? ink : ink.withValues(alpha: .10),
                width: highContrast ? 1.2 : .6,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: widget.onOpen,
              onLongPress: widget.onDismiss,
              excludeFromSemantics: true,
              child: content,
            ),
          ),
        );
      },
    );
  }

  Widget _bookmark(Color ink) => SizedBox(
    width: 56,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _cover(42, 54),
          if (widget.now.progressKnown) ...[
            const SizedBox(height: 5),
            SizedBox(
              height: ResumeCard._progressHeight,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  '$_percent%',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: ink,
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    ),
  );

  Widget _horizontal(Color ink, Color accent, HomePalette palette) {
    final capsule = widget.style == ResumeStyle.capsule;
    final player = widget.style == ResumeStyle.player;
    return LayoutBuilder(
      builder: (context, constraints) {
        // AnimatedPositioned can still be at bookmark width on expansion.
        if (constraints.maxWidth < 180) {
          return Center(child: _cover(_coverWidth, 48));
        }
        final compact =
            constraints.maxWidth < 280 ||
            MediaQuery.textScalerOf(context).scale(13) > 19;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                12,
                capsule ? 8 : 12,
                player ? 2 : 12,
                capsule ? 8 : 12,
              ),
              child: Row(
                children: [
                  _cover(capsule ? 25 : _coverWidth, capsule ? 32 : 48),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.now.item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: capsule ? 13 : 14,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                        if (!capsule) ...[
                          const SizedBox(height: 5),
                          Text(
                            '${widget.now.detail}${player && widget.now.progressKnown && !widget.now.detailIsProgress ? ' · $_percent%' : ''}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: ink.withValues(
                                alpha: palette.eink ? 1 : .75,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (player)
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: accent,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.play_arrow_rounded,
                        size: 24,
                        color: accent.computeLuminance() > .35
                            ? Colors.black
                            : Colors.white,
                      ),
                    )
                  else if (capsule && compact)
                    Icon(Icons.arrow_forward_rounded, size: 18, color: accent)
                  else if (capsule)
                    Text(
                      widget.now.item.kind == 'audio' ? '续听 ›' : '阅读 ›',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: accent,
                      ),
                    )
                  else
                    Container(
                      padding: EdgeInsets.symmetric(
                        horizontal: compact ? 9 : 13,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: accent,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: compact
                          ? Icon(
                              Icons.arrow_forward_rounded,
                              size: 18,
                              color: accent.computeLuminance() > .35
                                  ? Colors.black
                                  : Colors.white,
                            )
                          : Text(
                              widget.now.item.kind == 'audio' ? '续听' : '续读',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: accent.computeLuminance() > .35
                                    ? Colors.black
                                    : Colors.white,
                              ),
                            ),
                    ),
                  if (player)
                    IconButton(
                      onPressed: widget.onDismiss,
                      tooltip: '隐藏继续阅读',
                      icon: Icon(Icons.close_rounded, size: 17, color: ink),
                      constraints: const BoxConstraints(
                        minWidth: 40,
                        minHeight: 48,
                      ),
                      padding: const EdgeInsets.all(8),
                    ),
                ],
              ),
            ),
            if (player && widget.now.progressKnown)
              ExcludeSemantics(
                child: LinearProgressIndicator(
                  value: widget.now.progress.clamp(0.0, 1.0),
                  minHeight: 2,
                  backgroundColor: ink.withValues(alpha: .08),
                  valueColor: AlwaysStoppedAnimation(accent),
                ),
              ),
          ],
        );
      },
    );
  }
}
