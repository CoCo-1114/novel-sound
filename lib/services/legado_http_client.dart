import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:charset/charset.dart' show gbk;
import 'package:http/http.dart' as http;

import '../models/legado_book_source.dart';
import 'backend_transport.dart' show BackendRequest;
import 'legado_charset.dart';
import 'legado_source_store.dart';
import 'legado_webview_client.dart';

/// Parsed Legado URL specification: `url,{"method":"POST","body":"...","headers":{...},"charset":"gbk","webView":true}`.
class LegadoRequestSpec {
  const LegadoRequestSpec({
    required this.url,
    this.method = 'GET',
    this.body,
    this.headers = const {},
    this.charsetName = '',
    this.binaryResponse = false,
    this.useWebView = false,
    this.webJs = '',
    this.sourceRegex = '',
    this.webViewDelayTime = 0,
    this.js = '',
    this.bodyJs = '',
    this._retry,
  });

  final String url;
  final String method;
  final String? body;
  final Map<String, String> headers;
  final String charsetName;
  final bool binaryResponse;
  final bool useWebView;
  final String webJs;
  final String sourceRegex;
  final int webViewDelayTime;
  final String js;
  final String bodyJs;
  // An explicit 0 disables even the single broken connection recovery.
  final int? _retry;
  int get retry => _retry ?? 0;

  LegadoRequestSpec copyWith({
    String? url,
    bool? useWebView,
    String? webJs,
    String? sourceRegex,
  }) => LegadoRequestSpec(
    url: url ?? this.url,
    method: method,
    body: body,
    headers: headers,
    charsetName: charsetName,
    binaryResponse: binaryResponse,
    useWebView: useWebView ?? this.useWebView,
    webJs: webJs ?? this.webJs,
    sourceRegex: sourceRegex ?? this.sourceRegex,
    webViewDelayTime: webViewDelayTime,
    js: js,
    bodyJs: bodyJs,
    retry: _retry,
  );
}

/// dart:io writes Uri.query verbatim. Uri.parse normally converts Legado's
/// non-RFC %uXXXX into %25uXXXX and unescapes ASCII-looking bytes inside
/// encoded Big5 and GB18030 characters (e.g. %95%34%B2%35) as well as
/// values already encoded in a script (e.g. java.encodeURI("~")). Preserve
/// only the strictly checked ASCII query on the wire, never the raw authority,
/// path or fragment. Origin comparisons and redirects still use a normal Uri.
final class _EncodedQueryUri implements Uri {
  _EncodedQueryUri(this._uri, this.query);

  final Uri _uri;
  @override
  final String query;
  static final _escaped = RegExp(
    r'^(?:[a-zA-Z0-9=&]|%u[0-9a-fA-F]{3,4}|%[0-9a-fA-F]{2})+$',
  );
  static final _encoded = RegExp(
    r"^(?:[A-Za-z0-9._~!$&'()*+,;=:@/?-]|%[0-9a-fA-F]{2})+$",
  );

  // A relative link or a Location header may already contain the encoded
  // bytes of a script's result. Keep only a valid query, never the fragment.
  static String? encodedQuery(String url) {
    final start = url.indexOf('?');
    if (start < 0) return null;
    final hash = url.indexOf('#');
    if (hash >= 0 && hash < start) return null;
    final query = url.substring(start + 1, hash < 0 ? null : hash);
    if (!query.contains('%')) return null;
    final encoded = query.replaceAllMapped(
      RegExp(r'[^\x21-\x7E]+'),
      (m) => Uri.encodeComponent(m[0]!),
    );
    return _encoded.hasMatch(encoded) ? encoded : null;
  }

  static Uri forRequest(LegadoRequestSpec spec, Uri parsed) {
    if (!parsed.hasQuery || !spec.url.contains('%')) return parsed;
    final escape = spec.charsetName.toLowerCase() == 'escape';
    final raw = spec.url.substring(spec.url.indexOf('?') + 1).split('#').first;
    final allowed = escape ? _escaped : _encoded;
    if (parsed.query == raw || !allowed.hasMatch(raw)) return parsed;
    return _EncodedQueryUri(parsed.removeFragment(), raw);
  }

  @override
  String toString() => '${_uri.replace(query: '')}$query';
  @override
  Uri removeFragment() => this;
  @override
  String get scheme => _uri.scheme;
  @override
  String get authority => _uri.authority;
  @override
  String get userInfo => _uri.userInfo;
  @override
  String get host => _uri.host;
  @override
  int get port => _uri.port;
  @override
  String get path => _uri.path;
  @override
  String get fragment => _uri.fragment;
  @override
  List<String> get pathSegments => _uri.pathSegments;
  @override
  Map<String, String> get queryParameters => _uri.queryParameters;
  @override
  Map<String, List<String>> get queryParametersAll => _uri.queryParametersAll;
  @override
  bool get isAbsolute => _uri.isAbsolute;
  @override
  bool get hasScheme => _uri.hasScheme;
  @override
  bool get hasAuthority => _uri.hasAuthority;
  @override
  bool get hasPort => _uri.hasPort;
  @override
  bool get hasQuery => true;
  @override
  bool get hasFragment => false;
  @override
  bool get hasEmptyPath => _uri.hasEmptyPath;
  @override
  bool get hasAbsolutePath => _uri.hasAbsolutePath;
  @override
  String get origin => _uri.origin;
  @override
  bool isScheme(String scheme) => _uri.isScheme(scheme);
  @override
  String toFilePath({bool? windows}) => _uri.toFilePath(windows: windows);
  @override
  UriData? get data => _uri.data;
  @override
  Uri resolve(String reference) => _uri.resolve(reference);
  @override
  Uri resolveUri(Uri reference) => _uri.resolveUri(reference);
  @override
  Uri normalizePath() => _uri.normalizePath();
  @override
  Uri replace({
    String? scheme,
    String? userInfo,
    String? host,
    int? port,
    String? path,
    Iterable<String>? pathSegments,
    String? query,
    Map<String, dynamic>? queryParameters,
    String? fragment,
  }) => _uri.replace(
    scheme: scheme,
    userInfo: userInfo,
    host: host,
    port: port,
    path: path,
    pathSegments: pathSegments,
    query: query,
    queryParameters: queryParameters,
    fragment: fragment,
  );
}

/// Decoded HTTP response returned by [LegadoHttpClient].
class LegadoHttpResponse {
  const LegadoHttpResponse({
    required this.url,
    required this.statusCode,
    required this.body,
    required this.bodyBytes,
    required this.headers,
    this.redirected = false,
  });

