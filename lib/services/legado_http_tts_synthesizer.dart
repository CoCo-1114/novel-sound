import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart' as io_client;

import 'backend_transport.dart';
import 'legado_http_tts_rule.dart';
import 'legado_charset.dart';

const int _maxAudioBytes = 20 * 1024 * 1024;
const int _maxJsonBytes = 1024 * 1024;

class LegadoHttpTtsException implements Exception {
  const LegadoHttpTtsException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

@immutable
class LegadoHttpTtsAudio {
  const LegadoHttpTtsAudio({required this.bytes, required this.contentType});

  final Uint8List bytes;
  final String contentType;

  String? get extension {
    final mime = contentType.toLowerCase().split(';').first.trim();
    const extensions = {
      'audio/mpeg': 'mp3',
      'audio/mp3': 'mp3',
      'audio/wav': 'wav',
      'audio/x-wav': 'wav',
      'audio/ogg': 'ogg',
      'audio/opus': 'opus',
      'audio/flac': 'flac',
      'audio/aac': 'aac',
      'audio/mp4': 'm4a',
      'audio/x-m4a': 'm4a',
      'audio/webm': 'webm',
    };
    final known = extensions[mime];
    if (known != null) return known;
    bool ascii(int offset, String expected) =>
        bytes.length >= offset + expected.length &&
        String.fromCharCodes(bytes.skip(offset).take(expected.length)) ==
            expected;
    if (ascii(0, 'ID3') ||
        bytes.length > 1 && bytes[0] == 0xff && (bytes[1] & 0xe0) == 0xe0) {
      return 'mp3';
    }
    if (ascii(0, 'RIFF') && ascii(8, 'WAVE')) return 'wav';
    if (ascii(0, 'OggS')) return 'ogg';
    if (ascii(0, 'fLaC')) return 'flac';
    if (ascii(4, 'ftyp')) return 'm4a';
    return null;
  }
}

/// Executes the supported Legado URL-rule subset and extracts audio bytes.
///
/// Every network hop is validated, DNS results are pinned to the socket that
/// is actually used, redirects are rejected, and JSON audio links must remain
/// on the rule's origin. This prevents an imported response from turning into
/// a request to an unrelated LAN service.
class LegadoHttpTtsSynthesizer {
  LegadoHttpTtsSynthesizer({this.clientFactory});

  final http.Client Function()? clientFactory;

  /// A subscription is a plain GET. It never inherits a speech rule's private
  /// network exception, authentication headers, templates or audio URL hops.
  Future<List<LegadoHttpTtsRule>> fetchRules(
    String source, {
    BackendRequest? cancellation,
  }) async {
    final uri = LegadoHttpTtsRule.importUri(source);
    try {
      final response = await _exchange(
        uri: uri,
        method: 'GET',
        headers: const {},
        body: null,
        cancellation: cancellation,
        maxBytes: LegadoHttpTtsRule.maxImportBytes,
      );
      if (response.status < 200 || response.status >= 300) {
        throw LegadoHttpTtsException('规则来源请求失败（HTTP ${response.status}）');
      }
      return [
        for (final rule in LegadoHttpTtsRule.importJson(
          utf8.decode(response.bytes),
        ))
          rule.copyWith(importUrl: uri.toString(), allowLocalTarget: false),
      ];
    } on FormatException catch (error) {
      throw LegadoHttpTtsException('来源规则格式错误：${error.message}');
    } on TimeoutException {
      throw const LegadoHttpTtsException('获取来源规则超时');
    } on BackendRequestAborted {
      rethrow;
    } on LegadoHttpTtsException {
      rethrow;
    } catch (error) {
      throw LegadoHttpTtsException('无法获取来源规则（${error.runtimeType}）');
    }
  }

  static String normalizeSpeakText(String text) => text
      .replaceAll(RegExp(r'[\r\n\t]'), ' ')
      .replaceAll(RegExp(r'\s{2,}'), ' ')
      .trim();

