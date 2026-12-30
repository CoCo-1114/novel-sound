import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:js_interpreter/js_interpreter.dart' show JSInterpreter;

import '../models/legado_book_source.dart';
import 'legado_http_client.dart';
import 'legado_public_http.dart';
import 'legado_webview_client.dart';
import 'reader_search_isolate.dart';

/// Download only literal library URLs. This transport has no reference to
/// the source HTTP client, login headers, cookies or template expander.
class LegadoJsLibrary {
  LegadoJsLibrary({
    http.Client Function(InternetAddress)? clientFactory,
    DateTime Function()? now,
  }) : _clientFactory = clientFactory ?? createPinnedLegadoClient,
       _now = now ?? DateTime.now;

  final http.Client Function(InternetAddress) _clientFactory;
  final DateTime Function() _now;
  static const _maxBytes = 256 * 1024;
  static const _timeout = Duration(seconds: 10);
  final _cache = <String, _LibraryEntry>{};

  static List<Uri>? _dictionary(String library) {
    final raw = library.trim();
    if (!raw.startsWith('{') || !raw.endsWith('}')) return null;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      // A block of ordinary inline JavaScript can also start with '{'.
      return null;
    }
    if (decoded is! Map || decoded.isEmpty) return null;
    if (decoded.length > 8) throw const FormatException('jsLib 最多加载 8 个库');
    return [for (final value in decoded.values) _libraryUri(value)];
  }

  static Uri _libraryUri(Object? value) {
    final uri = value is String ? Uri.tryParse(value.trim()) : null;
    if (value is! String ||
        value.length > 2048 ||
        value.contains(RegExp(r'[{}\r\n]')) ||
        uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        LegadoWebViewClient.isProtectedHost(uri.host)) {
      throw const FormatException('jsLib 字典只接受固定的公网 HTTPS 地址');
    }
    return uri;
  }

  Future<List<String>> _download(List<Uri> urls) async {
    final token = LegadoHttpCancellation.current;
    final probe = LegadoBackgroundProbe.current;
    final stop = Completer<void>();
    void cancel() {
      if (!stop.isCompleted) stop.complete();
    }

    Future<List<String>> read() async {
      final scripts = <String>[];
      var remaining = _maxBytes;
      for (final url in urls) {
        final literal = InternetAddress.tryParse(url.host);
        final addresses = literal == null
            ? await InternetAddress.lookup(url.host)
            : [literal];
        if (stop.isCompleted) throw http.RequestAbortedException();
        if (addresses.isEmpty || !addresses.every(isPublicLegadoAddress)) {
          throw const FormatException('jsLib 不允许本地、内网或保留地址');
        }
        final client = _clientFactory(addresses.first);
        try {
          final request = http.AbortableRequest(
            'GET',
            url,
            abortTrigger: stop.future,
          )..followRedirects = false;
          final response = await client.send(request);
          if (response.statusCode != 200 || response.isRedirect) {
            throw StateError('jsLib 下载失败（HTTP ${response.statusCode}），不跟随跳转');
          }
          final bytes = <int>[];
          await for (final chunk in response.stream) {
            remaining -= chunk.length;
            if (remaining < 0) {
              throw const FormatException('jsLib 总大小超过 256 KB');
            }
            bytes.addAll(chunk);
          }
          final source = utf8.decode(bytes);
          if (source.trim().isEmpty) throw const FormatException('jsLib 内容为空');
          scripts.add(source);
        } finally {
          client.close();
        }
      }
      return scripts;
    }

    token?.check();
    probe?.check();
    token?.register(cancel);
    try {
      final work = Future.any([
        read(),
        stop.future.then<List<String>>(
          (_) => throw http.RequestAbortedException(),
        ),
      ]);
      return await (probe?.untilCancelled(work) ?? work).timeout(_timeout);
    } on http.ClientException catch (error) {
      token?.check();
      throw StateError('jsLib 下载失败（${error.runtimeType}）');
    } finally {
      token?.unregister(cancel);
      cancel();
    }
  }

  /// Cache text only. Each evaluation runs in a fresh, bounded interpreter
  /// without bootstrap, shared variables, host callbacks or network access.
  Future<List<String>?> load(LegadoBookSource source, int version) async {
    final key = source.sourceKey;
    final cached = _cache.remove(key);
    if (cached != null &&
        cached.version == version &&
        cached.library == source.jsLib &&
        _now().isBefore(cached.expires)) {
      _cache[key] = cached;
      return cached.scripts;
    }
    final urls = _dictionary(source.jsLib);
    if (urls == null) return null;
    final scripts = List<String>.unmodifiable(await _download(urls));
    if (_cache.length >= 16) _cache.remove(_cache.keys.first);
    _cache[key] = _LibraryEntry(
      source.jsLib,
      version,
      _now().add(const Duration(minutes: 15)),
      scripts,
    );
    return scripts;
  }

  Future<Object?> evaluate(
    List<String> scripts,
    String code,
    Map<String, Object?> bindings,
  ) async {
    final token = LegadoHttpCancellation.current;
    final probe = LegadoBackgroundProbe.current;
    token?.check();
    probe?.check();
    final stop = ReaderSearchCancellation();
    token?.register(stop.cancel);
    try {
      final work = runReaderSearchBounded<Object?>(
        _runLibrary,
        (scripts, code, bindings),
        deadline: const Duration(seconds: 3),
        cancellation: stop,
      );
      return await (probe?.untilCancelled(work) ?? work);
    } on StateError {
      token?.check();
      probe?.check();
      throw StateError('远端 jsLib 仅支持独立计算脚本，请检查语法和宿主接口调用');
    } finally {
      token?.unregister(stop.cancel);
      stop.cancel();
    }
  }
}

class _LibraryEntry {
  const _LibraryEntry(this.library, this.version, this.expires, this.scripts);
  final String library;
  final int version;
  final DateTime expires;
  final List<String> scripts;
}

Object? _runLibrary(Object? input) {
  final (scripts, code, bindings) =
      input as (List<String>, String, Map<String, Object?>);
  final runtime = JSInterpreter();
  for (final script in scripts) {
    runtime.eval(script);
  }
  bindings.forEach(runtime.setGlobal);
  return runtime.evalToDart(code);
}
