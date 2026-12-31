import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/audio_preferences.dart';
import 'package:fqapp/services/book_epub_export.dart';
import 'package:fqapp/services/imported_book_store.dart';
import 'package:fqapp/services/legado_http_tts_store.dart';
import 'package:fqapp/widgets/reader/reader_epub_surface.dart';
import 'package:fqapp/widgets/reader/reader_listen_button.dart';
import 'package:fqapp/widgets/reader/settings/reader_settings_widgets.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fakes.dart';

void main() {
  tearDownAll(disposeReaderPortTestConfiguration);
  for (final mode in ['scroll', 'paged']) {
    for (final scenario in [
      (name: 'single tap', taps: 1, timeout: false),
      (name: 'repeated taps', taps: 2, timeout: false),
      (name: 'timeout retry', taps: 1, timeout: true),
    ]) {
      testWidgets(
        'Android EPUB $mode ${scenario.name} opens one listening source sheet',
        (tester) async {
          SharedPreferences.setMockInitialValues({
            'reader_page_mode': mode,
            'reader_scroll_chapter_mode': 'joined',
            'audio_listen_engine': 'http',
          });
          final prefs = AudioPreferences.instance;
          prefs.resetForTest();
          await prefs.load();
          addTearDown(prefs.resetForTest);
          final rules = LegadoHttpTtsStore.instance;
          rules.resetForTest();
          addTearDown(rules.resetForTest);

          final messenger = tester.binding.defaultBinaryMessenger;
          final commands = <Map>[];
          late MethodChannel channel;
          messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
            call,
          ) async {
            if (call.method == 'create') {
              final args = call.arguments as Map;
              channel = MethodChannel('fqapp/reader_epub/${args['id']}');
              messenger.setMockMethodCallHandler(channel, (call) async {
                if (call.method == 'command') {
                  commands.add(call.arguments as Map);
                }
                return null;
              });
              addTearDown(
                () => messenger.setMockMethodCallHandler(channel, null),
              );
              return 1;
            }
            if (call.method == 'resize') return call.arguments;
            return null;
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform_views,
              null,
            ),
          );
          await prepareReaderPortTestConfiguration(tester);
          final store = ImportedBookStore.instance;
          final book = (await tester.runAsync(() async {
            final bytes = await buildEpubArchive(
              title: '朗读启动',
              author: '测试',
              chapters: [
                EpubExportChapter(
                  id: 'one',
                  title: '第一章',
                  body: '等待原书排版就绪的正文。\n' * 40,
                ),
              ],
            );
            return store.importBytes(fileName: 'listening.epub', bytes: bytes);
          }))!;
          await pumpReaderWidget(
            tester,
            MaterialApp(
              home: ReaderPage(
                bookId: book.id,
                title: book.title,
                chapters: book.chapters,
                startIndex: 0,
                localOnly: true,
                readerStore: MemoryReaderStore(),
                chapterLoader: (chapter) =>
                    store.chapterText(book.id, chapter.itemId),
              ),
            ),
          );
          final watch = Stopwatch()..start();
          while (!commands.any(
            (e) => e['name'] == 'prepareWindow' || e['name'] == 'prepare',
          )) {
            if (watch.elapsed > const Duration(seconds: 10)) {
              fail('Missing native EPUB preparation');
            }
            await tester.runAsync(() => Future<void>.delayed(Duration.zero));
            await tester.pump();
          }
          await pumpReaderAndSettle(tester);
          final surface = tester.widget<ReaderEpubSurface>(
            find.byType(ReaderEpubSurface),
          );
          Future<void> event(
            String type, [
            Map<String, dynamic> extra = const {},
          ]) async {
            await messenger.handlePlatformMessage(
              channel.name,
              const StandardMethodCodec().encodeMethodCall(
                MethodCall('event', {
                  'type': type,
                  'docKey': surface.docKey,
                  'contentRevision': surface.contentRevision,
                  'section': surface.sectionIndex,
                  'offset': 0,
                  'endOffset': surface.projection['sourceLength'],
                  'pageIndex': 0,
                  'pageCount': 1,
                  ...extra,
                }),
              ),
              (_) {},
            );
            await tester.pump();
          }

          final rect = tester.getRect(find.byType(ReaderEpubSurface));
          await event('tap', {'x': rect.width / 2, 'y': rect.height / 2});
          await pumpReaderAndSettle(tester);
          final listen = find.byType(ReaderListenButton);
          final sheets = find.byType(
            ReaderSettingsSheetFrame,
            skipOffstage: false,
          );
          expect(listen.hitTestable(), findsOneWidget);
          // Hold the native position event until all taps have been delivered.
          for (var i = 0; i < scenario.taps; i++) {
            await tester.tap(listen);
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(sheets, findsNothing);
          final busyWhilePending = tester
              .widget<ReaderListenButton>(listen)
              .loading;
          if (scenario.timeout) {
            await tester.pump(const Duration(seconds: 21));
            expect(tester.widget<ReaderListenButton>(listen).loading, isFalse);
            expect(sheets, findsNothing);
            expect(find.text('原书排版尚未就绪，请稍后重试'), findsOneWidget);
            await tester.tap(listen);
            await tester.pump();
          }
          await event('position');
          await tester.pump(const Duration(milliseconds: 500));
          expect(
            sheets,
            findsOneWidget,
            reason: 'Pending EPUB readiness must share one listening launch',
          );
          expect(busyWhilePending, isTrue);
          expect(find.text('听书方式'), findsOneWidget);

          await tester.tap(find.byTooltip('关闭'));
          await pumpReaderAndSettle(tester);
          await prefs.reload();
          expect(prefs.listenEngine.value, ListenEngine.http);
          expect(tester.widget<ReaderListenButton>(listen).loading, isFalse);
          // Closing the picker must release ownership for a later launch.
          await tester.tap(listen);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          expect(sheets, findsOneWidget);
          await tester.tap(find.byTooltip('关闭'));
          await pumpReaderAndSettle(tester);
          expect(tester.takeException(), isNull);
        },
        variant: TargetPlatformVariant.only(TargetPlatform.android),
      );
    }
  }
}
