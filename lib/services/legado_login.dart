import 'dart:convert';

import '../models/legado_book_source.dart';
import 'legado_http_client.dart';
import 'legado_js_engine.dart';
import 'legado_source_store.dart';
import 'legado_webview_client.dart';

class LegadoLoginField {
  LegadoLoginField(Map row)
    : name = row['name']?.toString().trim() ?? '',
      type = row['type']?.toString() ?? 'text',
      action = row['action']?.toString() ?? '',
      initial = row['default']?.toString() ?? '',
      options = row['chars'] is List
          ? (row['chars'] as List).whereType<String>().toSet().toList()
          : const [];

  final String name, type, initial, action;
  final List<String> options;
  bool get button => type == 'button';
  String get off => options.firstOrNull ?? 'false';
  String get on => options.elementAtOrNull(1) ?? 'true';
}

/// One user-initiated interaction. An old dialog cannot restore state after
/// clearing a session or removing its source.
class LegadoLogin {
  LegadoLogin(this.source) : _store = LegadoSourceStore.instance {
    _version = _store.sessionVersion(source.sourceKey);
  }

  final LegadoBookSource source;
  final LegadoSourceStore _store;
  late int _version;
  LegadoHttpClient? _client;

  Future<T> _attempt<T>(
    Future<T> Function(LegadoJsEngine, LegadoSourceStore) action, {
    required bool publish,
  }) {
    return _store.withLoginSession(
      source.sourceKey,
      (draft) async {
        _check();
        final client = _client = LegadoHttpClient(store: draft);
        try {
          final value = await action(
            LegadoJsEngine(httpClient: client, store: draft),
            draft,
          );
          _check();
          return value;
        } finally {
          client.close();
          _client = null;
        }
      },
      publish: publish,
      onPublished: (version) => _version = version,
    );
  }

  bool _closed = false;
  bool get remembered => _store.loginForms.remembered(source);

  void close() {
    _closed = true;
    _client?.close();
  }

  void _check() {
    if (_closed || _version != _store.sessionVersion(source.sourceKey)) {
      throw StateError('登录页面已过期，请重新打开');
    }
    if (LegadoBackgroundProbe.current != null) {
      throw const LegadoWebViewUnavailableException('请从书源管理手动登录');
    }
    if (LegadoWebViewClient.isProtectedHost(source.bookSourceUrl)) {
      throw StateError('不支持在书源中登录应用账号站点');
    }
  }

  static String _unwrap(String raw) {
    final text = raw.trim();
    final lower = text.toLowerCase();
    if (lower.startsWith('@js:')) return text.substring(4);
    if (lower.startsWith('<js>') && lower.endsWith('</js>')) {
      return text.substring(4, text.length - 5);
    }
    return text;
  }

  bool get scripted {
    final raw = source.loginUrl.trim().toLowerCase();
    return raw.startsWith('@js:') ||
        raw.startsWith('<js>') ||
        (source.loginUi.isNotEmpty && raw.contains('function'));
  }

  String get _definitions => scripted ? _unwrap(source.loginUrl) : '';
  bool get dynamicForm =>
      source.loginUi.trimLeft().toLowerCase().startsWith(RegExp(r'@js:|<js>'));

  Uri? get webPage {
    if (scripted || source.loginUrl.trim().isEmpty) return null;
    var page = source.loginUrl.trim();
    if (page.startsWith('{')) {
      final json = jsonDecode(page);
      if (json is! Map || json['url'] is! String) {
        throw const FormatException('登录地址无效');
      }
      page = (json['url'] as String).trim();
    }
    final uri = Uri.parse(source.bookSourceUrl).resolve(page);
    if (page.isEmpty ||
        !const ['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        LegadoWebViewClient.isProtectedHost(uri.toString())) {
      throw const FormatException('登录地址无效');
    }
    if (!source.sharesOrigin(uri)) {
      throw const FormatException('登录网页与书源不同站，无法保存登录状态');
    }
    if (!source.enabledCookieJar) {
      throw const FormatException('请先在书源设置中启用独立 Cookie');
    }
    return uri;
  }

  LegadoJsContext _context(Map<String, String> values) => LegadoJsContext(
    source: source,
    baseUrl: source.bookSourceUrl,
    result: Map<String, String>.of(values),
  );

  Future<({List<LegadoLoginField> fields, Map<String, String> values})>
  load() async {
    _check();
    final page = webPage;
    if (source.loginUi.trim().isEmpty) {
      if (!scripted && page == null) throw const FormatException('书源没有登录设置');
      return (fields: const <LegadoLoginField>[], values: <String, String>{});
    }
    final existing = await _store.loginForms.read(source) ?? <String, String>{};
    _check();
    Object? rows = source.loginUi;
    if (dynamicForm) {
      rows = await _attempt<dynamic>(
        (engine, _) => engine.eval(
          '$_definitions\n${_unwrap(source.loginUi)}',
          _context(existing),
          loginDraft: existing,
        ),
        publish: false,
      );
      _check();
    }
    if (rows is String) rows = jsonDecode(rows);
    if (rows is! List || rows.isEmpty || rows.length > 100) {
      throw const FormatException('无法读取登录表单');
    }
    final fields = rows.whereType<Map>().map(LegadoLoginField.new).toList();
    if (fields.length != rows.length || fields.any((f) => f.name.isEmpty)) {
      throw const FormatException('登录表单字段无效');
    }
    final values = <String, String>{
      for (final field in fields)
        if (!field.button) field.name: existing[field.name] ?? field.initial,
    };
    return (fields: fields, values: values);
  }

  Future<void> submit(
    Map<String, String> fields, {
    required bool remember,
    String? action,
  }) async {
    _check();
    final values = Map<String, String>.of(fields);
    await _attempt((engine, draft) async {
      final ctx = _context(values);
      if (action != null || scripted) {
        if (action != null && action.trim().isEmpty) {
          throw const FormatException('按钮未设置操作');
        }
        final call = action == null
            ? "if (typeof login != 'function') throw 'login';\nlogin()"
            : _unwrap(action);
        final value = await engine.eval(
          '$_definitions\n$call',
          ctx,
          loginDraft: values,
        );
        _check();
        if (value == false) throw StateError('书源拒绝了本次操作');
      } else if (webPage case final page?) {
        final headers = await engine.resolveSourceHeaders(ctx);
        _check();
        final result = await LegadoWebViewClient.fetch(
          source: source,
          url: page.toString(),
          interactive: true,
          title: source.bookSourceName,
          headers: headers,
          store: draft,
        );
        _check();
        if (result.statusCode >= 400 ||
            !source.sharesOrigin(Uri.tryParse(result.url)) ||
            !source.enabledCookieJar ||
            result.cookieHeader.isEmpty) {
          throw StateError('未获得同站登录状态');
        }
      }
      if (action == null && source.loginUi.isNotEmpty) {
        await _store.loginForms.save(source, values, remember: remember);
        _check();
      }
    }, publish: true);
  }
}