  final String url;
  final int statusCode;
  final String body;
  final Uint8List bodyBytes;
  final Map<String, String> headers;
  final bool redirected;

  LegadoHttpResponse withBody(String value) => LegadoHttpResponse(
    url: url,
    statusCode: statusCode,
    body: value,
    bodyBytes: utf8.encode(value),
    headers: headers,
    redirected: redirected,
  );
}

/// Preserve the failure message for callers that handle [StateError], while
/// letting batch downloads distinguish a missing page from a rate limit.
class LegadoHttpStatusError extends StateError {
  LegadoHttpStatusError(this.statusCode, super.message);

  final int statusCode;
}

/// One source operation, including queued session work and JS requests.
/// WebView policy is independent of cancellation (see LegadoBackgroundProbe).
class LegadoHttpCancellation extends BackendRequest {
  static final _key = Object();
  static LegadoHttpCancellation? get current =>
      Zone.current[_key] as LegadoHttpCancellation?;

  Future<T> run<T>(Future<T> Function() task) =>
      runZoned(task, zoneValues: {_key: this});

  void check() {
    if (isCancelled) throw http.RequestAbortedException();
  }

  Future<T> _untilCancelled<T>(Future<T> task) => Future.any<T>([
    task,
    whenCancelled.then<T>((_) => throw http.RequestAbortedException()),
  ]);
}

/// One fixed request window per source, shared by search, reader and prefetch
/// clients. A timer releases waiters without blocking the UI isolate.
class _SourceRequestWindow {
  _SourceRequestWindow(this.limit, this.intervalMs);

  final int limit;
  final int intervalMs;
  int used = 0;
  final expired = Completer<void>();
  late final Timer timer;

  static final _active = <String, _SourceRequestWindow>{};

  static Future<void> acquire(
    LegadoBookSource source,
    Stopwatch? callTimer,
    Duration timeout,
  ) async {
    final fields = source.concurrentRate.split('/');
    if (fields.length > 2) return;
    final limit = fields.length == 1 ? 1 : int.tryParse(fields.first.trim());
    final intervalMs = int.tryParse(fields.last.trim());
    if (limit == null || limit <= 0 || intervalMs == null || intervalMs <= 0) {
      return;
    }
    // Multiple local variants of one website share its request budget.
    final key = source.bookSourceUrl.trim();
    final cancellation = LegadoHttpCancellation.current;
    while (true) {
      LegadoBackgroundProbe.current?.check();
      cancellation?.check();
      var window = _active[key];
      if (window == null ||
          window.limit != limit ||
          window.intervalMs != intervalMs) {
        if (window != null) {
          window.timer.cancel();
          window.expired.complete();
        }
        window = _SourceRequestWindow(limit, intervalMs);
        _active[key] = window;
        window.timer = Timer(Duration(milliseconds: intervalMs), () {
          _active.remove(key)?.expired.complete();
        });
      }
      if (window.used < limit) {
        window.used++;
        return;
      }
      final probe = LegadoBackgroundProbe.current;
      final remaining = callTimer != null && callTimer.isRunning
          ? timeout - callTimer.elapsed
          : null;
      if (remaining != null && remaining <= Duration.zero) {
        throw TimeoutException('书源请求超时', timeout);
      }
      final expired = window.expired.future;
      var wait = probe == null
          ? expired
          : Future.any([expired, probe.abortTrigger]);
      wait = cancellation?._untilCancelled(wait) ?? wait;
      if (remaining != null) wait = wait.timeout(remaining);
      await wait;
    }
  }
}

/// HTTP client implementing Legado URL templates, charset encoding/decoding
/// (UTF-8/GBK/GB18030/Big5), custom headers, and per-source isolated cookies.
class LegadoHttpClient {
  LegadoHttpClient({http.Client? client, LegadoSourceStore? store})
    : _client = client ?? _createClient(),
      _ownsClient = client == null,
      _store = store ?? LegadoSourceStore.instance;

  static const _connectTimeout = Duration(seconds: 15);
  static const callTimeout = Duration(seconds: 60);

  // Keep http.runWithClient and any existing platform overrides. Only apply
  // the connection limit to native clients created inside this factory.
  static http.Client _createClient() {
    final parent = Zone.current;
    return HttpOverrides.runZoned(
      http.Client.new,
      createHttpClient: (context) {
        final client = parent.run(() => HttpClient(context: context));
        final configured = client.connectionTimeout;
        if (configured == null || configured > _connectTimeout) {
          client.connectionTimeout = _connectTimeout;
        }
        return client;
      },
    );
  }

  // Legado's default selects desktop markup. Mobile layouts often use
  // different selectors. Source headers and URL options still take priority.
  static const defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36';

  final http.Client _client;
  final bool _ownsClient;
  final LegadoSourceStore _store;
  bool _closed = false;

  void close() {
    _closed = true;
    if (_ownsClient) _client.close();
  }

  static final _pageToken = RegExp(r'\{\{\s*page\s*\}\}');
  static final _keyToken = RegExp(r'\{\{\s*key\s*\}\}');
  static final _searchTokens = RegExp(
    r'\{\{\s*(?:@get:\{?([^{}\s]+)\}?|([^{}]+?))\s*\}\}|\bsearch(?:Key|Page)\b(?!\s*=)',
  );
  // AnalyzeUrl's Java pagePattern uses "." without DOTALL. Keep multiline
  // text in angle brackets intact, including Java's Unicode line breaks.
  static final _pageChoices = RegExp(
    r'<([^<>,\r\n\u0085\u2028\u2029]*,[^<>\r\n\u0085\u2028\u2029]*)>',
  );

  static bool hasPageChoices(String template) =>
      _pageChoices.hasMatch(template);

  // A ternary inside {{...}} is not a URL delimiter.
  static int _templateQueryIndex(String template) {
    var query = template.indexOf('?');
    if (query < 0 || !template.contains('{{')) return query;
    for (final token in _searchTokens.allMatches(template)) {
      if (token.start > query) break;
      if (token.end > query) query = template.indexOf('?', token.end);
    }
    return query;
  }

  static final _jsonToken = RegExp(
    [
      r'"(?:[^"\\]|\\.)*"',
      _pageChoices.pattern,
      _searchTokens.pattern,
    ].join('|'),
  );