  Future<LegadoHttpTtsAudio> synthesize({
    required LegadoHttpTtsRule rule,
    required String text,
    required double rate,
    BackendRequest? cancellation,
  }) async {
    if (text.trim().isEmpty) {
      throw const LegadoHttpTtsException('没有可朗读的正文');
    }
    if (text.length > 12000) {
      throw const LegadoHttpTtsException('朗读段落超过 12000 个字符');
    }
    text = normalizeSpeakText(text);
    if (cancellation?.isCancelled == true) {
      throw BackendRequestAborted('朗读请求已取消');
    }

    try {
      final template = rule.validate();
      final queryEncoding = HttpTtsRequestTemplate.encodingFor(
        template.charset ?? 'utf-8',
      );
      final queryStart = template.urlTemplate.indexOf('?');
      final pathTemplate = queryStart < 0
          ? template.urlTemplate
          : template.urlTemplate.substring(0, queryStart);
      final path = rule.expand(
        pathTemplate,
        text: text,
        rate: rate,
        inUrl: true,
      );
      final query = queryStart < 0
          ? null
          : LegadoHttpTtsRule.encodeLiteralFields(
              rule.expand(
                template.urlTemplate.substring(queryStart + 1),
                text: text,
                rate: rate,
                inUrl: true,
                encoding: queryEncoding,
              ),
              queryEncoding,
            );
      final url = Uri.parse(query == null ? path : '$path?$query');
      _requireSameOrigin(template.url, url);
      final headers = <String, String>{
        for (final entry in template.headers.entries)
          entry.key.toLowerCase(): rule.expand(
            entry.value,
            text: text,
            rate: rate,
          ),
      };
      if (headers.values.any(
        (value) => value.contains('\r') || value.contains('\n'),
      )) {
        throw const LegadoHttpTtsException('请求头模板不能包含换行符');
      }
      List<int>? body;
      if (template.body case final source?) {
        final contentType = headers['content-type'] ??=
            template.contentType ??
            (source.trimLeft().startsWith(RegExp(r'\{\s*"|\[')) ||
                    source.trim() == '{}'
                ? 'application/json; charset=${template.charset ?? 'utf-8'}'
                : source.contains('=')
                ? 'application/x-www-form-urlencoded; charset=${template.charset ?? 'utf-8'}'
                : 'text/plain; charset=${template.charset ?? 'utf-8'}');
        final headerCharset = ContentType.parse(contentType).charset;
        if (template.charset != null &&
            headerCharset != null &&
            HttpTtsRequestTemplate.encodingFor(template.charset!).name !=
                HttpTtsRequestTemplate.encodingFor(headerCharset).name) {
          throw const FormatException('charset 与请求 Content-Type 的字符集冲突');
        }
        final encoding = HttpTtsRequestTemplate.encodingFor(
          template.charset ?? headerCharset ?? 'utf-8',
        );
        final expanded = rule.expandBody(
          source,
          contentType: contentType,
          encoding: encoding,
          text: text,
          rate: rate,
        );
        body = LegadoCharset.encode(expanded, encoding);
      }

      final response = await _exchangeWithRetry(
        retry: template.retry,
        allowLocalTarget: rule.allowLocalTarget,
        timeoutMs: rule.timeoutMs,
        uri: url,
        method: template.method,
        headers: headers,
        body: body,
        cancellation: cancellation,
      );
      if (response.status < 200 || response.status >= 300) {
        throw LegadoHttpTtsException(_statusMessage(response.status));
      }
      final mediaType = _mediaType(response.contentType);
      if (mediaType.startsWith('audio/') || _looksLikeAudio(response.bytes)) {
        return _checkResponseType(
          LegadoHttpTtsAudio(bytes: response.bytes, contentType: mediaType),
          template.responseContentType,
        );
      }

      final audio = await _parseJsonAudio(
        rule: rule,
        ruleUri: url,
        bytes: response.bytes,
        contentType: mediaType,
        cancellation: cancellation,
      );
      if (audio != null) {
        return _checkResponseType(audio, template.responseContentType);
      }

      final payload = _tryJson(response.bytes);
      final message = _safeMessage(
        _findText(payload, const [
          'message',
          'msg',
          'error_description',
          'error',
        ]),
      );
      throw LegadoHttpTtsException(
        message == null || message.isEmpty
            ? '服务响应中没有可识别的音频数据'
            : '语音服务错误：$message',
      );
    } on LegadoHttpTtsException {
      rethrow;
    } on BackendRequestAborted {
      rethrow;
    } on TimeoutException {
      throw const LegadoHttpTtsException('在线朗读请求超时，请检查网络或延长规则超时');
    } on FormatException catch (error) {
      throw LegadoHttpTtsException('朗读规则或服务响应格式错误：${error.message}');
    } on SocketException catch (error) {
      throw LegadoHttpTtsException(
        error.osError?.errorCode == 11001 || error.osError?.errorCode == 11002
            ? '无法解析朗读服务地址，请检查规则 URL'
            : '无法连接朗读服务，请检查网络、地址和本地网络权限',
        cause: error,
      );
    } on TlsException catch (error) {
      throw LegadoHttpTtsException('朗读服务 TLS 连接失败：${error.message}');
    } catch (error) {
      if (cancellation?.isCancelled == true) {
        throw BackendRequestAborted('朗读请求已取消');
      }
      throw LegadoHttpTtsException(
        '在线朗读请求失败：${error.runtimeType}',
        cause: error,
      );
    }
  }

