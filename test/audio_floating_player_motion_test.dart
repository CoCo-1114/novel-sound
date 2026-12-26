import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/book_cover_preferences.dart';
import 'package:fqapp/services/poster_cache.dart';
import 'package:fqapp/widgets/audio/audio_cover_card.dart';
import 'package:fqapp/widgets/audio/audio_floating_player.dart';

const _width = 162.0;
const _height = 50.0;
const _closeWidth = 74.0;
const _surface = Size(400, 800);

Finder get _pan => find.byWidgetPredicate(
  (widget) => widget is GestureDetector && widget.onPanStart != null,
);

AnimatedPositioned _positioned(WidgetTester tester) =>
    tester.widget<AnimatedPositioned>(find.byType(AnimatedPositioned));

Future<void> _pump(
  WidgetTester tester, {
  required List<int> closes,
  double bottomInset = 0,
  EdgeInsets viewPadding = EdgeInsets.zero,
  bool reduceMotion = false,
  String cover = '',
}) async {
  tester.view.physicalSize = _surface;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final position = ValueNotifier<Duration>(Duration.zero);
  addTearDown(position.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(viewPadding: viewPadding, disableAnimations: reduceMotion),
          child: Material(
            child: SizedBox.expand(
              child: AudioFloatingPlayer(
                title: 'test',
                cover: cover,
                progress: position,
                readProgress: () => 0,
                playing: false,
                loading: false,
                canToggle: true,
                visible: true,
                bottomInset: bottomInset,
                onOpen: () {},
                onToggle: () {},
                onClose: () => closes[0]++,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('rotating book cover fits entirely inside the disc', (
    tester,
  ) async {
    await _pump(tester, closes: [0], cover: 'https://example.invalid/book.png');
    final image = find.byType(CachedNetworkImage);
    final jacket = tester.widget<CachedNetworkImage>(image);
    expect(jacket.fit, BoxFit.contain);
    expect(jacket.httpHeaders, PosterCacheFileService.coverHeaders);
    final size = tester.getSize(image);
    final disc = tester.getSize(find.byType(ClipOval));
    expect(
      Offset(size.width, size.height).distance,
      closeTo(disc.width, 0.001),
    );
  });

  testWidgets(
    'a blocked book card retries when Wi-Fi returns without changing the file key',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      late ValueChanged<bool> changeWifi;
      final prefs = BookCoverPreferences(
        observeWifi: (callback) {
          changeWifi = callback;
          return () {};
        },
      );
      addTearDown(prefs.dispose);
      await prefs.save(const BookCoverOptions(wifiOnly: true));
      const url = 'https://example.invalid/portrait.jpg';
      await tester.pumpWidget(
        MaterialApp(
          home: BookCoverScope(
            notifier: prefs,
            child: const Center(
              child: SizedBox(
                width: 48,
                height: 64,
                child: AudioCoverImage(url: url),
              ),
            ),
          ),
        ),
      );
      final image = find.byType(CachedNetworkImage);
      final offline = tester.element(image);
      expect(
        tester.widget<CachedNetworkImage>(image).httpHeaders,
        PosterCacheFileService.coverHeaders,
      );
      changeWifi(true);
      await tester.pump();
      expect(tester.element(image), isNot(same(offline)));
      final online = tester.widget<CachedNetworkImage>(image);
      expect(online.imageUrl, url);
      expect(online.fit, BoxFit.contain);
      expect(online.cacheKey, isNull);
    },
  );

  testWidgets('rests at the bottom-left with a 1dp inset', (tester) async {
    final closes = <int>[0];
    await _pump(tester, closes: closes, bottomInset: 20);

    final placed = _positioned(tester);
    expect(placed.left, 1);
    expect(placed.top, _surface.height - _height - 18 - 20);
    expect(placed.width, _width);
    expect(placed.height, _height);
  });

  testWidgets('releasing on the right half snaps to the right edge', (
    tester,
  ) async {
    final closes = <int>[0];
    await _pump(tester, closes: closes);
    expect(_positioned(tester).left, 1);

    await tester.drag(_pan, const Offset(200, 0));
    await tester.pump(const Duration(milliseconds: 250));

    final placed = _positioned(tester);
    expect(placed.left, _surface.width - 1 - _width);
    expect(placed.top, _surface.height - _height - 18);
  });

  testWidgets('maximum dock gap clears both edges and yields to keyboard', (
    t,
  ) async {
    await _pump(
      t,
      closes: [0],
      bottomInset: 72 + 40,
      viewPadding: const EdgeInsets.only(bottom: 16),
    );
    final top = _surface.height - _height - 18 - 16 - 112;
    expect(_positioned(t).top, top);
    await t.drag(_pan, const Offset(200, 0));
    await t.pumpAndSettle();
    expect(_positioned(t).left, _surface.width - 1 - _width);
    expect(_positioned(t).top, top);
    t.view.viewInsets = const FakeViewPadding(bottom: 310);
    await t.pumpAndSettle();
    expect(_positioned(t).top, _surface.height - _height - 18 - 310);
    t.view.resetViewInsets();
    await t.pumpAndSettle();
    expect(_positioned(t).top, top);
  });

  testWidgets('releasing above the rest rect snaps back to 142dp', (
    tester,
  ) async {
    final closes = <int>[0];
    await _pump(tester, closes: closes);

    await tester.drag(_pan, const Offset(0, -800));
    await tester.pump(const Duration(milliseconds: 250));

    final placed = _positioned(tester);
    expect(placed.top, 142);
    expect(placed.left, 1);
  });

  testWidgets('drag may reach -12dp but the rest position never does', (
    tester,
  ) async {
    final closes = <int>[0];
    await _pump(tester, closes: closes);

    final gesture = await tester.startGesture(tester.getCenter(_pan));
    // The first move only crosses the drag threshold (onPanStart), so a
    // second move is what feeds the actual drag update.
    await gesture.moveBy(const Offset(-20, 0));
    await gesture.moveBy(const Offset(-400, 0));
    await tester.pump();
    expect(_positioned(tester).left, -12);

    await gesture.up();
    await tester.pump(const Duration(milliseconds: 250));
    expect(_positioned(tester).left, 1);
  });

  testWidgets('close shrinks anchored left and reports after 300ms', (
    tester,
  ) async {
    final closes = <int>[0];
    await _pump(tester, closes: closes);

    // Snap right first: a right-anchored shrink would be visible from here.
    await tester.drag(_pan, const Offset(200, 0));
    await tester.pump(const Duration(milliseconds: 250));
    expect(_positioned(tester).left, _surface.width - 1 - _width);

    await tester.tap(find.byKey(const ValueKey('audio-floating-close')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    expect(closes[0], 0);

    final shrinking = tester.widget<Align>(
      find
          .descendant(of: find.byType(ClipRect), matching: find.byType(Align))
          .first,
    );
    expect(shrinking.alignment, Alignment.centerLeft);

    await tester.pump(const Duration(milliseconds: 200));
    expect(closes[0], 1);
    final shrunk = tester.widget<Align>(
      find
          .descendant(of: find.byType(ClipRect), matching: find.byType(Align))
          .first,
    );
    expect(shrunk.widthFactor, closeTo(_closeWidth / _width, 0.001));
  });

  testWidgets('reduced motion closes immediately and snaps without animation', (
    tester,
  ) async {
    final closes = <int>[0];
    await _pump(tester, closes: closes, reduceMotion: true);
    expect(_positioned(tester).duration, Duration.zero);

    await tester.drag(_pan, const Offset(200, 0));
    await tester.pump();
    final placed = _positioned(tester);
    expect(placed.duration, Duration.zero);
    expect(placed.left, _surface.width - 1 - _width);

    await tester.tap(find.byKey(const ValueKey('audio-floating-close')));
    await tester.pump();
    expect(closes[0], 1);
  });
}
