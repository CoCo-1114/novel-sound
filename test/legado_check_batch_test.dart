import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_source_probe.dart';
import 'package:fqapp/services/legado_source_store.dart';

class _LocalHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)..findProxy = (_) => 'DIRECT';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });
  tearDown(() => LegadoSourceStore.instance.resetForTest());

  test('快速检测并行访问本地 HTTP，同主机最多两个请求并解析真实搜索结果', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final firstPair = Completer<void>();
    final paths = <String>[];
    var active = 0;
    var peak = 0;
    server.listen((request) async {
      await request.drain<void>();
      paths.add(request.uri.path);
      active++;
      if (active > peak) peak = active;
      if (active == 2 && !firstPair.isCompleted) firstPair.complete();
      await firstPair.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"rows":[{"title":"山河","url":"/book"}]}');
      active--;
      await request.response.close();
    });
    final sources = [
      for (var i = 0; i < 5; i++)
        LegadoBookSource(
          bookSourceName: '站点$i',
          bookSourceUrl: 'http://127.0.0.1:${server.port}/$i',
          searchUrl: '/find/$i?q={{key}}',
          ruleSearch: const LegadoSearchRule(
            bookList: r'$.rows',
            name: r'$.title',
            bookUrl: r'$.url',
          ),
        ),
    ];
    final results = <LegadoSourceCheckResult>[];
    final batch = LegadoCheckBatch();
    addTearDown(batch.close);
    final run = HttpOverrides.runWithHttpOverrides(
      () => batch.run(
        sources,
        LegadoCheckOptions.quick,
        onResult: (_, result) => results.add(result),
      ),
      _LocalHttp(),
    );
    try {
      await firstPair.future.timeout(const Duration(seconds: 6));
    } finally {
      if (!firstPair.isCompleted) firstPair.complete();
    }
    await run;
    expect(peak, 2);
    expect(paths, unorderedEquals([for (var i = 0; i < 5; i++) '/find/$i']));
    expect(results, hasLength(5));
    expect(results.every((r) => r.ok && r.searchHitCount == 1), isTrue);
  });

  test('presets have distinct budgets and retain the original defaults', () {
    expect(LegadoCheckOptions.quick.concurrency, 16);
    expect(LegadoCheckOptions.quick.timeout, const Duration(seconds: 10));
    expect(LegadoCheckOptions.quick.steps, {LegadoCheckStep.search});
    expect(LegadoCheckOptions.quick.markGroups, isFalse);
    expect(LegadoCheckOptions.standard.concurrency, 8);
    expect(LegadoCheckOptions.standard.timeout, const Duration(seconds: 30));
    expect(LegadoCheckOptions.standard.steps, {
      LegadoCheckStep.search,
      LegadoCheckStep.info,
      LegadoCheckStep.toc,
    });
    expect(LegadoCheckOptions.deep.concurrency, 4);
    expect(LegadoCheckOptions.deep.timeout, const Duration(seconds: 90));
    expect(LegadoCheckOptions.deep.steps, const LegadoCheckOptions().steps);
    expect(const LegadoCheckOptions().concurrency, 4);
    expect(const LegadoCheckOptions().timeout, const Duration(seconds: 180));
  });

  test(
    'copyWith preserves presets and custom options survive persistence',
    () async {
      final quick = LegadoCheckOptions.quick.copyWith(keyword: '山海');
      expect(quick.keyword, '山海');
      expect(quick.steps, LegadoCheckOptions.quick.steps);
      expect(quick.concurrency, 16);
      expect(quick.timeout, const Duration(seconds: 10));
      expect(quick.markGroups, isFalse);
      expect(LegadoCheckOptions.quick.keyword, isEmpty);
      final custom = quick.copyWith(
        steps: {LegadoCheckStep.domain, LegadoCheckStep.toc},
        concurrency: 7,
        timeout: const Duration(seconds: 43),
        keyword: '  自定  ',
        markGroups: true,
      );
      await custom.save();
      final loaded = await LegadoCheckOptions.load();
      expect(loaded.steps, custom.steps);
      expect(loaded.concurrency, 7);
      expect(loaded.timeout, const Duration(seconds: 43));
      expect(loaded.keyword, '自定');
      expect(loaded.markGroups, isTrue);
    },
  );

  test(
    'pause stops new work while in-flight checks can still finish',
    () async {
      final batch = LegadoCheckBatch();
      final targets = [for (var i = 0; i < 4; i++) _source('s$i.test')];
      final gates = {
        for (final source in targets) source.sourceId: Completer<void>(),
      };
      final started = <String>[];
      final results = <String>[];
      final job = batch.run(
        targets,
        const LegadoCheckOptions(concurrency: 2),
        onStart: (source) => started.add(source.sourceId),
        validator: (source) async {
          await gates[source.sourceId]!.future;
          return _ok(source);
        },
        onResult: (source, _) => results.add(source.sourceId),
      );
      expect(started, targets.take(2).map((source) => source.sourceId));
      batch.pause();
      batch.pause();
      expect(batch.paused, isTrue);
      gates[targets[0].sourceId]!.complete();
      gates[targets[1].sourceId]!.complete();
      await _turn();
      expect(results, hasLength(2));
      expect(started, hasLength(2));
      batch.resume();
      batch.resume();
      expect(batch.paused, isFalse);
      await _turn();
      expect(started, hasLength(4));
      gates[targets[2].sourceId]!.complete();
      gates[targets[3].sourceId]!.complete();
      await job;
      expect(results, hasLength(4));
    },
  );

  test(
    'pause before run claims nothing and onStart can pause synchronously',
    () async {
      final batch = LegadoCheckBatch()..pause();
      final started = <String>[];
      final gates = <Completer<LegadoSourceCheckResult>>[];
      final targets = [for (var i = 0; i < 4; i++) _source('s$i.test')];
      final job = batch.run(
        targets,
        const LegadoCheckOptions(concurrency: 4),
        onStart: (source) {
          started.add(source.sourceId);
          if (started.length == 1) batch.pause();
        },
        validator: (_) {
          final gate = Completer<LegadoSourceCheckResult>();
          gates.add(gate);
          return gate.future;
        },
        onResult: (_, _) {},
      );
      await _turn();
      expect(started, isEmpty);
      batch.resume();
      await _turn();
      expect(started, [targets.first.sourceId]);
      expect(batch.paused, isTrue);
      gates.single.complete(_ok(targets.first));
      await _turn();
      expect(started, hasLength(1));
      batch.resume();
      await _turn();
      expect(started, hasLength(4));
      for (var i = 1; i < gates.length; i++) {
        gates[i].complete(_ok(targets[i]));
      }
      await job;
    },
  );

  test(
    'close wakes paused workers and ignores late validator errors',
    () async {
      final batch = LegadoCheckBatch();
      final gate = Completer<LegadoSourceCheckResult>();
      var started = 0;
      var results = 0;
      final job = batch.run(
        [_source('first.test'), _source('second.test')],
        const LegadoCheckOptions(concurrency: 1),
        validator: (_) {
          started++;
          return gate.future;
        },
        onResult: (_, _) => results++,
      );
      batch.pause();
      batch.close();
      batch.close();
      await job.timeout(const Duration(seconds: 1));
      expect(batch.paused, isFalse);
      batch.resume();
      batch.pause();
      expect(batch.paused, isFalse);
      gate.completeError(StateError('late custom validator error'));
      await _turn();
      expect(started, 1);
      expect(results, 0);
      await batch.run(
        [_source('third.test')],
        LegadoCheckOptions.quick,
        validator: (source) async {
          started++;
          return _ok(source);
        },
        onResult: (_, _) => results++,
      );
      expect(started, 1);
    },
  );

  test(
    'close before a paused run completes without claiming sources',
    () async {
      final batch = LegadoCheckBatch()..pause();
      var started = false;
      final job = batch.run(
        [_source('queued.test')],
        LegadoCheckOptions.quick,
        onStart: (_) => started = true,
        onResult: (_, _) => fail('closed batch published a result'),
      );
      batch.close();
      await job.timeout(const Duration(seconds: 1));
      expect(started, isFalse);
      expect(batch.paused, isFalse);
    },
  );

  test(
    'busy hostname variants do not block other hosts or exceed the global budget',
    () async {
      final targets = [
        _source('busy.test', '/1'),
        _source('busy.test:8443', '/2'),
        _source('busy.test', '/3', 'http'),
        _source('busy.test', '/4#variant'),
        _source('other.test', '/1'),
        _source('other.test', '/2'),
        _source('third.test'),
      ];
      final gates = {
        for (final source in targets)
          source.sourceId: Completer<LegadoSourceCheckResult>(),
      };
      final started = <String>[];
      final activeByHost = <String, int>{};
      var active = 0;
      var peak = 0;
      final job = LegadoCheckBatch().run(
        targets,
        const LegadoCheckOptions(concurrency: 4),
        validator: (source) async {
          started.add(source.sourceId);
          final host = Uri.parse(source.bookSourceUrl).host;
          final count = activeByHost.update(
            host,
            (n) => n + 1,
            ifAbsent: () => 1,
          );
          expect(count, lessThanOrEqualTo(2));
          active++;
          if (active > peak) peak = active;
          expect(active, lessThanOrEqualTo(4));
          try {
            return await gates[source.sourceId]!.future;
          } finally {
            active--;
            activeByHost[host] = activeByHost[host]! - 1;
          }
        },
        onResult: (_, _) {},
      );
      expect(started, hasLength(4));
      expect(
        started.where((url) => Uri.parse(url).host == 'busy.test'),
        hasLength(2),
      );
      expect(started, contains(_source('other.test', '/1').sourceId));
      expect(started, contains(_source('third.test').sourceId));
      for (final source in targets) {
        gates[source.sourceId]!.complete(_ok(source));
      }
      await job;
      expect(started, hasLength(targets.length));
      expect(peak, 4);
      expect(active, 0);
    },
  );

  test('a single busy host never consumes an unrelated free slot', () async {
    final blocked = Completer<LegadoSourceCheckResult>();
    final started = <String>[];
    var otherDone = false;
    final sources = [
      _source('busy.test', '/1'),
      _source('busy.test', '/2'),
      _source('busy.test', '/3'),
      _source('free.test'),
    ];
    final job = LegadoCheckBatch(maxConcurrentPerHost: 1).run(
      sources,
      const LegadoCheckOptions(concurrency: 2),
      validator: (source) {
        started.add(source.sourceId);
        return source.bookSourceUrl.contains('busy.test')
            ? blocked.future
            : Future.value(_ok(source));
      },
      onResult: (source, _) {
        if (source.bookSourceUrl.contains('free.test')) otherDone = true;
      },
    );
    await _turn();
    expect(started, [sources.first.sourceId, sources.last.sourceId]);
    expect(otherDone, isTrue);
    blocked.complete(_ok(sources.first));
    await job;
    expect(started, hasLength(4));
  });

  test(
    'custom timeout records a network failure and consumes late errors',
    () async {
      final late = Completer<LegadoSourceCheckResult>();
      final results = <LegadoSourceCheckResult>[];
      final targets = [_source('slow.test'), _source('fast.test')];
      await LegadoCheckBatch().run(
        targets,
        const LegadoCheckOptions(
          concurrency: 1,
          timeout: Duration(milliseconds: 15),
        ),
        validator: (source) =>
            source == targets.first ? late.future : Future.value(_ok(source)),
        onResult: (_, result) => results.add(result),
      );
      expect(results, hasLength(2));
      expect(results.first.issue, LegadoCheckIssue.network);
      expect(results.last.ok, isTrue);
      late.completeError(StateError('late timed-out validator error'));
      await _turn();
      expect(results, hasLength(2));
    },
  );

  test(
    'closing a real probe aborts its HTTP request and leaves queued sources untouched',
    () async {
      final requested = Completer<void>();
      final aborted = Completer<void>();
      var requests = 0;
      final client = MockClient.streaming((request, body) async {
        await body.drain<void>();
        requests++;
        if (!requested.isCompleted) requested.complete();
        await (request as http.Abortable).abortTrigger!;
        aborted.complete();
        throw http.RequestAbortedException(request.url);
      });
      final batch = LegadoCheckBatch();
      await http.runWithClient(() async {
        final job = batch.run(
          [_source('live.test', '/1'), _source('live.test', '/2')],
          LegadoCheckOptions.quick.copyWith(concurrency: 1),
          onResult: (_, _) => fail('closed request published a result'),
        );
        await requested.future.timeout(const Duration(seconds: 2));
        batch.pause();
        batch.close();
        await job.timeout(const Duration(seconds: 2));
        await aborted.future.timeout(const Duration(seconds: 2));
      }, () => client);
      expect(aborted.isCompleted, isTrue);
      expect(requests, 1);
    },
  );

  test(
    '4096 sources complete with bounded parallelism and linear host scheduling',
    () async {
      final timer = Stopwatch()..start();
      var active = 0;
      var peak = 0;
      var results = 0;
      final targets = [
        for (var i = 0; i < 4096; i++) _source('host${i % 64}.test', '/$i'),
      ];
      await LegadoCheckBatch().run(
        targets,
        LegadoCheckOptions.quick,
        validator: (source) async {
          active++;
          if (active > peak) peak = active;
          await Future<void>.value();
          active--;
          return _ok(source);
        },
        onResult: (_, _) => results++,
      );
      timer.stop();
      expect(results, 4096);
      expect(peak, 16);
      expect(active, 0);
      expect(timer.elapsed, lessThan(const Duration(seconds: 10)));
      // This fixture measures scheduling overhead without external network noise.
      debugPrint(
        '4096 local source checks completed in ${timer.elapsedMilliseconds}ms',
      );
    },
  );
}

LegadoBookSource _source(
  String host, [
  String path = '',
  String scheme = 'https',
]) => LegadoBookSource(
  bookSourceName: '$host$path',
  bookSourceUrl: '$scheme://$host$path',
  searchUrl: '/search?q={{key}}',
  ruleSearch: const LegadoSearchRule(
    bookList: 'a',
    name: 'text',
    bookUrl: 'href',
  ),
);

LegadoSourceCheckResult _ok(LegadoBookSource source) =>
    LegadoSourceCheckResult(sourceUrl: source.sourceId, ok: true, elapsedMs: 1);

Future<void> _turn() => Future<void>.delayed(Duration.zero);
