import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'legado_http_tts_catalog.dart';
import 'legado_charset.dart';

/// A deliberately constrained Legado online read-aloud URL rule.
///
/// The accepted wire format is Legado's `name` + `url` JSON shape. The URL may
/// append a JSON request descriptor (`...,{"method":"POST","body":"..."}`).
/// Only speech, voice and emotion variables and the URL-encoded text helper
/// are evaluated. Arbitrary JavaScript is never executed.
@immutable
class LegadoHttpTtsRule {
  const LegadoHttpTtsRule({
    required this.id,
    required this.name,
    required this.urlRule,
    this.allowLocalTarget = false,
    this.timeoutMs = 15000,
    this.speed,
    this.header = const {},
    this.contentType,
    this.importUrl,
    this.speakers = const [],
    this.emotions = const [],
    this.selectedToneId,
    this.selectedEmotionTag,
  });

  final String id;
  final String name;
  final String urlRule;

  /// Explicit opt-in for loopback, private or link-local service addresses.
  /// Metadata and unspecified/multicast addresses remain forbidden.
  final bool allowLocalTarget;

  final int timeoutMs;

  /// Legado source baseline, where 5 represents normal speed.
  final int? speed;
  final Map<String, String> header;

  /// Expected response MIME type (or regex), as in Legado/listen-time.
  final String? contentType;
  final String? importUrl;
  final List<HttpTtsOption> speakers;
  final List<HttpTtsOption> emotions;
  final String? selectedToneId;
  final String? selectedEmotionTag;

  HttpTtsOption? get activeSpeaker => selectedToneId == null
      ? speakers.firstOrNull
      : speakers.where((option) => option.id == selectedToneId).firstOrNull;
  HttpTtsOption? get activeEmotion =>
      emotions.where((option) => option.id == selectedEmotionTag).firstOrNull;

  static const int maxTimeoutMs = 60000;
  static const int minTimeoutMs = 1000;
  static const int maxImportBytes = 256 * 1024;

  static Uri importUri(String value) {
    final uri = Uri.tryParse(value.trim());
    if (value.length > 8192 ||
        uri == null ||
        !const {'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.hasFragment ||
        uri.userInfo.isNotEmpty ||
        uri.port < 1 ||
        uri.port > 65535) {
      throw const FormatException('请输入不含用户名、密码或片段的 HTTP(S) 规则来源地址');
    }
    return uri;
  }

  factory LegadoHttpTtsRule.fromJson(Map<dynamic, dynamic> raw) {
    final name = raw['name'] is String ? (raw['name'] as String).trim() : '';
    final url = raw['url'] is String ? (raw['url'] as String).trim() : '';
    if (name.isEmpty || name.length > 128) {
      throw const FormatException('朗读规则名称不能为空且不能超过 128 个字符');
    }
    if (url.isEmpty || url.length > 8192) {
      throw const FormatException('朗读规则 URL 不能为空且不能超过 8192 个字符');
    }
    final idValue = raw['id'];
    final id = idValue is String && idValue.trim().isNotEmpty
        ? idValue.trim()
        : idValue is int && idValue != 0
        ? idValue.toString()
        : _stableId(name, url);
    final localValue = raw['allowLocalTarget'];
    if (localValue != null && localValue is! bool) {
      throw const FormatException('allowLocalTarget 必须是布尔值');
    }
    final timeoutValue = raw['timeoutMs'];
    final timeout = timeoutValue is num && timeoutValue.isFinite
        ? timeoutValue.toInt()
        : 15000;
    final header = _readLegacyHeaders(raw['header'] ?? raw['headers']);
    final contentTypeValue = raw['contentType'];
    if (contentTypeValue != null && contentTypeValue is! String) {
      throw const FormatException('contentType 必须是字符串');
    }
    final source = raw['importUrl'];
    final rule = LegadoHttpTtsRule(
      id: id,
      name: name,
      urlRule: url,
      allowLocalTarget: localValue == true,
      timeoutMs: timeout.clamp(minTimeoutMs, maxTimeoutMs),
      speed: int.tryParse(raw['speed']?.toString() ?? ''),
      header: Map.unmodifiable(header),
      contentType: contentTypeValue as String?,
      importUrl: source == null || source == ''
          ? null
          : importUri(source.toString()).toString(),
      speakers: HttpTtsOption.parse(raw, speaker: true),
      emotions: HttpTtsOption.parse(raw, speaker: false),
      selectedToneId: raw['selectedToneId']?.toString(),
      selectedEmotionTag: raw['selectedEmotionTag']?.toString(),
    );
    rule.validate();
    return rule;
  }

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'url': urlRule,
    'allowLocalTarget': allowLocalTarget,
    'timeoutMs': timeoutMs.clamp(minTimeoutMs, maxTimeoutMs),
    'speed': ?speed,
    if (header.isNotEmpty) 'header': header,
    'contentType': ?contentType,
    'importUrl': ?importUrl,
    if (speakers.isNotEmpty)
      'speakersJson': [
        for (final speaker in speakers) speaker.toJson(speaker: true),
      ],
    if (emotions.isNotEmpty)
      'emotionsJson': [
        for (final emotion in emotions) emotion.toJson(speaker: false),
      ],
    'selectedToneId': ?selectedToneId,
    'selectedEmotionTag': ?selectedEmotionTag,
  };

