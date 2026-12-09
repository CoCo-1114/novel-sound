import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:fqapp/services/api_client.dart';
import 'package:fqapp/services/backend_service.dart';
import 'package:fqapp/services/backend_transport.dart';
import 'package:fqapp/src/rust/api.dart' as rust;
import 'package:fqapp/src/rust/frb_generated.dart';

/// Real Dart -> flutter_rust_bridge -> Rust integration against the host build
/// of the core using an isolated runtime with no installed plugins.
///
/// Run it through `scripts/run_rust_host_tests.ps1` (or `.sh`), which builds
/// the host cdylib first. When the library is absent these tests are reported
/// as SKIPPED, never as passed - the Android ARM64 library is only verified on
/// a device.

String hostLibraryPath() {
  final override = Platform.environment['FQAPP_RUST_HOST_LIB'];
  if (override != null && override.isNotEmpty) return override;
  final name = Platform.isWindows
      ? 'fqapi_core.dll'
      : Platform.isMacOS
      ? 'libfqapi_core.dylib'
      : 'libfqapi_core.so';
  return 'rust/target/debug/$name';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final libraryPath = hostLibraryPath();
  final skipReason = File(libraryPath).existsSync()
      ? null
      : 'host Rust core not built at $libraryPath; run '
            'scripts/run_rust_host_tests.ps1 (or .sh) first';

  late Directory root;

  setUpAll(() async {
    if (skipReason != null) return;
    await RustLib.init(externalLibrary: ExternalLibrary.open(libraryPath));
    // Tell the transport the process-wide runtime is up, so its own
    // idempotent loader does not try to initialize the bridge a second time.
    RustBackendTransport.markRuntimeReady();
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('fqapp-rust-host-');
    Directory('${root.path}/backend/config').createSync(recursive: true);
    Directory('${root.path}/backend/src').createSync(recursive: true);
    File(
      '${root.path}/backend/config/config.json',
    ).writeAsStringSync('{"port":0}');
    File('${root.path}/backend/src/ok.txt').writeAsStringSync('0123456789');
    File(
      '${root.path}/backend/outside.txt',
    ).writeAsStringSync('OFFLINE_TEST_MARKER');
  });

  tearDown(() async {
    await rust.shutdown();
    try {
      root.deleteSync(recursive: true);
    } on FileSystemException {
      // A dropped handle must not turn a passing test red.
    }
  });

  Future<String> startCore() => rust.init(
    configPath: '${root.path}/backend/config/config.json',
    poolPath: '',
    filterPath: '',
    runtimeDir: '${root.path}/backend',
    port: 0,
    lanShare: false,
    mockUpstreamOrigin: '',
  );

  String bodyOf(rust.BridgeResponse response) =>
      utf8.decode(response.body, allowMalformed: true);

  test(
    'the real FFI path starts, serves static files and requires a plugin for books',
    () async {
      final started = await startCore();
      expect(started, 'running');
      expect(await rust.status(), 'running');
      expect(await rust.baseUrl(), startsWith('http://127.0.0.1:'));

      // /health is answered by the Rust core with no upstream involvement.
      final health = await rust.request(
        requestId: 'host-health',
        method: 'GET',
        path: '/health',
        query: '',
        body: Uint8List(0),
        timeoutMs: 0,
      );
      expect(health.status, 200);
      expect(jsonDecode(bodyOf(health))['status'], 'ok');

      // Static file served over FFI (the body is materialised by the core).
      final file = await rust.request(
        requestId: 'host-file',
        method: 'GET',
        path: '/src/ok.txt',
        query: '',
        body: Uint8List(0),
        timeoutMs: 0,
      );
      expect(file.status, 200);
      expect(bodyOf(file), '0123456789');

      // Path confinement holds on the FFI path too.
      final escaped = await rust.request(
        requestId: 'host-escape',
        method: 'GET',
        path: '/src/../outside.txt',
        query: '',
        body: Uint8List(0),
        timeoutMs: 0,
      );
      expect(escaped.status, 404);
      expect(bodyOf(escaped), isNot(contains('OFFLINE_TEST_MARKER')));

      final book = await rust.request(
        requestId: 'host-book',
        method: 'GET',
        path: '/api/v1/books/example/detail',
        query: '',
        body: Uint8List(0),
        timeoutMs: 0,
      );
      expect(book.status, 503);
      expect(jsonDecode(bodyOf(book))['error'], '请先导入支持此功能的书源插件');
    },
    skip: skipReason,
  );

  test('cancelling before a bridge request prevents dispatch', () async {
    await startCore();
    const requestId = 'pre-cancelled-host-request';
    expect(await rust.cancel(requestId: requestId), isFalse);
    final response = await rust.request(
      requestId: requestId,
      method: 'GET',
      path: '/health',
      query: '',
      body: Uint8List(0),
      timeoutMs: 0,
    );
    expect(response.status, 499);
  }, skip: skipReason);

  test('shutdown and restart produce a working core again', () async {
    expect(await startCore(), 'running');
    final firstBase = await rust.baseUrl();
    final beforeRestart = await rust.request(
      requestId: 'before-restart',
      method: 'GET',
      path: '/health',
      query: '',
      body: Uint8List(0),
      timeoutMs: 0,
    );
    expect(beforeRestart.status, 200);

    await rust.shutdown();
    expect(await rust.status(), 'starting');
    expect(await rust.baseUrl(), isEmpty);

    expect(await startCore(), 'running');
    expect(await rust.baseUrl(), startsWith('http://127.0.0.1:'));
    final afterRestart = await rust.request(
      requestId: 'after-restart',
      method: 'GET',
      path: '/health',
      query: '',
      body: Uint8List(0),
      timeoutMs: 0,
    );
    expect(afterRestart.status, 200);
    expect(firstBase, isNotEmpty);
  }, skip: skipReason);

  test(
    'BackendService and ApiClient work end to end over the real core',
    () async {
      final backend = BackendService(
        assets: _HostAssets(),
        supportDirectory: () async => root,
        transport: RustBackendTransport(),
        startupTimeout: const Duration(seconds: 10),
      );
      await backend.start();
      expect(backend.isRunning, isTrue);
      expect(backend.usesRustTransport, isTrue);

      final api = ApiClient(transport: backend.transport);
      expect(await api.health(), isTrue);

      await expectLater(api.search('测试'), throwsA(isA<ApiException>()));

      await backend.stop();
      expect(backend.isRunning, isFalse);
    },
    skip: skipReason,
  );
}

/// Minimal bundle so BackendService's deployment step has real files to copy.
class _HostAssets extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    final contents = key == 'assets/config/config.json' ? '{"port":0}' : null;
    if (contents == null) {
      throw StateError('unexpected asset request: $key');
    }
    return ByteData.sublistView(Uint8List.fromList(utf8.encode(contents)));
  }
}