  /// Resolve [rawUrl] against [baseUrl] according to RFC 3986.
  static String resolveUrl(String baseUrl, String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('//')) {
      final scheme = Uri.tryParse(baseUrl)?.scheme ?? 'https';
      return '$scheme:$trimmed';
    }
    // Uri.resolve would otherwise percent-encode options on relative links.
    if (trimmed.contains(',')) {
      // A relative pagination link may contain an unquoted numeric page.
      // Validate its options now, but leave the page for the actual request.
      final (path, options) = splitUrlAndOptions(trimmed, page: 1);
      if (path != trimmed) {
        if (_pageToken.hasMatch(trimmed) || _keyToken.hasMatch(trimmed)) {
          return '${resolveUrl(baseUrl, path)}${trimmed.substring(path.length)}';
        }
        return '${resolveUrl(baseUrl, path)},${jsonEncode(options)}';
      }
    }
    final base = Uri.tryParse(
      baseUrl.contains(',') ? splitUrlAndOptions(baseUrl).$1 : baseUrl.trim(),
    );
    if (base == null) return trimmed;
    try {
      return base.resolve(trimmed).toString();
    } catch (_) {
      return trimmed;
    }
  }

  /// Encode [value] using the requested charset (GBK/GB2312/GB18030/Big5/UTF-8)
  /// as percent-encoded URI bytes, matching Legado's `charset` URL option.
  static String encodeQueryComponent(String value, {String charsetName = ''}) {
    final cs = charsetName.trim().toLowerCase();
    if (cs == 'escape') return _escape(value);
    final codec = LegadoCharset.chinese(cs);
    if (codec != null) {
      return value.replaceAllMapped(
        RegExp(r'[^a-zA-Z0-9_.~-]+'),
        (m) => _percentEncode(LegadoCharset.encode(m[0]!, codec)),
      );
    }
    return Uri.encodeComponent(value);
  }

  static String _percentEncode(List<int> bytes) => bytes
      .map((b) => '%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}')
      .join();

  // EncoderUtils.escape iterates UTF-16 units, including surrogate pairs.
  // Only ASCII alphanumerics survive. The hex digits are lowercase.
  static String _escape(String value) =>
      value.replaceAllMapped(RegExp(r'[^a-zA-Z0-9]'), (match) {
        final unit = match[0]!.codeUnitAt(0);
        final hex = unit.toRadixString(16);
        return unit < 256 ? '%${hex.padLeft(2, '0')}' : '%u$hex';
      });

  static final _encodedField = RegExp(r'^(?:[a-zA-Z0-9*_.-]|%[\da-fA-F]{2})*$');
  static final _unsafeForm = RegExp(r' |[^a-zA-Z0-9*_. -]+');

  // AnalyzeUrl only trusts pre-encoded form fields with the default charset.
  // Encode complete unsafe runs so even ASCII-looking GBK trail bytes escape.
  static String _formField(String value, String charset) {
    if (charset.isEmpty && _encodedField.hasMatch(value)) return value;
    if (charset == 'escape') return _escape(value);
    return _encodeForm(value, LegadoCharset.chinese(charset) ?? utf8);
  }

  /// JsExtensions.encodeURI invokes Java's URLEncoder on every call, even
  /// when the input is the percent-encoded result of a previous call.
  static String javaEncodeUri(String value, {String charsetName = 'UTF-8'}) {
    if (charsetName.isEmpty || charsetName.trim() != charsetName) return '';
    final codec = LegadoCharset.byName(charsetName);
    if (codec == null) return '';
    if (codec == ascii || codec == latin1) {
      // Java substitutes once per unrepresentable code point, including
      // supplementary characters represented by a UTF-16 surrogate pair.
      final limit = codec == ascii ? 0x7f : 0xff;
      value = String.fromCharCodes(
        value.runes.map((rune) => rune > limit ? 0x3f : rune),
      );
    }
    return _encodeForm(value, codec);
  }

  static String _encodeForm(String value, Encoding codec) {
    return value.replaceAllMapped(_unsafeForm, (m) {
      final text = m[0]!;
      if (text == ' ') return '+';
      return _percentEncode(LegadoCharset.encode(text, codec));
    });
  }

  // A bare keyword can be a number in a JSON body. Keep all other input as a
  // string, including leading zeros and integers that would lose precision.
  static String? _numericKey(String key) {
    final value = num.tryParse(key);
    return value != null && value.isFinite && value.toString() == key
        ? key
        : null;
  }

  // Skip quoted text, including escaped quotes in loose JSON. Only match
  // a whole value, never a property name or part of a string.
  static final _optionKey = RegExp(
    r'([:,\[]\s*)' +
        _keyToken.pattern +
        r'(?=\s*[,}\]])|' +
        _looseJsonToken.pattern,
  );

  /// Split a Legado URL expression into URL part and optional trailing JSON
  /// option object (`url,{...}`).
  static (String urlPart, Map<String, dynamic> options) splitUrlAndOptions(
    String rawExpr, {
    int? page,
    String key = '',
  }) {
    Map<String, dynamic>? parseOptions(String raw) {
      if (page != null) raw = raw.replaceAll(_pageToken, '$page');
      if (_keyToken.hasMatch(raw)) {
        // Never splice user text into options. String interpolation happens
        // once, after decoding the headers and body.
        late final replacement = _numericKey(key) ?? '"{{key}}"';
        raw = raw.replaceAllMapped(_optionKey, (match) {
          final prefix = match[1];
          return prefix == null ? match[0]! : '$prefix$replacement';
        });
      }
      return _tryDecodeLooseJsonObject(raw);
    }

    final trimmed = rawExpr.trim();
    // A comma before {{key}} or {{page}} is still part of the URL.
    if (trimmed.endsWith('}')) {
      final boundary = RegExp(r',\s*\{(?!\{)').firstMatch(trimmed);
      if (boundary != null) {
        final parsed = parseOptions(trimmed.substring(boundary.end - 1));
        if (parsed != null) {
          return (trimmed.substring(0, boundary.start).trim(), parsed);
        }
      }
    }
    return (trimmed, const {});
  }

  // Match complete strings before looking for bare object keys. A POST body
  // may itself be a JSON string with different quoting from the options.
  static final _looseJsonToken = RegExp(
    r'''"(?:[^"\\]|\\.)*"|'((?:[^'\\]|\\.)*)'|([{,]\s*)([a-zA-Z_][a-zA-Z0-9_]*)(?=\s*:)''',
  );
  static final _singleQuotedEscape = RegExp(r'''\\.|"''');

  static String _normalizeOptionToken(Match token) {
    if (token[3] != null) return '${token[2]}"${token[3]}"';
    // Gson's lenient fallback accepts line breaks inside quoted values.
    // Preserve those bytes for form encoding, leaving JSON layout alone.
    final value = (token[1] ?? token[0]!)
        .replaceAll('\r', r'\r')
        .replaceAll('\n', r'\n')
        .replaceAll('\t', r'\t');
    if (token[1] == null) return value;
    final escaped = value.replaceAllMapped(_singleQuotedEscape, (match) {
      return switch (match[0]) {
        r"\'" => "'",
        '"' => r'\"',
        _ => match[0]!,
      };
    });
    return '"$escaped"';
  }

  static Map<String, dynamic>? _tryDecodeLooseJsonObject(String raw) {
    try {
      final v = jsonDecode(raw);
      if (v is Map) return v.cast<String, dynamic>();
    } on FormatException {
      // Community Legado sources occasionally use single quotes or unquoted keys.
      try {
        final fixed = raw.replaceAllMapped(
          _looseJsonToken,
          _normalizeOptionToken,
        );
        final v = jsonDecode(fixed);
        if (v is Map) return v.cast<String, dynamic>();
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  /// Parse a Legado `header` JSON string (or loginHeader JSON) into a flat map.
  static Map<String, String> parseHeaderString(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const {};
    final map = _tryDecodeLooseJsonObject(trimmed);
    if (map == null) return const {};
    return {
      for (final e in map.entries)
        if (e.key.trim().isNotEmpty) e.key.trim(): e.value.toString(),
    };
  }

  /// Build a [LegadoRequestSpec] from a Legado URL template string, replacing
  /// `{{key}}`, `{{page}}`, `{{baseUrl}}`, and optional custom [variables].
  /// [expressionValues] maps complete placeholder tokens to the results of
  /// expressions already evaluated by the book service.
  static LegadoRequestSpec buildRequestSpec(
    String rawTemplate, {
    required String baseUrl,
    String key = '',
    int page = 1,
    Map<String, String> variables = const {},
    Map<String, String> expressionValues = const {},
    Map<String, String> sourceHeaders = const {},
  }) {
    final (rawUrlPart, opts) = splitUrlAndOptions(
      rawTemplate,
      page: page,
      key: key,
    );
    final charsetName = (opts['charset'] ?? '').toString().trim();
    final charset = charsetName.toLowerCase();
    final webView = opts['webView']?.toString().trim().toLowerCase() ?? '';
    final binaryResponse = opts['type']?.toString().trim().isNotEmpty ?? false;
    final useWebView =
        !binaryResponse &&
        webView.isNotEmpty &&
        webView != 'false' &&
        webView != '0';
    // AnalyzeUrl passes the original URL to WebView. The HTTP query encoder
    // uses charset separately, as do form fields and response decoding.
    final queryCharset = useWebView ? '' : charset;
    late final queryKey = encodeQueryComponent(key, charsetName: queryCharset);
    late final pathKey = Uri.encodeComponent(key);

    // Select the page before locating a query that might only occur on
    // subsequent pages. Never re-evaluate alternatives in user input.
    String selectPage(String input) =>
        input.replaceAllMapped(_pageChoices, (m) {
          final choices = m.group(1)!.split(',');
          return choices[(page - 1).clamp(0, choices.length - 1)].trim();
        });
    final urlTemplate = selectPage(rawUrlPart);
    final query = _templateQueryIndex(urlTemplate);

    String interpolate(
      String input, {
      required bool encodeKey,
      bool fieldName = false,
    }) {
      final out = encodeKey ? input : selectPage(input);
      return out.replaceAllMapped(_searchTokens, (match) {
        final token = match[0]!;
        final result = expressionValues[token];
        if (result != null) return result;
        if (match[1] != null) return variables[match[1]] ?? '';
        if (fieldName && token.startsWith('search')) return token;
        return switch (match[2] ?? token) {
          // AnalyzeUrl applies charset to parameters. OkHttp uses UTF-8 for
          // the path. Keep keyword delimiters inside their original component.
          'key' || 'searchKey' when !encodeKey => key,
          'key' ||
          'searchKey' when query >= 0 && match.start > query => queryKey,
          'key' || 'searchKey' => pathKey,
          'page' || 'searchPage' => '$page',
          'baseUrl' => baseUrl,
          final name => variables[name] ?? token,
        };
      });
    }

    // Split the template before inserting the keyword. An ampersand in the
    // user's query is data, and a second "=" may be base64 padding.
    String fields(String template, {bool resolved = false}) {
      String encode(String text, {bool name = false}) => _formField(
        resolved ? text : interpolate(text, encodeKey: false, fieldName: name),
        charset,
      );
      return template
          .split('&')
          .map((pair) {
            final eq = pair.indexOf('=');
            if (eq < 0) return encode(pair);
            final name = encode(pair.substring(0, eq), name: true);
            return '$name=${encode(pair.substring(eq + 1))}';
          })
          .join('&');
    }

    final String resolvedUrl;
    if (queryCharset == 'escape' && query >= 0) {
      final prefix = interpolate(
        urlTemplate.substring(0, query),
        encodeKey: true,
      );
      final suffix = urlTemplate.substring(query + 1);
      final fragment = suffix.indexOf('#');
      final params = fields(
        fragment < 0 ? suffix : suffix.substring(0, fragment),
      );
      final path = resolveUrl(baseUrl, '$prefix?').split('?').first;
      resolvedUrl =
          '$path?$params${fragment < 0 ? '' : suffix.substring(fragment)}';
    } else {
      final url = interpolate(urlTemplate, encodeKey: true);
      final start = url.indexOf('?');
      final codec = LegadoCharset.chinese(queryCharset);
      // Resolve the path separately when a script already encoded the query.
      // Uri.resolve otherwise folds percent escapes before the request exists.
      final encoded = codec == null ? _EncodedQueryUri.encodedQuery(url) : null;
      if (start >= 0 && (codec != null || encoded != null)) {
        final path = resolveUrl(
          baseUrl,
          '${url.substring(0, start)}?',
        ).split('?').first;
        final hash = url.indexOf('#', start);
        final suffix = codec == null
            ? '?$encoded${hash < 0 ? '' : url.substring(hash)}'
            : url
                  .substring(start)
                  .replaceAllMapped(
                    RegExp(r'[^\x21-\x7E]+'),
                    (m) => _percentEncode(LegadoCharset.encode(m[0]!, codec)),
                  );
        resolvedUrl = '$path$suffix';
      } else {
        resolvedUrl = resolveUrl(baseUrl, url);
      }
    }
    final method = (opts['method'] ?? 'GET').toString().trim().toUpperCase();
    final headers = <String, String>{'User-Agent': defaultUserAgent};
    mergeHeaders(headers, sourceHeaders);
    final optHeaders = opts['headers'];
    if (optHeaders is Map || optHeaders is String) {
      final extra = optHeaders is Map
          ? optHeaders
          : parseHeaderString(optHeaders.toString());
      mergeHeaders(headers, {
        for (final entry in extra.entries)
          entry.key.toString(): interpolate(
            entry.value.toString(),
            encodeKey: false,
          ),
      });
    }
    final value = opts['body'];
    // Expand JSON string values before encoding. Quotes and newlines in a
    // search key must stay inside their original JSON string.
    Object? interpolateJson(Object? item) {
      if (item is String) return interpolate(item, encodeKey: false);
      if (item is List) return item.map(interpolateJson).toList();
      if (item is Map) {
        return {
          for (final entry in item.entries)
            entry.key: interpolateJson(entry.value),
        };
      }
      return item;
    }

    String? body;
    if (value is Map || value is List) {
      body = jsonEncode(interpolateJson(value));
    } else if (value != null) {
      // A single expression can build the whole form or JSON document.
      // Classify that result once and leave any template syntax in it intact.
      final resolvedBody = expressionValues[value];
      final rawBody = resolvedBody ?? value.toString();
      // A standalone {{key}} can be a text body or a form field name.
      // Treating its first brace as JSON adds quotes around the raw bytes.
      final start = rawBody.trimLeft();
      final structured =
          start.startsWith('[') ||
          (start.startsWith('{') && !start.startsWith('{{'));
      if (structured && resolvedBody == null) {
        try {
          body = jsonEncode(interpolateJson(jsonDecode(rawBody)));
        } on FormatException {
          // Legacy bodies can use unquoted numeric tokens (searchPage,
          // <1,2>). Keep keyword substitutions inside their JSON strings.
          body = rawBody.replaceAllMapped(_jsonToken, (match) {
            final token = match[0]!;
            if (token.startsWith('"')) {
              return jsonEncode(
                interpolate(jsonDecode(token) as String, encodeKey: false),
              );
            }
            // Unquoted expressions may supply a number, boolean or entire
            // JSON value. Only accept one complete value at this position.
            final result = expressionValues[token];
            if (result != null) {
              try {
                jsonDecode(result);
                return result;
              } on FormatException {
                return jsonEncode(result);
              }
            }
            final text = interpolate(token, encodeKey: false);
            if (token.startsWith('{{') && _keyToken.hasMatch(token)) {
              return _numericKey(text) ?? jsonEncode(text);
            }
            return token == 'searchPage' ||
                    token.startsWith('<') && num.tryParse(text) != null
                ? text
                : jsonEncode(text);
          });
        }
      } else if (!structured &&
          method == 'POST' &&
          !start.startsWith('<') &&
          !_hasRawBodyType(headers)) {
        body = fields(rawBody, resolved: resolvedBody != null);
      } else {
        body = resolvedBody ?? interpolate(rawBody, encodeKey: false);
      }
    }

    final webJs = (opts['webJs'] ?? '').toString().trim();
    final sourceRegex = (opts['sourceRegex'] ?? '').toString().trim();

    return LegadoRequestSpec(
      url: resolvedUrl,
      method: method.isEmpty ? 'GET' : method,
      body: body,
      headers: headers,
      charsetName: charsetName,
      binaryResponse: binaryResponse,
      useWebView: useWebView,
      webJs: webJs,
      sourceRegex: sourceRegex,
      webViewDelayTime: (int.tryParse('${opts['webViewDelayTime']}') ?? 0)
          .clamp(0, 30000),
      retry: int.tryParse('${opts['retry']}')?.clamp(0, 3),
      js: (opts['js'] ?? '').toString().trim(),
      bodyJs: (opts['bodyJs'] ?? '').toString().trim(),
    );
  }

  // AnalyzeUrl selects a preformatted payload with the exact Content-Type
  // key. Lowercase form headers still use its field encoder. Preserve raw
  // text and other explicit media types regardless of header spelling.
  static bool _hasRawBodyType(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() != 'content-type') continue;
      final mime = entry.value.split(';').first.trim().toLowerCase();
      return mime.isNotEmpty &&
          (entry.key == 'Content-Type' ||
              mime != 'application/x-www-form-urlencoded');
    }
    return false;
  }

  static void mergeHeaders(
    Map<String, String> target,
    Map<String, String> extra,
  ) {
    for (final entry in extra.entries) {
      final name = entry.key.trim();
      if (name.isEmpty) continue;
      target.removeWhere((key, _) => key.toLowerCase() == name.toLowerCase());
      target[name] = entry.value;
    }
  }

  /// Decode HTTP response bytes respecting explicit [charsetHint], response
  /// `Content-Type` header, and HTML `<meta charset=...>` declaration.
  /// A request template's charset only supplies a fallback for sites
  /// that do not label their response.
  static String decodeResponseBytes(
    Uint8List bytes, {
    String charsetHint = '',
    String contentType = '',
    String fallbackCharset = '',
  }) {
    String detected = charsetHint.trim().toLowerCase();
    if (detected == 'escape') detected = '';
    if (detected.isEmpty) {
      final ctMatch = RegExp(
        r'charset\s*=\s*["\x27]?([a-zA-Z0-9_-]+)',
        caseSensitive: false,
      ).firstMatch(contentType);
      if (ctMatch != null) {
        detected = ctMatch.group(1)!.toLowerCase();
      }
    }
    if (detected.isEmpty && bytes.isNotEmpty) {
      final headLen = bytes.length < 2048 ? bytes.length : 2048;
      final headAscii = latin1.decode(bytes.sublist(0, headLen));
      final metaMatch = RegExp(
        r'<meta[^>]+charset\s*=\s*["\x27]?\s*([a-zA-Z0-9_-]+)',
        caseSensitive: false,
      ).firstMatch(headAscii);
      if (metaMatch != null) {
        detected = metaMatch.group(1)!.toLowerCase();
      }
    }

    final codec = LegadoCharset.chinese(
      detected.isEmpty ? fallbackCharset : detected,
    );
    if (codec != null) {
      try {
        return codec.decode(bytes);
      } on FormatException {
        // Some sites declare a legacy search charset but return UTF-8.
      }
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      try {
        return gbk.decode(bytes);
      } catch (_) {
        return utf8.decode(bytes, allowMalformed: true);
      }
    }
  }

  /// Execute an HTTP request scoped to [source] with isolated cookies and
  /// login headers. Never touches host Fanqie cookies or account state.
  ///
  /// Book operations supply [bookStage] to check the response before applying
  /// selectors. JS and login scripts need the original HTTP status and body.
  /// Domain checks disable [followRedirects] to inspect the origin's own reply.
  /// AnalyzeUrl callers opt into POST-to-GET redirects even when inspecting
  /// the final HTTP status themselves. Direct callers retain IOClient defaults.
  Future<LegadoHttpResponse> send(
    LegadoRequestSpec spec, {
    LegadoBookSource? source,
    Duration timeout = callTimeout,
    String? bookStage,
    bool deferStatusCheck = false,
    bool followRedirects = true,
    bool followPostRedirects = false,
  }) async {
    // AnalyzeUrl.getStrResponseAwait reads typed requests as bytes before
    // selecting a WebView. Embedded data must never reach the HTTP client.
    if (spec.binaryResponse) {
      LegadoHttpCancellation.current?.check();
      if (spec.url.startsWith('data:')) {
        final data = UriData.parse(spec.url);
        if (!data.isBase64) throw const FormatException('书源内嵌数据需要 Base64 编码');
        final bytes = data.contentAsBytes();
        return LegadoHttpResponse(
          url: spec.url,
          statusCode: 200,
          body: LegadoCharset.bytesToHex(bytes),
          bodyBytes: bytes,
          headers: const {},
        );
      }
      if (spec.useWebView) spec = spec.copyWith(useWebView: false);
    }
    final webView = spec.useWebView && source != null;
    final version = source == null
        ? null
        : _store.sessionVersion(source.sourceKey);
    if (webView &&
        spec.method == 'POST' &&
        LegadoWebViewClient.requiresPostDocument) {
      // Android postUrl cannot attach the source's request headers. Like
      // AnalyzeUrl, submit once over HTTP and render the final document on
      // both platforms. Never replay the form inside the browser.
      LegadoHttpCancellation.current?.check();
      LegadoWebViewClient.checkAvailable(source, spec.url);
      final timer = Stopwatch()..start();
      final document = await send(
        spec.copyWith(useWebView: false),
        source: source,
        timeout: timeout,
        bookStage: bookStage ?? 'WebView',
        deferStatusCheck: true,
        followRedirects: followRedirects,
      );
      LegadoHttpCancellation.current?.check();
      if (version != _store.sessionVersion(source.sourceKey) || _closed) {
        throw StateError('书源请求已关闭或登录状态已清除');
      }
      if (Uri.parse(document.url).origin != Uri.parse(spec.url).origin) {
        throw StateError('书源要求跨站跳转，已停止网页渲染');
      }
      final response = await _renderWebView(
        spec,
        source,
        timeout - timer.elapsed,
        // Login headers were sent by HTTP. Only the display UA is needed
        // here. The renderer loads the updated same-origin cookie jar.
        {
          for (final e in spec.headers.entries)
            if (e.key.toLowerCase() == 'user-agent') e.key: e.value,
        },
        document: document,
      );
      if (bookStage != null && !deferStatusCheck) {
        checkStatus(response, bookStage, webView: true);
      }
      return response;
    }
    if (!const {'GET', 'HEAD', 'POST'}.contains(spec.method) || webView) {
      final response = await _sendOnce(
        spec,
        source,
        timeout,
        version: version,
        followRedirects: followRedirects && source == null,
      );
      if (bookStage != null && !deferStatusCheck) {
        checkStatus(response, bookStage, webView: webView);
      }
      return response;
    }

    final enabledSource =
        source != null && _store.findByUrl(source.sourceId)?.enabled == true
        ? source
        : null;
    var current = spec;
    var sameOrigin = true;
    // A redirect is part of the same call. An explicit retry starts a new
    // call, while recovery from a dropped connection shares the deadline.
    final callTimer = Stopwatch();
    final seen = <(String, Uri)>{};
    for (var hop = 0; ; hop++) {
      final uri = Uri.parse(current.url);
      seen.add((current.method, uri.removeFragment()));
      final response = await _sendOnce(
        current,
        source,
        timeout,
        version: version,
        followRedirects: false,
        redirected: hop != 0,
        allowSourceHeaders: sameOrigin,
        callTimer: callTimer,
        recover:
            bookStage != null && spec.method != 'POST' && spec._retry == null,
      );
      final status = response.statusCode;
      if (!followRedirects || status < 300 || status >= 400) {
        if (bookStage != null && !deferStatusCheck) {
          checkStatus(response, bookStage);
        }
        return response;
      }
      final prefix = '${bookStage ?? '脚本请求'}失败（HTTP $status）';
      final canFollow = current.method == 'POST'
          ? const {301, 302, 303}.contains(status)
          : const {301, 302, 303, 307, 308}.contains(status);
      // Scripts may need the raw response, e.g. a 304 or a missing Location.
      if (bookStage == null &&
          (!canFollow ||
              (!followPostRedirects &&
                  current.method == 'POST' &&
                  status != 303))) {
        return response;
      }
      if (!canFollow) throw StateError('$prefix，无法自动完成该跳转');
      if (hop >= 5) throw StateError('$prefix，跳转次数超过 5 次');
      final location = response.headers.entries
          .where((entry) => entry.key.toLowerCase() == 'location')
          .firstOrNull
          ?.value
          .trim();
      if (location == null || location.isEmpty) {
        if (bookStage == null) return response;
        throw StateError('$prefix，缺少跳转地址');
      }
      final Uri target;
      try {
        target = uri.resolve(location).removeFragment();
      } on FormatException {
        throw StateError('$prefix，跳转地址无效');
      }
      if ((target.scheme != 'http' && target.scheme != 'https') ||
          target.host.isEmpty ||
          target.userInfo.isNotEmpty) {
        throw StateError('$prefix，跳转地址无效');
      }
      // A public GET may move domains. Once it leaves the original origin,
      // never reattach source headers or store cookies from the new site.
      sameOrigin = sameOrigin && target.origin == uri.origin;
      if (!sameOrigin && spec.method == 'POST') {
        throw StateError('$prefix，书源要求跨站跳转，已停止请求');
      }
      final method = spec.method == 'HEAD' ? 'HEAD' : 'GET';
      if (seen.contains((method, target))) {
        throw StateError('$prefix，检测到循环跳转');
      }
      if (enabledSource != null &&
          _store.findByUrl(enabledSource.sourceId)?.enabled != true) {
        throw StateError('书源「${enabledSource.bookSourceName}」已禁用或移除');
      }
      final encoded = _EncodedQueryUri.encodedQuery(location);
      current = LegadoRequestSpec(
        url: encoded == null || !target.hasQuery
            ? target.toString()
            : _EncodedQueryUri(target, encoded).toString(),
        method: method,
        headers: sameOrigin ? spec.headers : const {},
        charsetName: spec.charsetName,
        binaryResponse: spec.binaryResponse,
        retry: spec.method == 'POST' ? spec.retry : spec._retry,
      );
    }
  }

  static void checkStatus(
    LegadoHttpResponse response,
    String stage, {
    bool webView = false,
  }) {
    final status = response.statusCode;
    if (status >= 200 && status < 300) return;
    // Some native WebViews only report the rendered DOM/JS result.
    if (webView && status == 0 && response.body.trim().isNotEmpty) return;
    final reason = switch (status) {
      0 => '未取得有效响应',
      400 => '请求参数错误，请检查书源规则',
      401 => '站点要求登录',
      403 => '站点拒绝访问',
      404 => '页面不存在，请检查书源地址',
      408 => '站点响应超时',
      429 => '请求过于频繁，请稍后重试',
      >= 300 && < 400 => '网页跳转未完成',
      >= 500 && < 600 => '站点服务异常，请稍后重试',
      _ => '站点返回异常状态',
    };
    throw LegadoHttpStatusError(status, '$stage失败（HTTP $status），$reason');
  }

  Future<LegadoHttpResponse> _sendOnce(
    LegadoRequestSpec spec,
    LegadoBookSource? source,
    Duration timeout, {
    required bool followRedirects,
    required int? version,
    bool redirected = false,
    bool allowSourceHeaders = true,
    Stopwatch? callTimer,
    bool recover = false,
  }) async {
    // A source may opt into bounded retries. Each attempt still passes the
    // rate limiter and cancellation checks. Never replay a form or WebView.
    final read =
        !spec.useWebView && (spec.method == 'GET' || spec.method == 'HEAD');
    final retries = read ? spec.retry.clamp(0, 3) : 0;
    final wasEnabled =
        (retries > 0 || recover) &&
        source != null &&
        _store.findByUrl(source.sourceId)?.enabled == true;
    for (var attempt = 0; ; attempt++) {
      if (attempt > 0) {
        LegadoBackgroundProbe.current?.check();
        if (retries > 0) {
          callTimer
            ?..stop()
            ..reset();
        }
        if (wasEnabled && _store.findByUrl(source.sourceId)?.enabled != true) {
          throw StateError('书源「${source.bookSourceName}」已禁用或移除');
        }
      }
      try {
        final response = await _attempt(
          spec,
          source,
          timeout,
          followRedirects: followRedirects,
          version: version,
          redirected: redirected,
          allowSourceHeaders: allowSourceHeaders,
          callTimer: callTimer,
        );
        if (attempt >= retries ||
            !const {408, 500, 502, 503, 504}.contains(response.statusCode)) {
          return response;
        }
      } on http.ClientException catch (error) {
        if (error is http.RequestAbortedException) rethrow;
        // IOClient reports EOF before a response as a ClientException. Do
        // not implicitly retry HTTP errors, timeouts or partial bodies.
        final earlyClose =
            error.message ==
                'Connection closed before full header was received' ||
            error.message == 'Connection closed before response was received';
        if (attempt >= retries && !(recover && attempt == 0 && earlyClose)) {
          rethrow;
        }
      } on TimeoutException {
        if (attempt >= retries) rethrow;
      }
    }
  }

  Future<LegadoHttpResponse> _renderWebView(
    LegadoRequestSpec spec,
    LegadoBookSource source,
    Duration timeout,
    Map<String, String> headers, {
    LegadoHttpResponse? document,
  }) async {
    if (timeout <= Duration.zero) throw TimeoutException('书源请求超时');
    final url = document?.url ?? spec.url;
    final wv = await LegadoWebViewClient.fetch(
      request: LegadoHttpCancellation.current,
      source: source,
      url: url,
      method: spec.method,
      body: document == null ? spec.body : null,
      html: document?.body,
      js: spec.webJs.isEmpty ? null : spec.webJs,
      sourceRegex: spec.sourceRegex.isEmpty ? null : spec.sourceRegex,
      webViewDelayTime: spec.webViewDelayTime,
      timeout: timeout,
      headers: headers,
      store: _store,
    );
    final body = spec.sourceRegex.isNotEmpty
        ? wv.overrideUrl
        : wv.jsResult.isNotEmpty
        ? wv.jsResult
        : wv.html;
    final navigated = wv.url.isNotEmpty && wv.url != url;
    return LegadoHttpResponse(
      url: wv.url.isNotEmpty ? wv.url : url,
      redirected: navigated || (document?.redirected ?? false),
      statusCode: document != null && !navigated && wv.statusCode < 400
          ? document.statusCode
          : wv.statusCode,
      body: body,
      bodyBytes: Uint8List.fromList(utf8.encode(body)),
      headers: {
        ...?document?.headers,
        if (wv.cookieHeader.isNotEmpty) 'set-cookie': wv.cookieHeader,
      },
    );
  }

  Future<LegadoHttpResponse> _attempt(
    LegadoRequestSpec spec,
    LegadoBookSource? source,
    Duration timeout, {
    required bool followRedirects,
    required int? version,
    bool redirected = false,
    required bool allowSourceHeaders,
    required Stopwatch? callTimer,
  }) async {
    final probe = LegadoBackgroundProbe.current;
    final cancellation = LegadoHttpCancellation.current;
    probe?.check();
    cancellation?.check();
    final uri = _EncodedQueryUri.forRequest(spec, Uri.parse(spec.url));
    final headers = <String, String>{...spec.headers};

    if (source != null && source.concurrentRate.trim().isNotEmpty) {
      final wasEnabled = _store.findByUrl(source.sourceId)?.enabled == true;
      await _SourceRequestWindow.acquire(source, callTimer, timeout);
      if (wasEnabled && _store.findByUrl(source.sourceId)?.enabled != true) {
        throw StateError('书源「${source.bookSourceName}」已禁用或移除');
      }
    }
    if (_closed) throw StateError('书源请求已关闭');
    // A source may explicitly request a separate API or image host. Keep its
    // URL-specific headers but never mix two origins in the saved state.
    final useSourceState =
        source != null && allowSourceHeaders && source.sharesOrigin(uri);
    if (useSourceState) {
      try {
        final loginHdr = await _store.getLoginHeader(source.sourceKey);
        if (loginHdr.isNotEmpty) {
          mergeHeaders(headers, parseHeaderString(loginHdr));
        }
      } catch (_) {
        // Optional per-source login header storage failure must not fail requests.
      }
      if (source.enabledCookieJar) {
        try {
          final cookie = await _store.getCookieHeader(source.sourceKey);
          if (cookie.isNotEmpty) {
            final key = headers.keys
                .where((k) => k.toLowerCase() == 'cookie')
                .firstOrNull;
            if (key == null) {
              headers['Cookie'] = cookie;
            } else if (!spec.useWebView && headers[key]!.trim().isNotEmpty) {
              headers[key] = _mergeCookies(cookie, headers[key]!);
            }
          }
        } catch (_) {
          // Optional cookie jar failure degrades to cookieless request.
        }
      }
    }

    probe?.check();
    cancellation?.check();
    if (source != null && version != _store.sessionVersion(source.sourceKey)) {
      throw StateError('书源「${source.bookSourceName}」登录状态已清除，请重新请求');
    }
    if (spec.useWebView && source != null) {
      return _renderWebView(spec, source, timeout, headers);
    }

    final abort = Completer<void>();
    final req = http.AbortableRequest(
      spec.method,
      uri,
      abortTrigger: probe == null
          ? abort.future
          : Future.any([probe.abortTrigger, abort.future]),
    );
    req.followRedirects = followRedirects;
    if (redirected) {
      // Redirects in checked mode never replay a request body.
      headers.removeWhere((name, _) {
        final key = name.toLowerCase();
        return key.startsWith('content-') ||
            key == 'transfer-encoding' ||
            key == 'expect';
      });
    }
    req.headers.addAll(headers);
    req.headers.putIfAbsent('User-Agent', () => defaultUserAgent);
    req.headers.putIfAbsent('Cache-Control', () => 'no-cache');
    final connection = req.headers.putIfAbsent(
      'Connection',
      () => 'Keep-Alive',
    );
    if (connection.toLowerCase() == 'keep-alive') {
      req.headers.putIfAbsent('Keep-Alive', () => '300');
    }
    if (spec.body != null && spec.method != 'GET' && spec.method != 'HEAD') {
      if (!req.headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
        req.headers['Content-Type'] =
            spec.body!.trimLeft().startsWith('{') ||
                spec.body!.trimLeft().startsWith('[')
            ? 'application/json; charset=utf-8'
            : 'application/x-www-form-urlencoded';
      }
      // The URL charset controls parameter encoding. Structured payloads
      // use the media type's charset (UTF-8 by default).
      final cs = RegExp(
        r'charset\s*=\s*"?([\w-]+)',
        caseSensitive: false,
      ).firstMatch(req.headers['content-type'] ?? '')?[1]?.toLowerCase();
      req.bodyBytes = LegadoCharset.encode(
        spec.body!,
        LegadoCharset.chinese(cs) ?? utf8,
      );
    }

    // Start after the initial rate-limit wait. Subsequent attempts must
    // still fit the original budget, including any additional waits.
    callTimer?.start();
    final remaining = timeout - (callTimer?.elapsed ?? Duration.zero);
    if (remaining <= Duration.zero) throw TimeoutException('书源请求超时', timeout);
    // Headers and body share one budget. Waiting for headers alone must not
    // use the shorter socket-connect timeout or restart the clock on success.
    final pending = _client.send(req).then((response) async {
      // A client may attach to the abort signal only after TCP connect.
      if (abort.isCompleted) {
        await response.stream.listen((_) {}).cancel();
        throw http.RequestAbortedException(uri);
      }
      return (response, await response.stream.toBytes());
    });
    late final (http.StreamedResponse, Uint8List) result;
    try {
      final read = probe?.untilCancelled(pending) ?? pending;
      result = await (cancellation?._untilCancelled(read) ?? read).timeout(
        remaining,
      );
    } catch (_) {
      abort.complete();
      rethrow;
    }
    final (streamed, bytes) = result;
    probe?.check();
    cancellation?.check();
    final respHeaders = <String, String>{...streamed.headers};

    if (useSourceState &&
        source.enabledCookieJar &&
        version == _store.sessionVersion(source.sourceKey)) {
      // package:http joins multiple Set-Cookie fields with commas. Its
      // splitter handles the comma inside an Expires date correctly.
      final setCookie = streamed.headersSplitValues['set-cookie'];
      if (setCookie != null && setCookie.isNotEmpty) {
        try {
          await _store.applySetCookies(source.sourceKey, setCookie);
        } catch (_) {
          // Cookie persistence failure must not discard a successful HTTP response.
        }
      }
    }

    final body = spec.binaryResponse
        ? LegadoCharset.bytesToHex(bytes)
        : decodeResponseBytes(
            bytes,
            fallbackCharset: spec.charsetName,
            contentType: respHeaders['content-type'] ?? '',
          );

    // IOClient can report the last Location header verbatim. Resolve it
    // before using it as the base for relative book and chapter links.
    final responseUri = switch (streamed) {
      http.BaseResponseWithUrl(:final url) => url,
      _ => streamed.request?.url ?? uri,
    };
    final finalUri = responseUri.hasScheme
        ? responseUri
        : uri.resolveUri(responseUri);
    return LegadoHttpResponse(
      url: finalUri.toString(),
      redirected: redirected || streamed.isRedirect || finalUri != uri,
      statusCode: streamed.statusCode,
      body: body,
      bodyBytes: bytes,
      headers: respHeaders,
    );
  }

  static String _mergeCookies(String stored, String explicit) {
    final values = <String, String>{};
    for (final part in [...stored.split(';'), ...explicit.split(';')]) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      values[part.substring(0, eq).trim()] = part.substring(eq + 1).trim();
    }
    return values.entries.map((p) => '${p.key}=${p.value}').join('; ');
  }
}
