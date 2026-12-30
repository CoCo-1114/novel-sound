import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:fqapp/models/text_replacement_rule.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/ai_reading/ai_book_proofread.dart';
import 'package:fqapp/services/ai_reading/ai_budget.dart';
import 'package:fqapp/services/ai_reading/ai_chapter_snapshot.dart';
import 'package:fqapp/services/ai_reading/ai_client.dart';
import 'package:fqapp/services/ai_reading/ai_controller.dart';
import 'package:fqapp/services/ai_reading/ai_coordinator.dart';
import 'package:fqapp/services/ai_reading/ai_credentials.dart';
import 'package:fqapp/services/ai_reading/ai_models.dart';
import 'package:fqapp/services/ai_reading/ai_reader_comments.dart';
import 'package:fqapp/services/ai_reading/ai_settings.dart';
import 'package:fqapp/services/ai_reading/ai_store.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';

import '../support/secure_key_storage_mock.dart';

/// One streamed assistant answer, in the wire format the client reads.
String _sse(String content) {
  final buffer = StringBuffer();
  void event(Map<String, dynamic> value) =>
      buffer.write('data: ${jsonEncode(value)}\n\n');
  event({
    'choices': [
      {
        'delta': {'content': content},
      },
    ],
  });
  event({
    'choices': [
      {'delta': {}, 'finish_reason': 'stop'},
    ],
    'usage': {'prompt_tokens': 12, 'completion_tokens': 3, 'total_tokens': 15},
  });
  buffer.write('data: [DONE]\n\n');
  return buffer.toString();
}