  LegadoHttpTtsRule copyWith({
    String? name,
    String? urlRule,
    bool? allowLocalTarget,
    int? timeoutMs,
    Map<String, String>? header,
    Object? contentType = _unset,
    Object? importUrl = _unset,
    Object? selectedToneId = _unset,
    Object? selectedEmotionTag = _unset,
  }) => LegadoHttpTtsRule(
    id: id,
    name: name ?? this.name,
    urlRule: urlRule ?? this.urlRule,
    allowLocalTarget: allowLocalTarget ?? this.allowLocalTarget,
    timeoutMs: (timeoutMs ?? this.timeoutMs).clamp(minTimeoutMs, maxTimeoutMs),
    speed: speed,
    header: header ?? this.header,
    contentType: identical(contentType, _unset)
        ? this.contentType
        : contentType as String?,
    importUrl: identical(importUrl, _unset)
        ? this.importUrl
        : importUrl as String?,
    speakers: speakers,
    emotions: emotions,
    selectedToneId: identical(selectedToneId, _unset)
        ? this.selectedToneId
        : selectedToneId as String?,
    selectedEmotionTag: identical(selectedEmotionTag, _unset)
        ? this.selectedEmotionTag
        : selectedEmotionTag as String?,
  );

  /// Parses one rule or an array exported by Legado.
  static List<LegadoHttpTtsRule> importJson(String source) {
    if (source.length > maxImportBytes ||
        utf8.encode(source).length > maxImportBytes) {
      throw const FormatException('规则文件不能超过 256 KB');
    }
    final decoded = jsonDecode(
      source.trim().replaceFirst(RegExp(r'^\uFEFF'), ''),
    );
    final values = decoded is List
        ? decoded
        : decoded is Map && decoded['rules'] is List
        ? decoded['rules'] as List
        : decoded is Map
        ? [decoded]
        : null;
    if (values == null || values.length > 100) {
      throw const FormatException('JSON 必须是规则对象、rules 数组或规则数组（最多 100 条）');
    }
    final rules = <LegadoHttpTtsRule>[];
    final seen = <String>{};
    for (final value in values) {
      if (value is! Map) throw const FormatException('每条朗读规则必须是 JSON 对象');
      final rule = LegadoHttpTtsRule.fromJson(value);
      if (!seen.add(rule.id)) throw FormatException('规则 ID 重复：${rule.id}');
      rules.add(rule);
    }
    if (rules.isEmpty) throw const FormatException('没有可导入的朗读规则');
    return List.unmodifiable(rules);
  }

