import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/library_backup.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/library_backup_page.dart';
import 'package:fqapp/pages/log_viewer_page.dart';
import 'package:fqapp/pages/novel_plugins_page.dart';
import 'package:fqapp/pages/text_replacement_page.dart';
import 'package:fqapp/services/app_log.dart';
import 'package:fqapp/services/app_theme.dart';
import 'package:fqapp/services/app_theme_style.dart';
import 'package:fqapp/services/book_txt_export.dart';
import 'package:fqapp/services/library_store.dart';
import 'package:fqapp/services/novel_plugins.dart';
import 'package:fqapp/services/shelf_group_store.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/services/text_replacement_store.dart';
import 'package:fqapp/widgets/settings/settings_archive_page.dart';
import 'package:fqapp/widgets/settings/settings_widgets.dart';

import 'support/app_ui_host.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    AppLog.instance.resetForTest();
    einkModeNotifier.value = false;
    themeModeNotifier.value = ThemeMode.system;
    directory = await Directory.systemTemp.createTemp(
      'fqapp-secondary-actions-',
    );
    Hive.init(directory.path);
    await LibraryStore.instance.init();
    await ShelfStore.instance.init();
    await ShelfGroupStore.instance.init();
  });

  tearDown(() async {
    AppLog.instance.resetForTest();
    einkModeNotifier.value = false;
    themeModeNotifier.value = ThemeMode.system;
    await ShelfGroupStore.instance.whenIdle();
    await Hive.close().timeout(
      const Duration(seconds: 10),
      onTimeout: () => const <void>[],
    );
    try {
      await directory.delete(recursive: true);
    } catch (_) {
      // Temp directory cleanup is noise.
    }
  });

  Future<AppThemeStyleStore> pumpStyled(
    WidgetTester tester,
    Widget page, {
    AppThemeStyle style = AppThemeStyle.classic,
    Size size = const Size(500, 1000),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final store = AppThemeStyleStore()..value = style;
    addTearDown(store.dispose);
    await tester.pumpWidget(AppUiHost(store: store, home: page));
    await tester.pumpAndSettle();
    return store;
  }

  /// Real Hive/isolate work cannot complete inside the fake-async test zone.
  Future<void> tapAndWait(
    WidgetTester tester,
    Finder target,
    Finder expected,
  ) async {
    await tester.runAsync(() async {
      await tester.tap(target);
    });
    for (var i = 0; i < 300; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (expected.evaluate().isNotEmpty) break;
    }
    await tester.pumpAndSettle();
  }

  group('backup real actions', () {
    testWidgets('经典导出备份写入真实快照并提示保存', (tester) async {
      await tester.runAsync(() async {
        await ShelfStore.instance.add(
          MediaItem(
            id: '9001',
            title: '导出测试书',
            cover: '',
            author: '作者',
            badge: '',
            ep: '',
            kind: 'book',
          ),
        );
        await LibraryStore.instance.addHistory({
          'id': '9001',
          'kind': 'book',
          'title': '导出测试书',
          'time': 1,
        });
      });

      const channel = MethodChannel('fqapp/library_backup');
      Uint8List? savedBytes;
      String? savedName;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'saveBackup') {
          final args = call.arguments as Map;
          savedBytes = args['bytes'] as Uint8List;
          savedName = args['name'] as String?;
          return true;
        }
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await pumpStyled(tester, const LibraryBackupPage());

      await tapAndWait(
        tester,
        find.text('导出备份'),
        find.textContaining('备份文件已保存'),
      );

      expect(find.textContaining('备份文件已保存'), findsOneWidget);
      expect(savedName, startsWith('fqapp-backup-'));
      final backup = LibraryBackup.decode(savedBytes!);
      expect(backup.shelf.map((record) => record.item.id), contains('9001'));
      expect(backup.history, hasLength(1));
      // Classic keeps the primary action in the fixed bottom bar; it only
      // appears for a preview or a busy operation.
      expect(find.byType(SettingsScaffold), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('档案预览后点击确认恢复，真实写入本机并报告分组', (tester) async {
      const channel = MethodChannel('fqapp/library_backup');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        if (call.method == 'openBackup') return _groupedBackupBytes();
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      await pumpStyled(
        tester,
        const LibraryBackupPage(),
        style: AppThemeStyle.archive,
      );
      expect(find.byType(SettingsArchivePage), findsOneWidget);

      await tapAndWait(tester, find.text('从备份文件恢复'), find.text('恢复预览'));
      expect(find.text('分组'), findsOneWidget);

      await tapAndWait(
        tester,
        find.text('确认恢复到本机'),
        find.textContaining('恢复完成'),
      );

      expect(find.textContaining('2 个分组（3 条分类归属）'), findsOneWidget);
      expect(
        ShelfStore.instance.records().map((record) => record.item.id),
        contains('1'),
      );
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('通用备份导入历史只合并浏览历史并保留当前书源账号入口', (tester) async {
    const channel = MethodChannel('fqapp/library_backup');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'openBackup') return _historyBackupBytes();
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await pumpStyled(tester, const LibraryBackupPage());
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('backup-source-account')),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('从书源账号导入'), findsOneWidget);
    expect(find.text('从番茄账号读取'), findsNothing);

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('backup-import')),
      -300,
      scrollable: find.byType(Scrollable).first,
    );
    await tapAndWait(
      tester,
      find.byKey(const ValueKey('backup-import')),
      find.text('恢复预览'),
    );
    expect(find.text('恢复预览'), findsOneWidget);
    expect(ShelfStore.instance.records(), isEmpty);

    await tapAndWait(tester, find.text('确认恢复到本机'), find.textContaining('恢复完成'));

    expect(find.textContaining('恢复完成'), findsOneWidget);
    expect(ShelfStore.instance.records(), isEmpty);
    expect(LibraryStore.instance.historySnapshot(), hasLength(6));
    expect(
      LibraryStore.instance.historySnapshot().map((record) => record['id']),
      contains('100'),
    );
    expect(tester.takeException(), isNull);
  });

  for (final style in AppThemeStyle.values) {
    testWidgets('通用备份 ${style.label} 历史预览切主题后合并保留较新进度', (tester) async {
      await tester.runAsync(() async {
        await LibraryStore.instance.addHistory({
          'id': '100',
          'kind': 'book',
          'title': '本机较新记录',
          'time': 9000,
          'chapterId': 'local-chapter',
          'episode': 7,
          'progress': 0.6,
        });
      });
      const channel = MethodChannel('fqapp/library_backup');
      final calls = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        if (call.method == 'openBackup') return _historyBackupBytes();
        return null;
      });
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );

      final store = await pumpStyled(
        tester,
        const LibraryBackupPage(),
        style: style,
      );
      await tapAndWait(
        tester,
        find.byKey(const ValueKey('backup-import')),
        find.text('恢复预览'),
      );
      expect(ShelfStore.instance.records(), isEmpty, reason: '预览不能先写入书架');
      expect(LibraryStore.instance.historySnapshot(), hasLength(1));
      final state = tester.state(find.byType(LibraryBackupPage));

      for (final next in [
        style == AppThemeStyle.classic
            ? AppThemeStyle.archive
            : AppThemeStyle.classic,
        style,
      ]) {
        store.value = next;
        await tester.pumpAndSettle();
        expect(tester.state(find.byType(LibraryBackupPage)), same(state));
        expect(
          find.text('恢复预览', skipOffstage: false),
          findsOneWidget,
          reason: '${next.name} 下通用备份预览必须保留',
        );
        expect(ShelfStore.instance.records(), isEmpty);
      }

      await tester.ensureVisible(find.text('确认恢复到本机'));
      await tapAndWait(
        tester,
        find.text('确认恢复到本机'),
        find.textContaining('恢复完成'),
      );
      expect(find.textContaining('恢复完成'), findsOneWidget);
      expect(ShelfStore.instance.records(), isEmpty);
      final history = LibraryStore.instance.historySnapshot();
      expect(history, hasLength(6));
      final local = history.singleWhere((record) => record['id'] == '100');
      expect(local['time'], 9000);
      expect(local['chapterId'], 'local-chapter');
      expect(local['episode'], 7);
      expect(local['progress'], 0.6);

      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('backup-import')),
        -240,
        scrollable: find.byType(Scrollable).first,
      );
      await tapAndWait(
        tester,
        find.byKey(const ValueKey('backup-import')),
        find.text('恢复预览'),
      );
      await tester.ensureVisible(find.text('确认恢复到本机'));
      await tapAndWait(
        tester,
        find.text('确认恢复到本机'),
        find.textContaining('恢复完成'),
      );
      expect(ShelfStore.instance.records(), isEmpty);
      expect(LibraryStore.instance.historySnapshot(), hasLength(6));
      expect(
        LibraryStore.instance.historySnapshot().singleWhere(
          (record) => record['id'] == '100',
        ),
        local,
      );
      expect(calls, ['openBackup', 'openBackup']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('通用备份预览确认后仅书架收藏进入书架，全部进度进入历史', (tester) async {
    const channel = MethodChannel('fqapp/library_backup');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      if (call.method == 'openBackup') return _mixedBackupBytes();
      return null;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );

    await pumpStyled(tester, const LibraryBackupPage());
    await tapAndWait(
      tester,
      find.byKey(const ValueKey('backup-import')),
      find.text('恢复预览'),
    );
    expect(find.text('恢复预览'), findsOneWidget);
    expect(ShelfStore.instance.records(), isEmpty);
    expect(LibraryStore.instance.historySnapshot(), isEmpty);

    await tapAndWait(tester, find.text('确认恢复到本机'), find.textContaining('恢复完成'));

    expect(
      ShelfStore.instance.records().map((record) => record.item.id),
      unorderedEquals(['201', '202']),
    );
    expect(
      LibraryStore.instance.historySnapshot().map((record) => record['id']),
      unorderedEquals(['201', '202', '301', '302', '303']),
    );
    expect(find.textContaining('新增 2 条收藏、5 条进度'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('插件页加载时显示进度，完成后才展示桥接元数据', (tester) async {
    final listReply = Completer<Uint8List>();
    final registry = NovelPluginRegistry(
      supportsZipPackages: true,
      bridge: (action, arguments, archive) {
        if (action == 'list') return listReply.future;
        return Future<Uint8List>.value(
          Uint8List.fromList(utf8.encode('{"value":[]}')),
        );
      },
    );
    addTearDown(registry.dispose);
    final store = AppThemeStyleStore()..value = AppThemeStyle.classic;
    addTearDown(store.dispose);
    tester.view.physicalSize = const Size(500, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      AppUiHost(
        store: store,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                key: const ValueKey('open-plugin-page'),
                onPressed: () => openNovelPlugins(context, registry: registry),
                child: const Text('打开插件页'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('open-plugin-page')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(NovelPluginsPage), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('书旗'), findsNothing);
    expect(registry.plugins, isEmpty);
    expect(ShelfStore.instance.records(), isEmpty);
    expect(LibraryStore.instance.historySnapshot(), isEmpty);

    final oldState = tester.state<State<NovelPluginsPage>>(
      find.byType(NovelPluginsPage),
    );
    await tester.tap(find.byType(BackButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(NovelPluginsPage), findsNothing);
    expect(oldState.mounted, isFalse);

    listReply.complete(
      Uint8List.fromList(
        utf8.encode(
          '{"value":[{"sourceId":"shuqi","name":"书旗","version":"1","publisher":"p","protocol":"json-v1"}]}',
        ),
      ),
    );
    await tester.pump();
    await tester.pumpAndSettle();
    expect(oldState.mounted, isFalse);
    expect(ShelfStore.instance.records(), isEmpty);
    expect(LibraryStore.instance.historySnapshot(), isEmpty);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const ValueKey('open-plugin-page')));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('书源插件'), findsOneWidget);
    expect(registry.plugin('shuqi')?.name, '书旗');
    expect(find.text('书旗'), findsOneWidget);
    expect(find.text('1 · ZIP 插件'), findsOneWidget);
    expect(find.text('导入或更新插件 ZIP'), findsOneWidget);
    expect(find.text('从番茄账号读取'), findsNothing);
    expect(ShelfStore.instance.records(), isEmpty);
    expect(LibraryStore.instance.historySnapshot(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  group('text replacement real actions', () {
    testWidgets('经典规则编辑器预览并保存真实规则', (tester) async {
      final replacement = TextReplacementStore();
      await replacement.load();
      await pumpStyled(
        tester,
        TextReplacementPage(store: replacement),
        size: const Size(400, 900),
      );

      await tester.tap(find.byKey(const ValueKey('replacement-add')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('replacement-pattern')),
        '漂亮国',
      );
      await tester.enterText(
        find.byKey(const ValueKey('replacement-value')),
        '美国',
      );
      await tester.enterText(find.widgetWithText(TextField, '测试文本'), '漂亮国的书');
      await tester.pumpAndSettle();

      await tester.runAsync(() async {
        await tester.tap(find.text('预览本条规则'));
      });
      for (var i = 0; i < 300; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
        if (find.text('美国的书').evaluate().isNotEmpty) break;
      }
      await tester.pump();
      expect(find.text('美国的书'), findsOneWidget);

      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(replacement.snapshot.rules.single.pattern, '漂亮国');
      expect(find.byKey(const ValueKey('replacement-edit-0')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('log real actions', () {
    testWidgets('经典复制筛选结果写入剪贴板', (tester) async {
      AppLog.i('boot', '待复制的日志');
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await pumpStyled(tester, const LogViewerPage());

      await tester.tap(find.byTooltip('日志操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制筛选结果'));
      await tester.pumpAndSettle();

      expect(copied, contains('待复制的日志'));
      expect(find.textContaining('已复制 1 条日志'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('档案导出筛选结果交给 TXT sink', (tester) async {
      AppLog.i('boot', '待导出的日志');
      final sink = _RecordingSink();
      await pumpStyled(
        tester,
        LogViewerPage(exportSink: sink),
        style: AppThemeStyle.archive,
      );

      await tester.tap(find.byTooltip('日志操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('导出筛选结果'));
      await tester.pumpAndSettle();

      expect(sink.fileName, startsWith('fqapp-app-logs-'));
      expect(sink.text, contains('待导出的日志'));
      expect(find.textContaining('已导出 1 条'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}

Uint8List _groupedBackupBytes() {
  final backup = LibraryBackup.capture(
    shelf: [
      ShelfRecord(
        item: MediaItem(
          id: '1',
          title: '作品',
          cover: '',
          author: '',
          badge: '',
          ep: '',
          kind: 'book',
        ),
        addedAt: DateTime(2020),
      ),
    ],
    history: [
      {'id': '1', 'kind': 'book'},
    ],
    watched: {},
    groups: {
      'version': 1,
      'groups': {
        'g1-a': {'name': '想读', 'at': 1, 'deleted': false},
        'g2-b': {'name': '在读', 'at': 2, 'deleted': false},
      },
      'assignments': {
        'book:1': {'group': 'g1-a', 'at': 1},
        'book:2': {'group': 'g1-a', 'at': 2},
        'book:3': {'group': 'g2-b', 'at': 3},
      },
    },
  );
  return backup.encode();
}

Uint8List _historyBackupBytes() {
  final backup = LibraryBackup.capture(
    shelf: const [],
    history: [
      for (var i = 0; i < 6; i++)
        {'id': '10$i', 'kind': 'book', 'title': '历史作品 $i', 'time': 1000 + i},
    ],
    watched: const {},
  );
  return backup.encode();
}

Uint8List _mixedBackupBytes() {
  final backup = LibraryBackup.capture(
    shelf: [
      for (final id in ['201', '202'])
        ShelfRecord(
          item: MediaItem(
            id: id,
            title: '书架作品 $id',
            cover: '',
            author: '',
            badge: '',
            ep: '',
            kind: 'book',
          ),
          addedAt: DateTime(2020),
        ),
    ],
    history: [
      for (final id in ['201', '202', '301', '302', '303'])
        {
          'id': id,
          'kind': 'book',
          'title': '历史作品 $id',
          'time': 1000 + int.parse(id),
        },
    ],
    watched: const {},
  );
  return backup.encode();
}

class _RecordingSink implements TxtSink {
  String? fileName;
  String? text;

  @override
  Future<ExportTarget> saveText({
    required String fileName,
    required String text,
  }) async {
    this.fileName = fileName;
    this.text = text;
    return const ExportTarget(path: '/tmp/logs.txt', isPublic: true);
  }
}