  LegadoHttpTtsAudio _checkResponseType(
    LegadoHttpTtsAudio audio,
    String? expected,
  ) {
    final actual = _mediaType(audio.contentType);
    if (expected != null &&
        expected.isNotEmpty &&
        actual.isNotEmpty &&
        actual.toLowerCase() != expected.toLowerCase() &&
        !RegExp(expected, caseSensitive: false).hasMatch(actual)) {
      throw const LegadoHttpTtsException('服务返回的音频类型与规则 contentType 不匹配');
    }
    return audio;
  }

  Future<_HttpBytes> _exchangeWithRetry({
    required int retry,
    required bool allowLocalTarget,
    required int timeoutMs,
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required List<int>? body,
    required BackendRequest? cancellation,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _exchange(
          allowLocalTarget: allowLocalTarget,
          timeoutMs: timeoutMs,
          uri: uri,
          method: method,
          headers: headers,
          body: body,
          cancellation: cancellation,
        );
      } catch (error) {
        // Match the upstream transport retry option, not HTTP status retries.
        // Policy errors, TLS failures, malformed responses and cancellation
        // must never be retried. Each attempt revalidates the network target.
        if (cancellation?.isCancelled == true) {
          throw BackendRequestAborted('朗读请求已取消');
        }
        if (attempt >= retry ||
            error is BackendRequestAborted ||
            error is! SocketException &&
                error is! TimeoutException &&
                error is! http.ClientException) {
          rethrow;
        }
        final delay = Future<void>.delayed(
          Duration(milliseconds: 250 * (attempt + 1)),
        );
        if (cancellation == null) {
          await delay;
        } else {
          await Future.any([delay, cancellation.whenCancelled]);
          if (cancellation.isCancelled) throw BackendRequestAborted('朗读请求已取消');
        }
      }
    }
  }

  Future<_HttpBytes> _exchange({
    bool allowLocalTarget = false,
    int timeoutMs = 15000,
    int? maxBytes,
    required Uri uri,
    required String method,
    required Map<String, String> headers,
    required List<int>? body,
    required BackendRequest? cancellation,
  }) async {
    if (cancellation?.isCancelled == true) {
      throw BackendRequestAborted('朗读请求已取消');
    }
    final timeout = Duration(milliseconds: timeoutMs);
    final addresses = await _validatedAddresses(
      uri,
      allowLocalTarget,
    ).timeout(timeout);
    final abort = Completer<void>();
    void abortNow() {
      if (!abort.isCompleted) abort.complete();
    }

    if (cancellation != null && !cancellation.register(abortNow)) {
      throw BackendRequestAborted('朗读请求已取消');
    }

    final client =
        clientFactory?.call() ?? _pinnedClient(addresses.first, timeoutMs);
    final request = http.AbortableRequest(
      method,
      uri,
      abortTrigger: abort.future,
    )..followRedirects = false;
    request.headers.addAll(headers);
    if (body != null) request.bodyBytes = body;

    try {
      final stream = await client.send(request).timeout(timeout);
      if (stream.isRedirect ||
          (stream.statusCode >= 300 && stream.statusCode < 400)) {
        throw const LegadoHttpTtsException('朗读服务返回了重定向；为保护本地网络，已拒绝跳转目标');
      }
      final limit = _isJsonType(stream.headers['content-type'] ?? '')
          ? _maxJsonBytes
          : _maxAudioBytes;
      final bytes = await _readBounded(
        stream,
        maxBytes ?? limit,
      ).timeout(timeout);
      if (cancellation?.isCancelled == true) {
        throw BackendRequestAborted('朗读请求已取消');
      }
      return _HttpBytes(
        status: stream.statusCode,
        contentType: stream.headers['content-type'] ?? '',
        bytes: bytes,
      );
    } on TimeoutException {
      abortNow();
      if (cancellation?.isCancelled == true) {
        throw BackendRequestAborted('朗读请求已取消');
      }
      rethrow;
    } catch (_) {
      abortNow();
      if (cancellation?.isCancelled == true) {
        throw BackendRequestAborted('朗读请求已取消');
      }
      rethrow;
    } finally {
      cancellation?.unregister(abortNow);
      if (clientFactory == null) client.close();
    }
  }