  /// Validates the Legado URL/request descriptor before persistence or use.
  HttpTtsRequestTemplate validate() {
    if (id.isEmpty || id.length > 160) {
      throw const FormatException('规则 ID 无效');
    }
    if (name.trim().isEmpty || name.length > 128) {
      throw const FormatException('朗读规则名称不能为空且不能超过 128 个字符');
    }
    if (timeoutMs < minTimeoutMs || timeoutMs > maxTimeoutMs) {
      throw const FormatException('请求超时必须在 1 到 60 秒之间');
    }
    if (importUrl case final source?) importUri(source);
    if (selectedToneId != null && activeSpeaker == null ||
        selectedEmotionTag != null && activeEmotion == null) {
      throw const FormatException('所选说话人或情绪已不在目录中，请重新选择');
    }

    final split = _splitUrlRule(urlRule.trim());
    final descriptor = split.options == null
        ? const <String, dynamic>{}
        : _decodeOptions(split.options!);
    final method = (descriptor['method'] as String? ?? 'GET').toUpperCase();
    if (method != 'GET' && method != 'POST') {
      throw const FormatException('目前只支持 GET 和 POST 请求');
    }
    final headers = <String, String>{
      ...header,
      ..._readLegacyHeaders(descriptor['headers']),
    };
    final rawBody = descriptor['body'];
    if (rawBody != null &&
        rawBody is! String &&
        rawBody is! Map &&
        rawBody is! List) {
      throw const FormatException('请求 body 必须是字符串模板、JSON 对象或数组');
    }
    final body = rawBody == null
        ? null
        : rawBody is String
        ? rawBody
        : jsonEncode(rawBody);
    // The descriptor extension is a request type; the top-level field is
    // exclusively a response constraint. Never send an audio MIME as JSON.
    final requestContentType = descriptor['contentType'];
    if (requestContentType != null && requestContentType is! String) {
      throw const FormatException('请求 contentType 必须是字符串');
    }
    if (requestContentType is String &&
        requestContentType.contains(RegExp(r'[\r\n]'))) {
      throw const FormatException('请求 contentType 不能包含换行符');
    }
    final expectedType = contentType?.trim();
    if (expectedType != null && expectedType.isNotEmpty) {
      if (expectedType.length > 256 ||
          expectedType.contains(RegExp(r'[\r\n]'))) {
        throw const FormatException('响应 contentType 无效');
      }
      try {
        RegExp(expectedType, caseSensitive: false);
      } on FormatException {
        throw const FormatException('响应 contentType 必须是 MIME 类型或有效正则');
      }
    }
    final charset = descriptor['charset'];
    if (charset != null && charset is! String) {
      throw const FormatException('charset 必须是字符串');
    }
    final charsetName = (charset as String?)?.trim();
    if (charsetName != null && charsetName.isNotEmpty) {
      HttpTtsRequestTemplate.encodingFor(charsetName);
    }
    final retry = descriptor['retry'];
    if (retry != null && retry is! int) {
      throw const FormatException('retry 必须是整数');
    }
    for (final header in headers.entries) {
      if (!_headerName.hasMatch(header.key) ||
          header.value.contains('\r') ||
          header.value.contains('\n')) {
        throw FormatException('请求头无效：${header.key}');
      }
      if (_forbiddenHeaders.contains(header.key.toLowerCase())) {
        throw FormatException('不允许自定义 ${header.key} 请求头');
      }
      _validateTemplate(header.value);
    }
    if (body is String) _validateTemplate(body, body: true);
    final url = _validateUrlTemplate(split.url);
    if (url.host.isEmpty || url.userInfo.isNotEmpty || url.hasFragment) {
      throw const FormatException('规则地址不能包含用户名、密码或片段');
    }
    if (!const {'http', 'https'}.contains(url.scheme.toLowerCase())) {
      throw const FormatException('朗读规则只允许 HTTP 或 HTTPS 地址');
    }
    if (url.port < 1 || url.port > 65535) {
      throw const FormatException('规则地址端口无效');
    }
    return HttpTtsRequestTemplate(
      url: url,
      urlTemplate: split.url,
      method: method,
      headers: Map.unmodifiable(headers),
      body: body,
      contentType: requestContentType as String?,
      responseContentType: expectedType,
      charset: charsetName?.isEmpty == true ? null : charsetName,
      retry: (retry as int? ?? 0).clamp(0, 3),
    );
  }

  static ({String url, String? options}) _splitUrlRule(String value) {
    // Legado stores the request descriptor after the URL, separated by `,{`.
    final match = RegExp(r',\s*(?=\{(?!\{))').firstMatch(value);
    if (match == null) return (url: value, options: null);
    return (
      url: value.substring(0, match.start).trim(),
      options: value.substring(match.end).trim(),
    );
  }

