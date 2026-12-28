import 'dart:ui' as ui;

import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/reader_preferences.dart';
import 'package:fqapp/widgets/reader/reader_chapter_layout.dart';
import 'package:fqapp/widgets/reader/reader_paged_view.dart';
import 'package:fqapp/widgets/reader/reader_text_selection.dart';

const _prefs = ReaderPreferences(
  fontSize: 18,
  lineHeight: 1.4,
  paragraphSpacing: 2,
  columnMode: ReaderColumnMode.single,
);
ReaderLayoutSpec _spec(ReaderPreferences preferences) => ReaderLayoutSpec(
  viewport: Size(
    preferences.columnMode == ReaderColumnMode.dual ? 720 : 340,
    517,
  ),
  textScaler: TextScaler.noScaling,
  preferences: preferences,
  fontFamily: null,
);
final _content = ChapterContent(
  blocks: [
    for (var i = 0; i < 80; i++) ChapterParagraph('长短不同的段落。' * (i % 8 + 1)),
  ],
);
ReaderChapterLayout _layout(ReaderPreferences prefs) =>
    ReaderChapterLayout(title: '第一章', content: _content, spec: _spec(prefs));
Object _breaks(ReaderTextPage p) => [
  for (final f in p.fragments)
    (f.column, f.start, f.end, f.firstLine, f.lastLine),
];
Object _positions(ReaderTextPage p) => [
  for (final f in p.fragments) (f.top, f.lineGap, f.displayHeight),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('旧设置默认开启，关闭后独立保存并可随样式导入', () async {
    SharedPreferences.setMockInitialValues({});
    final old = await ReaderPreferences.load();
    expect(old.bottomJustify, isTrue);
    final off = old.withBottomJustify(false);
    await off.save();
    expect((await ReaderPreferences.load()).bottomJustify, isFalse);
    expect(ReaderPreferences.fromJson(off.toJson()).bottomJustify, isFalse);
    expect(old.bottomJustify, isTrue);
    expect(_spec(old), isNot(_spec(off)));
  });
  for (final mode in [ReaderColumnMode.single, ReaderColumnMode.dual]) {
    test('$mode 各栏独立填满，保留首行、标题、章末和全部分页边界', () {
      final prefs = _prefs.copyWith(columnMode: mode);
      final layout = _layout(prefs);
      final original = _layout(prefs.withBottomJustify(false));
      expect(layout.spec.columns, mode == ReaderColumnMode.single ? 1 : 2);
      expect(layout.pages.map(_breaks), original.pages.map(_breaks));
      var adjusted = 0;
      for (var i = 0; i < layout.pages.length; i++) {
        final page = layout.pages[i];
        for (var col = 0; col < layout.spec.columns; col++) {
          final before = original.pages[i].fragments
              .where((f) => f.column == col)
              .toList();
          final after = page.fragments.where((f) => f.column == col).toList();
          if (after.isEmpty) continue;
          expect(after.first.top, before.first.top);
          if (after.first.block.isTitle) expect(after.first.lineGap, 0);
          final last = after.last;
          if (i == layout.pages.length - 1 &&
              col == page.fragments.last.column) {
            expect(last.top, before.last.top);
            expect(last.displayHeight, before.last.height);
            continue;
          }
          expect(
            last.top + last.displayHeight,
            closeTo(layout.spec.pageHeight, .001),
          );
          if (before.last.top + before.last.height <
              layout.spec.pageHeight - .01) {
            adjusted++;
          }
        }
      }
      expect(adjusted, greaterThan(3));
    });
  }
  test('滚动、竖排、强制分页和图文混排不拉伸', () {
    for (final p in [
      _prefs.copyWith(pageMode: ReaderPageMode.scroll),
      _prefs.copyWith(textLayoutMode: ReaderTextLayoutMode.vertical),
    ]) {
      expect(p.supportsBottomJustify, isFalse);
      expect(
        _layout(p).pages.map(_positions),
        _layout(p.withBottomJustify(false)).pages.map(_positions),
      );
    }
    final layout = _layout(_prefs);
    final anchored = layout.withPageStartAt(
      layout.pages.first.fragments[2].start,
    );
    expect(anchored.pages.first.height, lessThan(layout.spec.pageHeight));
    expect(anchored.pages.first.fragments.every((f) => f.lineGap == 0), isTrue);
    final mixed = ReaderChapterLayout(
      title: '',
      spec: _spec(_prefs),
      content: ChapterContent(
        blocks: [
          const ChapterImage(url: 'cover'),
          ChapterParagraph('正文' * 800),
        ],
      ),
    );
    expect(mixed.pages.first.fragments.any((f) => f.block.isImage), isTrue);
    expect(mixed.pages.first.fragments.every((f) => f.lineGap == 0), isTrue);
  });
  test('首屏预排与完成后的排版相同，切换颜色保留行坐标', () {
    final builder = ReaderChapterLayoutBuilder(
      title: '第一章',
      content: _content,
      spec: _spec(_prefs),
    );
    while (builder.completedFirstPage == null && !builder.isDone) {
      builder.step(maxElements: 1);
    }
    expect(builder.isDone, isFalse);
    final first = builder.completedFirstPage!;
    builder.measureAll();
    final layout = builder.result!;
    expect(_positions(first), _positions(layout.pages.first));
    final styled = layout.withVisualSpec(
      _spec(_prefs.copyWith(themePreset: ReaderThemePreset.dark)),
    );
    expect(styled.pages.map(_positions), layout.pages.map(_positions));
  });
  testWidgets('跨页长段只挂载一个选区层，末行选字、手柄与朗读底色跟随文字', (tester) async {
    final spec = _spec(_prefs);
    final layout = ReaderChapterLayout(
      title: '',
      spec: spec,
      content: ChapterContent(blocks: [ChapterParagraph('长段落示例' * 1200)]),
    );
    final page = layout.pages[1];
    final f = page.fragments.single;
    expect(f.firstLine, greaterThan(0));
    expect(f.lineGap, greaterThan(0));
    final line = f.block.lines[f.lastLine];
    final prev = f.block.lines[f.lastLine - 1];
    final geometry = ReaderSelectionGeometry();
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: key,
            child: SizedBox.fromSize(
              size: spec.viewport,
              child: ReaderPageContent(
                page: page,
                spec: spec,
                selectionScope: ReaderSelectionScope(
                  geometry: geometry,
                  washColor: const Color(0xff00ff00),
                  handleColor: Colors.black,
                  underlineColor: Colors.black,
                  narrationColor: const Color(0xffff0000),
                ),
                selection: ReaderTextSelection(
                  start: f.block.start + line.start,
                  end: f.block.start + line.end,
                ),
                narrationRange: (
                  f.block.start + prev.start,
                  f.block.start + prev.end,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(ReaderBlockMarkLayer), findsOneWidget);
    final entry = geometry.entryFor(f.block.index)!;
    final bottom = spec.pagePadding + spec.pageHeight;
    final point = Offset(spec.paddingLeft + 38, bottom - line.height / 2);
    expect(
      geometry.chapterOffsetAt(point),
      inInclusiveRange(
        f.block.start + line.start,
        f.block.start + line.end - 1,
      ),
    );
    expect(
      entry.globalAnchor(Offset(0, line.bottom), line).dy,
      closeTo(bottom, .01),
    );
    expect(
      entry.sourcePoint(point).dy,
      closeTo(line.bottom - line.height / 2, .01),
    );
    final boundary =
        key.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final pixels = await tester.runAsync(() async {
      final image = await boundary.toImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      image.dispose();
      return data!;
    });
    int lastRow(int channel) {
      for (int i = pixels!.lengthInBytes - 4; i >= 0; i -= 4) {
        if (pixels.getUint8(i + channel) > 240 &&
            pixels.getUint8(i + 1 - channel) < 15) {
          return i ~/ 4 ~/ spec.viewport.width.toInt();
        }
      }
      return -1;
    }

    expect(lastRow(1), closeTo(bottom, 5));
    expect(lastRow(0), closeTo(bottom - line.height - f.lineGap, 5));
  });

  test('负行距保留原始字形和布局', () {
    final tight = _prefs.copyWith(lineHeight: .8);
    expect(
      _layout(tight).pages.map(_positions),
      _layout(tight.withBottomJustify(false)).pages.map(_positions),
    );
  });

  testWidgets('独立合成的段评气泡可点击且保留段落首行', (tester) async {
    final spec = _spec(_prefs);
    var taps = 0;
    const bubble = ValueKey('bubble');
    final layout = ReaderChapterLayout(
      title: '',
      spec: spec,
      content: ChapterContent(
        blocks: [ChapterParagraph('行文示例' * 53), ChapterParagraph('后续段落' * 80)],
      ),
      ordinalParagraphIdeas: true,
      paragraphBubbles: const {0: 1},
      bubbleBuilder: (_, _, _) => RepaintBoundary(
        child: GestureDetector(
          key: bubble,
          behavior: HitTestBehavior.opaque,
          onTap: () => taps++,
          child: const SizedBox.square(dimension: 24),
        ),
      ),
    );
    final page = layout.pages.first;
    final f = page.fragments.firstWhere((f) => f.block.bubbleCount != null);
    expect(f.lineGap, greaterThan(0));
    expect(f.lastLine, f.block.lines.length - 1);
    final key = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: key,
            child: SizedBox.fromSize(
              size: spec.viewport,
              child: ReaderPageContent(page: page, spec: spec),
            ),
          ),
        ),
      ),
    );
    final center = tester
        .getCenter(find.byKey(bubble))
        .translate(0, f.shiftForLine(f.lastLine));
    await tester.tapAt(center);
    expect(taps, 1);
    final boundary =
        key.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final ink = await tester.runAsync(() async {
      final image = await boundary.toImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final y =
          (spec.pagePadding + f.top + f.block.lines[f.firstLine].height / 2)
              .round();
      final count = [
        for (int x = 0; x < image.width; x++)
          if (data!.getUint8(4 * (image.width * y + x) + 3) > 128) x,
      ].length;
      image.dispose();
      return count;
    });
    expect(ink, greaterThan(10));
  });
}
