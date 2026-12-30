import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../models/legado_book_source.dart';
import 'imported_book_store.dart';
import 'legado_book_service.dart';
import 'legado_charset.dart';
import 'legado_http_client.dart';
import 'legado_public_http.dart';
import 'legado_webview_client.dart';
import 'shelf_store.dart';
import 'txt_text_pipeline.dart';

/// File links are untrusted and can point to a different site. Use a fresh
/// client without account cookies, script expansion or cross-site redirects.
class LegadoBookDownload {
  LegadoBookDownload({
    ImportedBookStore? importedBookStore,
    Future<List<InternetAddress>> Function(String)? lookup,
    http.Client Function(InternetAddress)? clientFactory,
    int maxBytes = _limit,
  }) : _books = importedBookStore ?? ImportedBookStore.instance,
       _lookup = lookup ?? InternetAddress.lookup,
       _client = clientFactory ?? createPinnedLegadoClient,
       _maxBytes = maxBytes.clamp(1, _limit);

  static const _limit = 32 * 1024 * 1024;
  static const _timeout = Duration(seconds: 45);
  final int _maxBytes;
  final ImportedBookStore _books;
  final Future<List<InternetAddress>> Function(String) _lookup;
  final http.Client Function(InternetAddress) _client;

  static Uri? publicLink(String input) {
    final raw = input.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        raw.length > 8192 ||
        RegExp(r'[\s{}<>\\]').hasMatch(raw) ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.host == 'localhost' ||
        LegadoWebViewClient.isProtectedHost(uri.host)) {
      return null;
    }
    final literal = InternetAddress.tryParse(uri.host);
    if (literal != null && !isPublicLegadoAddress(literal)) return null;
    return uri.removeFragment();
  }

  static Uri _validate(String raw) =>
      publicLink(raw) ??
      (throw const FormatException('请使用不含账号信息的公网 HTTP 或 HTTPS 地址'));

  Future<({Uint8List bytes, Map<String, String> headers})> _get(
    Uri uri, {
    required int limit,
  }) async {
    final literal = InternetAddress.tryParse(uri.host);
    final addresses = literal == null
        ? await _lookup(uri.host).timeout(const Duration(seconds: 10))
        : [literal];
    if (addresses.isEmpty || !addresses.every(isPublicLegadoAddress)) {
      throw const FormatException('不允许下载本机、内网或保留地址的文件');
    }
    final client = _client(addresses.first);
    final abort = Completer<void>();
    Future<({Uint8List bytes, Map<String, String> headers})> read() async {
      final request = http.AbortableRequest(
        'GET',
        uri,
        abortTrigger: abort.future,
      )..followRedirects = false;
      final response = await client.send(request);
      if (response.statusCode != 200 || response.isRedirect) {
        throw FormatException('下载失败（HTTP ${response.statusCode}），请使用最终地址');
      }
      final bytes = BytesBuilder(copy: false);
      if ((response.contentLength ?? 0) > limit) {
        throw const FormatException('下载内容超过大小限制');
      }
      await for (final chunk in response.stream) {
        if (bytes.length + chunk.length > limit) {
          throw const FormatException('下载内容超过大小限制');
        }
        bytes.add(chunk);
      }
      if (bytes.isEmpty) throw const FormatException('下载内容为空');
      return (bytes: bytes.takeBytes(), headers: response.headers);
    }

    try {
      return await read().timeout(_timeout);
    } finally {
      abort.complete();
      client.close();
    }
  }

  Future<LegadoBookItem> resolveFileSource(
    LegadoBookSource source,
    String raw, {
    LegadoBookService? service,
  }) async {
    if (!source.isFileSource || !source.enabled) {
      throw const FormatException('请先启用文件书源');
    }
    final uri = _validate(raw);
    final book = LegadoBookItem(
      sourceUrl: source.sourceId,
      sourceName: source.bookSourceName,
      bookUrl: uri.toString(),
      name: '',
    );
    if (legadoBookFileExtension(raw) != null ||
        source.ruleBookInfo?.downloadUrls.trim().isNotEmpty != true) {
      return book.copyWith(downloadUrls: [uri.toString()]);
    }
    final page = await _get(uri, limit: 2 * 1024 * 1024);
    final response = LegadoHttpResponse(
      url: uri.toString(),
      statusCode: 200,
      body: LegadoHttpClient.decodeResponseBytes(
        page.bytes,
        contentType: page.headers['content-type'] ?? '',
      ),
      bodyBytes: page.bytes,
      headers: page.headers,
    );
    return (service ?? LegadoBookService.instance).fileDetails(
      source,
      book,
      response,
    );
  }

  static final _webPage = RegExp(
    r'<(?:!doctype\s+html|html|head|body|form|meta|script|iframe|title|div|a\s+href)\b',
    caseSensitive: false,
  );

  // Reuse the final GET headers. Probing the link before the user chooses
  // a file could consume a one-time download.
  static String? _attachmentName(String? header) {
    if (header == null || header.isEmpty) return null;
    final Map<String, String?> parameters;
    try {
      parameters = HeaderValue.parse(
        header,
        preserveBackslash: true,
      ).parameters;
    } on HttpException {
      return null;
    }
    final fallback = _leafName(parameters['filename']);
    final extended = parameters['filename*']?.split("'");
    if (extended != null && extended.length == 3) {
      final encoding = LegadoCharset.byName(extended.first);
      if (encoding != null && extended.last.isNotEmpty) {
        try {
          // RFC 8187 uses percent escapes. A literal plus is not a space.
          final filename = Uri.decodeQueryComponent(
            extended.last.replaceAll('+', '%2B'),
            encoding: encoding,
          );
          return _leafName(filename) ?? fallback;
        } on FormatException {
          return fallback;
        } on ArgumentError {
          return fallback;
        }
      }
    }
    return fallback;
  }

  static String? _leafName(String? filename) {
    final leaf = filename?.split(RegExp(r'[/\\]')).last.trim();
    if (leaf == null || leaf.isEmpty || RegExp(r'[\x00-\x1F]').hasMatch(leaf)) {
      return null;
    }
    return leaf;
  }

  /// Only a completed, validated local import may appear on the shelf.
  /// Import always creates a new ID. An earlier version is never overwritten.
  Future<ImportedBook> importBook(String raw, {required String title}) async {
    final uri = _validate(raw);
    final file = await _get(uri, limit: _maxBytes);
    final contentType = (file.headers['content-type'] ?? '')
        .split(';')
        .first
        .trim()
        .toLowerCase();
    if (contentType.contains('html') ||
        contentType.contains('json') ||
        contentType.contains('xml')) {
      throw const FormatException('下载地址返回了网页或接口数据，请选择电子书文件');
    }
    final attachment = _attachmentName(file.headers['content-disposition']);
    final extension =
        legadoBookFileExtension(raw) ??
        switch (contentType) {
          'application/epub+zip' => 'epub',
          'application/pdf' => 'pdf',
          'application/x-mobipocket-ebook' => 'mobi',
          'text/plain' || 'application/txt' => 'txt',
          '' || 'application/octet-stream' when attachment != null =>
            legadoBookFileExtension(Uri(path: attachment).toString()),
          _ => null,
        } ??
        (throw const FormatException('无法确认书籍格式，请使用带文件扩展名的链接'));
    if (extension == 'txt') {
      if (contentType.isNotEmpty &&
          !const {
            'text/plain',
            'application/octet-stream',
            'application/txt',
          }.contains(contentType)) {
        throw const FormatException('返回格式与 TXT 不一致');
      }
      final text = decodeTxtBytes(file.bytes).trim();
      if (text.isEmpty ||
          text.contains('\u0000') ||
          LegadoBookService.isAccessNotice(text) ||
          _webPage.hasMatch(text) ||
          RegExp(r'^https?://\S+$', caseSensitive: false).hasMatch(text) ||
          RegExp(r'^\s*[\[{]\s*"').hasMatch(text)) {
        throw const FormatException('下载内容不是有效的 TXT 正文');
      }
    }
    final name = title.trim().isNotEmpty
        ? title.trim()
        : (attachment ?? uri.pathSegments.lastOrNull ?? '').replaceFirst(
            RegExp(r'\.[^.]+$'),
            '',
          );
    final cleanName = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_');
    final shelf = ShelfStore.instance;
    if (!shelf.isReady) await shelf.init();
    final imported = await _books.importBytes(
      fileName: '${cleanName.isEmpty ? '下载书籍' : cleanName}.$extension',
      bytes: file.bytes,
    );
    final item = imported.toMediaItem();
    try {
      await shelf.add(item);
      if (!shelf.containsItem(item)) throw StateError('暂时无法加入本地书架');
      return imported;
    } catch (_) {
      if (shelf.containsItem(item)) {
        await shelf.removeKeys([ShelfStore.keyOf(item)]);
      }
      await _books.deleteBook(imported.id);
      rethrow;
    }
  }
}