  static Map<String, dynamic> _decodeOptions(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) throw const FormatException('URL 请求选项必须是 JSON 对象');
    const allowed = {
      'method',
      'body',
      'headers',
      'contentType',
      'charset',
      'retry',
    };
    for (final key in decoded.keys) {
      if (key is! String || !allowed.contains(key)) {
        throw FormatException('不支持 URL 请求选项：$key');
      }
    }
    final method = decoded['method'];
    if (method != null && method is! String) {
      throw const FormatException('method 必须是字符串');
    }
    return Map<String, dynamic>.from(decoded);
  }

  static Map<String, String> _stringMap(Object? value) {
    if (value == null) return const {};
    if (value is! Map) throw const FormatException('headers 必须是字符串键值 JSON 对象');
    final result = <String, String>{};
    for (final entry in value.entries) {
      if (entry.key is! String || entry.value is! String) {
        throw const FormatException('请求头名称和值都必须是字符串');
      }
      result[entry.key as String] = entry.value as String;
    }
    return result;
  }

  static Map<String, String> _readLegacyHeaders(Object? value) {
    if (value == null || value == '') return const {};
    Object? decoded = value;
    if (value is String) {
      try {
        decoded = jsonDecode(value);
      } on FormatException {
        throw const FormatException('header 必须是 JSON 字符串或 JSON 对象');
      }
    }
    return _stringMap(decoded);
  }

  static Uri _validateUrlTemplate(String template) {
    _validateTemplate(template);
    // The dynamic text must never be able to change the authority/host.
    final authorityStart = template.indexOf('://');
    if (authorityStart < 0) {
      throw const FormatException('规则地址必须是完整 HTTP(S) URL');
    }
    final authorityEnd = template.indexOf(
      RegExp(r'[/\\?#]'),
      authorityStart + 3,
    );
    final authority = template.substring(
      authorityStart + 3,
      authorityEnd < 0 ? template.length : authorityEnd,
    );
    if (authority.contains('{{') || authority.contains('}}')) {
      throw const FormatException('朗读文本不能用于拼接服务器地址');
    }
    final sample = _expandTemplate(template, text: 'test text', speed: 20);
    final uri = Uri.tryParse(sample);
    if (uri == null || !uri.hasAuthority) {
      throw const FormatException('规则地址必须是完整 HTTP(S) URL');
    }
    return uri;
  }

  static void _validateTemplate(String template, {bool body = false}) {
    final stripped = template.replaceAll(_placeholder, '');
    // Nested JSON objects can legitimately end in a pair of closing braces.
    if (stripped.contains('{{') || !body && stripped.contains('}}')) {
      throw const FormatException('规则包含不支持的模板变量');
    }
    final matches = _placeholder.allMatches(template).map((m) => m.group(1)!);
    const supported = {
      'speakText',
      'speakTextEncoded',
      'java.encodeURI(speakText)',
      'speakSpeed',
      'currentToneID',
      'currentSpeakerName',
      'currentEmotionName',
      'currentEmotionTag',
    };
    for (final expression in matches) {
      if (!supported.contains(expression.trim())) {
        throw FormatException('不执行此模板表达式：{{${expression.trim()}}}');
      }
    }
  }

  static String expandTemplate(
    String template, {
    required String text,
    required double rate,
    int? sourceSpeed,
    HttpTtsOption? speaker,
    HttpTtsOption? emotion,
    bool inUrl = false,
    Encoding encoding = utf8,
  }) => _expandTemplate(
    template,
    text: text,
    // Legado sends the configured slider position plus five. Apply the
    // listening multiplier to this baseline once, as listen-time does.
    speed: (((sourceSpeed ?? 5).clamp(0, 80) + 5) * rate.clamp(0.5, 3.0))
        .round()
        .clamp(5, 85),
    speaker: speaker,
    emotion: emotion,
    inUrl: inUrl,
    encoding: encoding,
  );

  String expand(
    String template, {
    required String text,
    required double rate,
    bool inUrl = false,
    Encoding encoding = utf8,
  }) => expandTemplate(
    template,
    text: text,
    rate: rate,
    sourceSpeed: speed,
    speaker: activeSpeaker,
    emotion: activeEmotion,
    inUrl: inUrl,
    encoding: encoding,
  );

  String expandBody(
    String template, {
    required String contentType,
    Encoding encoding = utf8,
    required String text,
    required double rate,
  }) {
    final mime = contentType.split(';').first.trim().toLowerCase();
    if (mime != 'application/json' && !mime.endsWith('+json')) {
      // Some older rules send a raw text body without specifying its type.
      final form =
          mime == 'application/x-www-form-urlencoded' && template.contains('=');
      final expanded = expand(
        template,
        text: text,
        rate: rate,
        inUrl: form,
        encoding: encoding,
      );
      return form ? encodeLiteralFields(expanded, encoding) : expanded;
    }

    // Preserve the quotes supplied by the template. Outside strings allow
    // numeric speeds and numeric IDs, but never insert raw user text as JSON.
    var quoted = false;
    var cursor = 0;
    final body = template.replaceAllMapped(_placeholder, (match) {
      for (; cursor < match.start; cursor++) {
        final unit = template.codeUnitAt(cursor);
        if (quoted && unit == 0x5c) {
          cursor++;
        } else if (unit == 0x22) {
          quoted = !quoted;
        }
      }
      cursor = match.end;
      final value = expand(match[0]!, text: text, rate: rate);
      final variable = match[1]!.trim();
      if (!quoted &&
          (variable == 'speakSpeed' ||
              variable == 'currentToneID' && _integer.hasMatch(value))) {
        return value;
      }
      final encoded = jsonEncode(value);
      return quoted ? encoded.substring(1, encoded.length - 1) : encoded;
    });
    jsonDecode(body);
    return body;
  }

  static String _expandTemplate(
    String template, {
    required String text,
    required int speed,
    HttpTtsOption? speaker,
    HttpTtsOption? emotion,
    bool inUrl = false,
    Encoding encoding = utf8,
  }) => template.replaceAllMapped(_placeholder, (match) {
    final expression = match.group(1)!.trim();
    if (expression == 'speakTextEncoded' ||
        expression == 'java.encodeURI(speakText)') {
      return Uri.encodeComponent(text);
    }
    final value = switch (expression) {
      'speakText' => text,
      'speakSpeed' => '$speed',
      'currentToneID' => speaker?.id ?? '',
      'currentSpeakerName' => speaker?.name ?? '',
      'currentEmotionName' => emotion?.name ?? '',
      'currentEmotionTag' => emotion?.id ?? '',
      _ => match.group(0)!,
    };
    return inUrl ? encodeComponent(value, encoding) : value;
  });

  /// Percent encode bytes without allowing a variable to introduce separators.
  static String encodeComponent(String text, Encoding encoding) =>
      LegadoCharset.encode(text, encoding).map((byte) {
        if (byte >= 0x41 && byte <= 0x5a ||
            byte >= 0x61 && byte <= 0x7a ||
            byte >= 0x30 && byte <= 0x39 ||
            const [45, 46, 95, 126].contains(byte)) {
          return String.fromCharCode(byte);
        }
        return '%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}';
      }).join();

  /// Encode literal non-ASCII/whitespace in query/form templates too, while
  /// preserving existing percent escapes and the template's field separators.
  static String encodeLiteralFields(String text, Encoding encoding) =>
      text.replaceAllMapped(
        RegExp(r'[^\x21-\x7E]+'),
        (match) => encodeComponent(match[0]!, encoding),
      );

  static String _stableId(String name, String url) {
    final seed = '$name|$url'.codeUnits;
    var hash = 0x811c9dc5;
    for (final unit in seed) {
      hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
    }
    return 'legado-http-tts-${hash.toRadixString(16).padLeft(8, '0')}';
  }
}