AiFormalCacheEntry _seedFormal({
  required String bookId,
  required AiChapterSnapshot snapshot,
}) {
  return AiFormalCacheEntry(
    bookId: bookId,
    canonicalHash: snapshot.canonicalHash,
    canonicalVersion: snapshot.canonicalVersion,
    activeRunId: 'run-seed-$bookId',
    edits: const [],
    status: 'success_empty',
    generation: 1,
    updatedAt: DateTime(2026),
    sourceUtf16Length: snapshot.sourceUtf16Length,
    paragraphBoundaryFingerprint: snapshot.paragraphBoundaryFingerprint,
    integrityHash: aiIntegrityHash(jsonEncode(const <Object>[])),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  // 在 setUpAll 里进入 test zone 后才取单例：AiReadingController 构造链会创建
  // http.Client，在 main 顶层求值会因缺少测试 binding 的 zone 而加载失败。
  late final AiSettingsStore settings;
  late final AiStore store;
  late final AiReadingController controller;
  var controllerRequests = 0;

  setUpAll(() async {
    mockSecureKeyStorage();
    directory = await Directory.systemTemp.createTemp('ai-request-gates-');
    Hive.init(directory.path);
    settings = AiSettingsStore.instance;
    store = AiStore.instance;
    final transport = MockClient((_) async {
      controllerRequests++;
      return http.Response.bytes(
        utf8.encode(_sse('{"edits":[]}')),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    controller = http.runWithClient(
      () => AiReadingController.instance,
      () => transport,
    );
    await controller.init();
    await settings.upsertProvider(
      AiProviderProfile(
        id: 'fixture',
        label: 'Fixture',
        baseUrl: 'https://fixture.invalid/v1',
        credentialRef: 'fixture-key',
        outputMode: AiOutputMode.jsonObject,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
    );
    await AiCredentialStore.instance.write('fixture-key', 'test-key');
  });

  tearDownAll(() async {
    await Hive.close().timeout(const Duration(seconds: 5));
    await directory.delete(recursive: true);
  });

  setUp(() async {
    controllerRequests = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('fqapp/ai_request'),
          (call) async => call.method == 'acquire' ? 'fixture-lease' : null,
        );
    await settings.saveDevice(const AiDeviceSettings(cloudConsent: true));
    await settings.saveGlobal(
      const AiGlobalSettings(
        enabled: true,
        providerId: 'fixture',
        modelId: 'fixture-model',
      ),
    );
  });

  ChapterContent content() =>
      ChapterContent(blocks: const [ChapterParagraph('他推开门，屋里静得可怕。')]);

  Future<int> prefetch({
    required String bookId,
    required String chapterId,
    required ChapterContent nextContent,
    double progress = 1.0,
  }) async {
    var loads = 0;
    await controller.maybePrefetch(
      bookId: bookId,
      nextChapterId: chapterId,
      nextChapterTitle: '',
      nextContent: nextContent,
      chapterProgress: progress,
      commentsLoader: () async {
        loads++;
        return const <AiReaderComment>[];
      },
    );
    return loads;
  }

  test('预取门槛不通过时不拉评论', () async {
    final chapter = content();

    await settings.saveGlobal(
      const AiGlobalSettings(
        enabled: false,
        providerId: 'fixture',
        modelId: 'fixture-model',
      ),
    );
    expect(
      await prefetch(bookId: 'gate-off', chapterId: 'c', nextContent: chapter),
      0,
    );
    await settings.saveGlobal(
      const AiGlobalSettings(
        enabled: true,
        providerId: 'fixture',
        modelId: 'fixture-model',
      ),
    );

    await settings.saveDevice(const AiDeviceSettings(cloudConsent: false));
    expect(
      await prefetch(
        bookId: 'gate-no-consent',
        chapterId: 'c',
        nextContent: chapter,
      ),
      0,
    );

    await settings.saveDevice(
      const AiDeviceSettings(cloudConsent: true, cloudConsentVersion: 1),
    );
    expect(
      await prefetch(
        bookId: 'gate-legacy-consent',
        chapterId: 'c',
        nextContent: chapter,
      ),
      0,
    );

    await settings.saveDevice(
      const AiDeviceSettings(cloudConsent: true, deviceDisabled: true),
    );
    expect(
      await prefetch(
        bookId: 'gate-device-off',
        chapterId: 'c',
        nextContent: chapter,
      ),
      0,
    );

    // 进度低于阈值时反复滚动也不发评论请求。
    await settings.saveDevice(const AiDeviceSettings(cloudConsent: true));
    var loads = 0;
    for (var i = 0; i < 5; i++) {
      loads += await prefetch(
        bookId: 'gate-low-progress',
        chapterId: 'c',
        nextContent: chapter,
        progress: 0.2,
      );
    }
    expect(loads, 0);
    expect(controller.statusFor('gate-low-progress', 'c').running, isFalse);
  });

  test('预取命中正式缓存时只写状态不拉评论', () async {
    final chapter = content();
    final snapshot = AiChapterSnapshotBuilder.fromContent(chapter, '');
    const bookId = 'gate-prefetch-cached';
    const chapterId = 'c';
    expect(
      await store.putFormal(_seedFormal(bookId: bookId, snapshot: snapshot)),
      isTrue,
    );

    expect(
      await prefetch(
        bookId: bookId,
        chapterId: chapterId,
        nextContent: chapter,
      ),
      0,
    );
    expect(controller.statusFor(bookId, chapterId).success, isTrue);
  });

  for (final hadPreviousStatus in [false, true]) {
    test('取消预取恢复原状态（已有状态=$hadPreviousStatus）', () async {
      final bookId = 'gate-prefetch-cancel-$hadPreviousStatus';
      const chapterId = 'c';
      final chapter = content();
      final snapshot = AiChapterSnapshotBuilder.fromContent(chapter, '');
      if (hadPreviousStatus) {
        await store.putChapterStatus(
          AiChapterCheckStatus(
            bookId: bookId,
            chapterId: chapterId,
            chapterVersion: 'v1',
            state: AiChapterCheckState.checked,
            canonicalHash: snapshot.canonicalHash,
            updatedAt: DateTime(2026),
          ),
        );
      }
      final entered = Completer<void>();
      final comments = Completer<List<AiReaderComment>>();
      final cancel = Completer<void>();
      final pending = controller.maybePrefetch(
        bookId: bookId,
        nextChapterId: chapterId,
        nextChapterTitle: '',
        nextContent: chapter,
        chapterProgress: 1,
        displayModeOverride: AiDisplayMode.aiOptimized,
        cancelTrigger: cancel.future,
        commentsLoader: () {
          entered.complete();
          return comments.future;
        },
      );
      try {
        await entered.future.timeout(const Duration(seconds: 5));
        cancel.complete();
        await pending.timeout(const Duration(seconds: 5));
        final status = controller.statusFor(bookId, chapterId);
        expect(status.running, isFalse);
        expect(status.error, isNull);
        final stored = await controller.chapterStatuses(bookId);
        if (hadPreviousStatus) {
          expect(stored.single.state, AiChapterCheckState.checked);
          expect(stored.single.chapterVersion, 'v1');
          expect(stored.single.errorCode, isNull);
        } else {
          expect(stored, isEmpty);
        }
      } finally {
        if (!cancel.isCompleted) cancel.complete();
        comments.complete(const []);
      }
    });
  }

  for (final wholeBook in [false, true]) {
    test('主动校对接管预取后，阅读器取消不再终止任务（整书=$wholeBook）', () async {
      final bookId = 'prefetch-adopted-$wholeBook';
      final chapter = content();
      final entered = Completer<void>();
      final comments = Completer<List<AiReaderComment>>();
      final readerCancel = Completer<void>();
      final prefetch = controller.maybePrefetch(
        bookId: bookId,
        nextChapterId: 'c',
        nextChapterTitle: '',
        nextContent: chapter,
        chapterProgress: 1,
        cancelTrigger: readerCancel.future,
        commentsLoader: () {
          entered.complete();
          return comments.future;
        },
      );
      await entered.future.timeout(const Duration(seconds: 5));
      AiBookProofread? runner;
      Future<dynamic> active;
      if (wholeBook) {
        runner = AiBookProofread(
          bookId: bookId,
          chapters: [
            Chapter(itemId: 'c', title: '', volumeName: ''),
            Chapter(itemId: 'd', title: '', volumeName: ''),
          ],
          loader: (_) async => chapter.legacyText,
          chapterContentEditLoader: (_) async => null,
          commentLoader:
              ({required bookId, required chapter, required content}) async =>
                  const [],
          gateBlocked: () => null,
        );
        addTearDown(runner.dispose);
        active = runner.start();
      } else {
        active = controller.requestChapter(
          bookId: bookId,
          chapterId: 'c',
          chapterTitle: '',
          content: chapter,
        );
      }
      // The batch loads content before entering requestChapter. Drain its
      // microtasks while the prefetch's comment loader remains blocked.
      for (var i = 0; i < 50; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      readerCancel.complete();
      comments.complete(const []);
      final result = await active.timeout(const Duration(seconds: 10));
      await prefetch.timeout(const Duration(seconds: 5));
      if (runner != null) {
        expect(runner.phase, AiProofreadPhase.finished);
        expect(runner.halted, isFalse);
        expect(runner.passed, 2);
        expect(runner.entries.last.chapterId, 'd');
      } else {
        expect((result as AiTaskResult).ok, isTrue);
      }
      expect(
        controllerRequests,
        1,
        reason: 'Active callers reuse the prefetch and its cache.',
      );
    });
  }

  for (final errorSignal in [false, true]) {
    test('主动调用复用预取后自己的停止信号仍会取消（异常=$errorSignal）', () async {
      final bookId = 'prefetch-active-stop-$errorSignal';
      final entered = Completer<void>();
      final comments = Completer<List<AiReaderComment>>();
      final readerCancel = Completer<void>();
      final activeCancel = Completer<void>();
      final prefetch = controller.maybePrefetch(
        bookId: bookId,
        nextChapterId: 'c',
        nextChapterTitle: '',
        nextContent: content(),
        chapterProgress: 1,
        cancelTrigger: readerCancel.future,
        commentsLoader: () {
          entered.complete();
          return comments.future;
        },
      );
      await entered.future.timeout(const Duration(seconds: 5));
      final active = controller.requestChapter(
        bookId: bookId,
        chapterId: 'c',
        chapterTitle: '',
        content: content(),
        cancelTrigger: activeCancel.future,
      );
      await Future<void>.delayed(Duration.zero);
      if (errorSignal) {
        activeCancel.completeError(StateError('stop signal'));
      } else {
        activeCancel.complete();
      }
      final result = await active.timeout(const Duration(seconds: 5));
      expect(result?.errorCodes, contains('REQUEST_ABORTED'));
      await prefetch;
      readerCancel.complete();
      comments.complete(const []);
    });
  }

  test('本书显示模式只通知一次，且不清除其他书的显示版本', () async {
    const bookId = 'display-mode-book';
    const otherBook = 'display-mode-other-book';
    const chapterId = 'c';
    final chapter = content();
    final view = await controller.viewFor(
      bookId: otherBook,
      chapterId: chapterId,
      chapterTitle: '',
      content: chapter,
      customSnapshot: TextReplacementSnapshot(),
    );
    final revision = controller.revision;
    await controller.setBookDisplayMode(bookId, AiDisplayMode.original);
    expect(controller.revision, revision + 1);
    expect(settings.resolve(bookId).displayMode, AiDisplayMode.original);
    expect(
      controller.knownDisplayRevision(
        otherBook,
        chapterId,
        view.snapshot.canonicalHash,
      ),
      view.composition.displayRevision,
    );
  });

  test('requestChapter 门槛不通过时不拉评论', () async {
    final chapter = content();

    Future<int> request(String bookId) async {
      var loads = 0;
      final result = await controller.requestChapter(
        bookId: bookId,
        chapterId: 'c',
        chapterTitle: '',
        content: chapter,
        commentsLoader: () async {
          loads++;
          return const <AiReaderComment>[];
        },
      );
      expect(result, isNull);
      return loads;
    }

    await settings.saveGlobal(
      const AiGlobalSettings(
        enabled: false,
        providerId: 'fixture',
        modelId: 'fixture-model',
      ),
    );
    expect(await request('gate-req-off'), 0);
    await settings.saveGlobal(
      const AiGlobalSettings(
        enabled: true,
        providerId: 'fixture',
        modelId: 'fixture-model',
      ),
    );

    await settings.saveDevice(const AiDeviceSettings(cloudConsent: false));
    expect(await request('gate-req-no-consent'), 0);

    await settings.saveDevice(
      const AiDeviceSettings(cloudConsent: true, cloudConsentVersion: 1),
    );
    expect(await request('gate-req-legacy-consent'), 0);

    await settings.saveDevice(
      const AiDeviceSettings(cloudConsent: true, deviceDisabled: true),
    );
    expect(await request('gate-req-device-off'), 0);
  });

  test('requestChapter 命中正式缓存时不拉评论', () async {
    final chapter = content();
    final snapshot = AiChapterSnapshotBuilder.fromContent(chapter, '');
    const bookId = 'gate-req-cached';
    const chapterId = 'c';
    expect(
      await store.putFormal(_seedFormal(bookId: bookId, snapshot: snapshot)),
      isTrue,
    );

    var loads = 0;
    final result = await controller.requestChapter(
      bookId: bookId,
      chapterId: chapterId,
      chapterTitle: '',
      content: chapter,
      commentsLoader: () async {
        loads++;
        return const <AiReaderComment>[];
      },
    );
    expect(result, isNotNull);
    expect(result!.fromCache, isTrue);
    expect(loads, 0);
  });

  for (final clearBook in [false, true]) {
    test('正文失效隔离旧请求和排队刷新 (全书=$clearBook)', () async {
      final bookId = 'invalidate-request-$clearBook';
      const chapterId = 'chapter:0';
      const otherChapter = 'chapter:1';
      final oldContent = content();
      final newContent = ChapterContent(
        blocks: const [ChapterParagraph('改写后的新正文。这不是旧章节。')],
      );
      final newSnapshot = AiChapterSnapshotBuilder.fromContent(newContent, '');
      expect(
        await store.putFormal(
          _seedFormal(bookId: bookId, snapshot: newSnapshot),
        ),
        isTrue,
      );
      await store.putChapterStatus(
        AiChapterCheckStatus(
          bookId: bookId,
          chapterId: otherChapter,
          chapterVersion: '',
          state: AiChapterCheckState.checked,
          canonicalHash: 'unaffected-hash',
          updatedAt: DateTime.now(),
        ),
      );
      final entered = Completer<void>();
      final comments = Completer<List<AiReaderComment>>();
      final oldRun = controller.requestChapter(
        bookId: bookId,
        chapterId: chapterId,
        chapterTitle: '',
        content: oldContent,
        commentsLoader: () {
          entered.complete();
          return comments.future;
        },
      );
      await entered.future.timeout(const Duration(seconds: 5));
      // A queued old-content force refresh also belongs to the old generation.
      final staleRefresh = controller.requestChapter(
        bookId: bookId,
        chapterId: chapterId,
        chapterTitle: '',
        content: oldContent,
        forceRefresh: true,
        commentsLoader: () => throw StateError('旧刷新不应开始'),
      );
      await Future<void>.delayed(Duration.zero);
      final invalidation = clearBook
          ? controller.clearBookChapterStatuses(bookId, notify: false)
          : controller.clearChapterStatus(bookId, chapterId, notify: false);
      // Start the new request before the persistent deletion finishes; it
      // must neither join the old future nor be deleted by late cleanup.
      final freshRun = controller.requestChapter(
        bookId: bookId,
        chapterId: chapterId,
        chapterTitle: '',
        content: newContent,
      );
      await invalidation;
      expect(await oldRun, isNull);
      expect(await staleRefresh, isNull);
      comments.complete(const []);
      final freshResult = await freshRun;
      expect(freshResult, isNotNull);
      expect(freshResult!.fromCache, isTrue);
      expect(freshResult.snapshot.canonicalHash, newSnapshot.canonicalHash);
      final statuses = await controller.chapterStatuses(bookId);
      final checked = statuses.singleWhere(
        (status) => status.chapterId == chapterId,
      );
      expect(checked.state, AiChapterCheckState.checked);
      expect(checked.canonicalHash, newSnapshot.canonicalHash);
      expect(
        statuses.any((status) => status.chapterId == otherChapter),
        !clearBook,
      );
      expect(controller.statusFor(bookId, chapterId).success, isTrue);
    });
  }

  test('旧正文的延迟显示与预取不能采用失效后的 generation', () async {
    const bookId = 'invalidate-late-view';
    const chapterId = 'chapter:0';
    final chapter = content();
    final snapshot = AiChapterSnapshotBuilder.fromContent(chapter, '');
    expect(
      await store.putFormal(_seedFormal(bookId: bookId, snapshot: snapshot)),
      isTrue,
    );
    final generation = controller.chapterStatusGeneration(bookId, chapterId);
    await controller.clearChapterStatus(bookId, chapterId, notify: false);
    // This chapter preparation started before invalidation, but reaches the
    // controller's display and prefetch entry points only afterwards.
    final stale = await controller.viewFor(
      bookId: bookId,
      chapterId: chapterId,
      chapterTitle: '',
      content: chapter,
      customSnapshot: TextReplacementSnapshot(),
      statusGeneration: generation,
    );
    expect(stale.hasCache, isTrue);
    expect(stale.aiEnabled, isFalse);
    await controller.maybePrefetch(
      bookId: bookId,
      nextChapterId: chapterId,
      nextChapterTitle: '',
      nextContent: chapter,
      chapterProgress: 1,
      statusGeneration: generation,
    );
    expect(await controller.chapterStatuses(bookId), isEmpty);
    expect(
      controller.knownDisplayRevision(
        bookId,
        chapterId,
        snapshot.canonicalHash,
      ),
      isNull,
    );
    expect(await store.formal(bookId, snapshot.canonicalHash), isNotNull);
    final audioProjection = await controller.viewFor(
      bookId: bookId,
      chapterId: chapterId,
      chapterTitle: '',
      content: chapter,
      customSnapshot: TextReplacementSnapshot(),
      replacementTarget: TextReplacementTarget.tts,
      recordStatus: false,
    );
    expect(audioProjection.hasCache, isTrue);
    expect(await controller.chapterStatuses(bookId), isEmpty);
    expect(
      controller.knownDisplayRevision(
        bookId,
        chapterId,
        snapshot.canonicalHash,
      ),
      isNull,
    );
    // Returning to the same hash is legal; the new generation can reuse the
    // retained formal cache and recreate the status index.
    final fresh = await controller.viewFor(
      bookId: bookId,
      chapterId: chapterId,
      chapterTitle: '',
      content: chapter,
      customSnapshot: TextReplacementSnapshot(),
    );
    expect(fresh.aiEnabled, isTrue);
    final statuses = await controller.chapterStatuses(bookId);
    expect(statuses.single.canonicalHash, snapshot.canonicalHash);
  });

  test('coordinator 只在正式缓存未命中且真要发请求时调用评论加载', () async {
    final requests = <Map<String, dynamic>>[];
    final transport = MockClient((request) async {
      requests.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response.bytes(
        utf8.encode(_sse('{"edits":[]}')),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    addTearDown(transport.close);
    final coordinator = AiCoordinator(
      client: AiChatCompletionsClient(client: transport),
    );
    final chapter = content();
    var loads = 0;
    Future<List<AiReaderComment>> loadComments() async {
      loads++;
      return const [AiReaderComment(paragraphIndex: 0, comment: '这里是不是写错了？')];
    }

    final first = await coordinator.runFormal(
      bookId: 'gate-coordinator',
      chapterId: 'c',
      chapterTitle: '',
      content: chapter,
      commentsLoader: loadComments,
    );
    expect(first.ok, isTrue);
    expect(first.fromCache, isFalse);
    expect(loads, 1);
    expect(requests, hasLength(1));

    final cached = await coordinator.runFormal(
      bookId: 'gate-coordinator',
      chapterId: 'c',
      chapterTitle: '',
      content: chapter,
      commentsLoader: loadComments,
    );
    expect(cached.ok, isTrue);
    expect(cached.fromCache, isTrue);
    expect(loads, 1);
    expect(requests, hasLength(1));

    final refreshed = await coordinator.runFormal(
      bookId: 'gate-coordinator',
      chapterId: 'c',
      chapterTitle: '',
      content: chapter,
      forceRefresh: true,
      commentsLoader: loadComments,
    );
    expect(refreshed.ok, isTrue);
    expect(refreshed.fromCache, isFalse);
    expect(loads, 2);
    expect(requests, hasLength(2));
  });

  test('requestChapter 预算门拦截时不调用评论加载器', () async {
    final chapter = content();
    await settings.saveGlobal(
      const AiGlobalSettings(
        enabled: true,
        providerId: 'fixture',
        modelId: 'fixture-model',
        dailyRequestLimit: 1,
      ),
    );
    // 写入今日全局投影，让下一次请求触达每日请求上限。
    await store.putProjection(
      AiBudgetProjection(
        bucketDay: AiBudgetService.dayKey(),
        bookId: null,
        requestCount: 1,
        taskCount: 1,
        tokenSum: 0,
        unknownUsageCount: 0,
        costMicros: 0,
        currency: 'CNY',
        updatedAt: DateTime.now(),
      ),
    );

    var loads = 0;
    final result = await controller.requestChapter(
      bookId: 'gate-req-budget',
      chapterId: 'c',
      chapterTitle: '',
      content: chapter,
      commentsLoader: () async {
        loads++;
        return const <AiReaderComment>[];
      },
    );
    expect(result, isNotNull);
    expect(result!.needsBudgetConfirmation, isTrue);
    expect(result.errorCodes, contains('BUDGET_CONFIRM'));
    expect(loads, 0);
  });

  test('commentsLoader 抛错时按没有留言继续请求', () async {
    final requests = <Map<String, dynamic>>[];
    final transport = MockClient((request) async {
      requests.add(jsonDecode(request.body) as Map<String, dynamic>);
      return http.Response.bytes(
        utf8.encode(_sse('{"edits":[]}')),
        200,
        headers: {'content-type': 'text/event-stream'},
      );
    });
    addTearDown(transport.close);
    final coordinator = AiCoordinator(
      client: AiChatCompletionsClient(client: transport),
    );
    final chapter = content();
    var loads = 0;
    final result = await coordinator.runFormal(
      bookId: 'gate-coordinator-loader-error',
      chapterId: 'c',
      chapterTitle: '',
      content: chapter,
      commentsLoader: () async {
        loads++;
        throw StateError('段评接口超时');
      },
    );
    expect(result.ok, isTrue);
    expect(loads, 1);
    expect(requests, hasLength(1));
    final messages = requests.single['messages'] as List<dynamic>;
    final system =
        messages.cast<Map<String, dynamic>>().firstWhere(
              (m) => m['role'] == 'system',
            )['content']
            as String;
    expect(system, isNot(contains('以下是读者对这一章的留言：')));
  });
}