  http.Client _pinnedClient(InternetAddress address, int timeoutMs) {
    final client = HttpClient()
      ..connectionTimeout = Duration(milliseconds: timeoutMs)
      ..findProxy = (_) => 'DIRECT';
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      if (proxyHost != null) {
        return Future<ConnectionTask<Socket>>.error(
          const LegadoHttpTtsException('代理连接不能绕过 URL 安全检查'),
        );
      }
      return Socket.startConnect(address, uri.port);
    };
    return io_client.IOClient(client);
  }

  Future<LegadoHttpTtsAudio?> _parseJsonAudio({
    required LegadoHttpTtsRule rule,
    required Uri ruleUri,
    required Uint8List bytes,
    required String contentType,
    required BackendRequest? cancellation,
  }) async {
    if (!_isJsonType(contentType) &&
        (bytes.isEmpty || (bytes.first != 0x7b && bytes.first != 0x5b))) {
      return null;
    }
    final decoded = _tryJson(bytes);
    if (decoded == null) return null;
    final inline = _findInlineAudio(decoded);
    if (inline != null) return inline;
    return _downloadJsonAudioUrl(
      rule: rule,
      ruleUri: ruleUri,
      responseBytes: bytes,
      contentType: contentType,
      cancellation: cancellation,
    );
  }

  Future<LegadoHttpTtsAudio?> _downloadJsonAudioUrl({
    required LegadoHttpTtsRule rule,
    required Uri ruleUri,
    required Uint8List responseBytes,
    required String contentType,
    required BackendRequest? cancellation,
  }) async {
    if (!_isJsonType(contentType) &&
        (responseBytes.isEmpty ||
            (responseBytes.first != 0x7b && responseBytes.first != 0x5b))) {
      return null;
    }
    final decoded = _tryJson(responseBytes);
    final rawUrl = _findText(decoded, const [
      'audioUrl',
      'audio_url',
      'audioURL',
      'url',
      'src',
    ]);
    if (rawUrl == null || rawUrl.trim().isEmpty) return null;
    final audioUri = ruleUri.resolve(rawUrl.trim());
    _requireSameOrigin(ruleUri, audioUri);
    final audioResponse = await _exchange(
      allowLocalTarget: rule.allowLocalTarget,
      timeoutMs: rule.timeoutMs,
      uri: audioUri,
      method: 'GET',
      headers: const {},
      body: null,
      cancellation: cancellation,
    );
    if (audioResponse.status < 200 || audioResponse.status >= 300) {
      throw LegadoHttpTtsException('语音文件请求失败（HTTP ${audioResponse.status}）');
    }
    final type = _mediaType(audioResponse.contentType);
    if (!type.startsWith('audio/') && !_looksLikeAudio(audioResponse.bytes)) {
      throw const LegadoHttpTtsException('服务返回的音频地址不是可识别的音频文件');
    }
    return LegadoHttpTtsAudio(bytes: audioResponse.bytes, contentType: type);
  }

  static Future<Uint8List> _readBounded(
    http.StreamedResponse response,
    int limit,
  ) async {
    final builder = BytesBuilder(copy: false);
    var size = 0;
    await for (final chunk in response.stream) {
      size += chunk.length;
      if (size > limit) {
        throw const LegadoHttpTtsException('朗读服务响应超过允许的大小限制');
      }
      builder.add(chunk);
    }
    if (size == 0) throw const LegadoHttpTtsException('朗读服务返回了空响应');
    return builder.takeBytes();
  }

  static Future<List<InternetAddress>> _validatedAddresses(
    Uri uri,
    bool allowLocal,
  ) async {
    final host = uri.host.toLowerCase().replaceAll(RegExp(r'\.$'), '');
    if (host.isEmpty || _metadataHosts.contains(host)) {
      throw const LegadoHttpTtsException('规则地址指向了禁止访问的元数据服务');
    }
    final literal = InternetAddress.tryParse(host);
    final addresses = literal == null
        ? await InternetAddress.lookup(host)
        : [literal];
    if (addresses.isEmpty) {
      throw const LegadoHttpTtsException('朗读服务域名没有解析到 IP 地址');
    }
    for (final address in addresses) {
      if (_isMetadataAddress(address) || _isReservedAddress(address)) {
        throw const LegadoHttpTtsException('规则地址解析到了禁止访问的特殊网络地址');
      }
      if (_isLocalAddress(address) && !allowLocal) {
        throw const LegadoHttpTtsException('规则地址属于本机或内网；请在规则中明确允许本地网络目标后重试');
      }
    }
    return addresses;
  }

  static bool _isLocalAddress(InternetAddress address) {
    if (address.isLoopback || address.isLinkLocal) return true;
    final bytes = address.rawAddress;
    if (address.type == InternetAddressType.IPv4) {
      final a = bytes[0], b = bytes[1];
      return a == 10 ||
          a == 127 ||
          a == 192 && b == 168 ||
          a == 172 && b >= 16 && b <= 31 ||
          a == 169 && b == 254 ||
          a == 100 && b >= 64 && b <= 127;
    }
    if (bytes.length == 16) {
      if (bytes.take(10).every((value) => value == 0) &&
          bytes[10] == 0xff &&
          bytes[11] == 0xff) {
        return _isLocalAddress(
          InternetAddress.fromRawAddress(bytes.sublist(12)),
        );
      }
      return bytes[0] & 0xfe == 0xfc;
    }
    return false;
  }

  static bool _isReservedAddress(InternetAddress address) {
    if (address == InternetAddress.anyIPv4 ||
        address == InternetAddress.anyIPv6 ||
        address.isMulticast) {
      return true;
    }
    final bytes = address.rawAddress;
    if (address.type == InternetAddressType.IPv4) {
      final a = bytes[0], b = bytes[1], c = bytes[2];
      return a == 0 ||
          a >= 224 ||
          a == 192 && b == 0 && c == 0 ||
          a == 192 && b == 0 && c == 2 ||
          a == 198 && (b == 18 || b == 19 || b == 51 && c == 100) ||
          a == 203 && b == 0 && c == 113;
    }
    return false;
  }

  static bool _isMetadataAddress(InternetAddress address) =>
      address.address == '169.254.169.254' ||
      address.address == '100.100.100.200' ||
      address.address == 'fd00:ec2::254';

  static void _requireSameOrigin(Uri source, Uri destination) {
    if (destination.scheme != source.scheme ||
        destination.host.toLowerCase() != source.host.toLowerCase() ||
        destination.port != source.port ||
        destination.userInfo.isNotEmpty ||
        destination.hasFragment ||
        !const {'http', 'https'}.contains(destination.scheme.toLowerCase())) {
      throw const LegadoHttpTtsException('音频地址必须与朗读规则使用同一服务器');
    }
  }

  static bool _looksLikeAudio(Uint8List bytes) {
    if (bytes.length < 4) return false;
    bool ascii(int i, String value) =>
        bytes.length >= i + value.length &&
        List<int>.generate(
          value.length,
          (index) => bytes[i + index],
        ).every((byte) => byte >= 0) &&
        String.fromCharCodes(bytes.sublist(i, i + value.length)) == value;
    if (ascii(0, 'ID3') ||
        ascii(0, 'RIFF') && ascii(8, 'WAVE') ||
        ascii(0, 'OggS') ||
        ascii(0, 'fLaC') ||
        ascii(4, 'ftyp')) {
      return true;
    }
    return bytes[0] == 0xff && (bytes[1] & 0xe0) == 0xe0;
  }

  static Object? _tryJson(Uint8List bytes) {
    if (bytes.length > _maxJsonBytes) return null;
    try {
      return jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
  }

  static LegadoHttpTtsAudio? _findInlineAudio(Object? value, [int depth = 0]) {
    if (depth > 6) return null;
    if (value is String) {
      final dataMatch = RegExp(
        r'^data:(audio/[a-zA-Z0-9.+-]+);base64,([A-Za-z0-9+/=\r\n]+)$',
      ).firstMatch(value.trim());
      final rawBase64 = dataMatch?.group(2) ?? value.trim();
      if (rawBase64.length > _maxAudioBytes * 2) return null;
      try {
        final bytes = base64.decode(rawBase64.replaceAll(RegExp(r'\s'), ''));
        if (bytes.length > _maxAudioBytes || !_looksLikeAudio(bytes)) {
          return null;
        }
        return LegadoHttpTtsAudio(
          bytes: Uint8List.fromList(bytes),
          contentType: dataMatch?.group(1) ?? 'application/octet-stream',
        );
      } on FormatException {
        return null;
      }
    }
    if (value is List) {
      if (value.isNotEmpty &&
          value.length <= _maxAudioBytes &&
          value.every(
            (element) => element is int && element >= 0 && element <= 255,
          )) {
        final bytes = Uint8List.fromList(value.cast<int>());
        if (_looksLikeAudio(bytes)) {
          return LegadoHttpTtsAudio(
            bytes: bytes,
            contentType: 'application/octet-stream',
          );
        }
      }
      for (final item in value) {
        final found = _findInlineAudio(item, depth + 1);
        if (found != null) return found;
      }
    }
    if (value is Map) {
      for (final key in const [
        'audioBase64',
        'audio_base64',
        'base64',
        'audio',
        'data',
      ]) {
        final found = _findInlineAudio(value[key], depth + 1);
        if (found != null) return found;
      }
      for (final item in value.values) {
        final found = _findInlineAudio(item, depth + 1);
        if (found != null) return found;
      }
    }
    return null;
  }

  static String? _findText(Object? value, List<String> keys, [int depth = 0]) {
    if (depth > 6 || value is! Map) return null;
    for (final key in keys) {
      final item = value[key];
      if (item is String && item.trim().isNotEmpty) return item.trim();
    }
    for (final key in const ['data', 'result', 'payload']) {
      final nested = _findText(value[key], keys, depth + 1);
      if (nested != null) return nested;
    }
    return null;
  }

  static String? _safeMessage(String? value) {
    if (value == null) return null;
    final safe = value
        .replaceAll(RegExp(r'https?://\S+', caseSensitive: false), '<地址>')
        .replaceAll(
          RegExp(
            r'(token|secret|password|authorization|cookie)\s*[:=]\s*\S+',
            caseSensitive: false,
          ),
          r'$1=<已隐藏>',
        )
        .trim();
    return safe.substring(0, safe.length.clamp(0, 240));
  }

  static String _statusMessage(int status) => switch (status) {
    401 || 403 => '朗读服务拒绝访问（HTTP $status），请检查令牌或认证配置',
    404 => '朗读规则地址不存在（HTTP 404）',
    429 => '朗读服务请求过于频繁（HTTP 429），请稍后重试',
    >= 500 => '朗读服务暂时不可用（HTTP $status）',
    _ => '朗读服务请求失败（HTTP $status）',
  };

  static bool _isJsonType(String value) => value.toLowerCase().contains('json');

  static String _mediaType(String value) =>
      value.split(';').first.trim().toLowerCase();
}

const _metadataHosts = {
  'metadata',
  'metadata.google.internal',
  'metadata.google',
  'instance-data',
};

class _HttpBytes {
  const _HttpBytes({
    required this.status,
    required this.contentType,
    required this.bytes,
  });

  final int status;
  final String contentType;
  final Uint8List bytes;
}