@immutable
class HttpTtsRequestTemplate {
  const HttpTtsRequestTemplate({
    required this.url,
    required this.urlTemplate,
    required this.method,
    required this.headers,
    required this.body,
    required this.contentType,
    this.responseContentType,
    this.charset,
    this.retry = 0,
  });

  final Uri url;
  final String urlTemplate;
  final String method;
  final Map<String, String> headers;
  final String? body;
  final String? contentType;

  final String? responseContentType;
  final String? charset;
  final int retry;

  static Encoding encodingFor(String name) {
    final encoding = Encoding.getByName(name) ?? LegadoCharset.byName(name);
    if (encoding == null) throw FormatException('不支持的 charset：$name');
    return encoding;
  }

  bool get usesSpeakSpeed {
    bool usesSpeed(String value) =>
        _placeholder.allMatches(value).any((m) => m[1]!.trim() == 'speakSpeed');
    return usesSpeed(urlTemplate) ||
        usesSpeed(body ?? '') ||
        headers.values.any(usesSpeed);
  }
}

final _placeholder = RegExp(r'\{\{\s*([^{}]+?)\s*\}\}');
final _integer = RegExp(r'^-?(0|[1-9][0-9]*)$');
final _headerName = RegExp(r"^[!#$%&'*+.^_`|~0-9A-Za-z-]{1,128}$");
const Object _unset = Object();
const _forbiddenHeaders = {
  'host',
  'connection',
  'content-length',
  'transfer-encoding',
  'proxy-authorization',
};
