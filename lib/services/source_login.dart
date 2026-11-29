import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

import 'platform_channel.dart';

class SourceLogin {
  const SourceLogin._(
    this.entryUrl,
    this.cookieUrl,
    this.navigationHosts,
    this.sessionCookies,
  );

  final Uri entryUrl;
  final Uri cookieUrl;
  final Set<String> navigationHosts;
  final Set<String> sessionCookies;

  static final _host = RegExp(
    r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );
  static final _cookieName = RegExp(r'^[A-Za-z0-9_!#$%&*+.^|`~-]{1,128}$');
  static final _asciiLetter = RegExp('[a-z]');
  static const _channel = AppMethodChannel('fqapp/source_login');

  static SourceLogin? parse(Object? value, Set<String> httpsHosts) {
    if (value is! Map) return null;
    final entry = _httpsUrl(value['entryUrl']);
    final cookie = _httpsUrl(value['cookieUrl']);
    final hosts = _values(
      value['navigationHosts'],
      16,
      RegExp(r'^[a-z0-9.*-]+$'),
    );
    final session = _values(value['sessionCookies'], 16, _cookieName);
    if (entry == null ||
        cookie == null ||
        hosts == null ||
        session == null ||
        !hosts.every((host) => _allowedHost(_patternHost(host))) ||
        !_matchesHost(hosts, entry.host) ||
        !_matchesHost(hosts, cookie.host) ||
        !httpsHosts.contains(cookie.host)) {
      return null;
    }
    return SourceLogin._(entry, cookie, hosts, session);
  }

  static Uri? _httpsUrl(Object? value) {
    final uri = value is String && value.length <= 2048
        ? Uri.tryParse(value)
        : null;
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.authority.contains('@') ||
        uri.port != 443 ||
        uri.hasFragment ||
        !_allowedHost(uri.host)) {
      return null;
    }
    return uri;
  }

  static bool _allowedHost(String value) =>
      _host.hasMatch(value) &&
      _asciiLetter.hasMatch(value) &&
      !value.endsWith('.localhost') &&
      !value.endsWith('.local');

  static String _patternHost(String pattern) =>
      pattern.startsWith('*.') ? pattern.substring(2) : pattern;

  static bool _matchesHost(Set<String> hosts, String hostname) => hosts.any(
    (pattern) =>
        pattern == hostname ||
        (pattern.startsWith('*.') && hostname.endsWith(pattern.substring(1))),
  );

  bool allowsNavigation(Uri uri) =>
      uri.scheme == 'https' &&
      uri.port == 443 &&
      !uri.authority.contains('@') &&
      _matchesHost(navigationHosts, uri.host);

  static Set<String>? _values(Object? raw, int max, RegExp pattern) {
    if (raw is! List || raw.isEmpty || raw.length > max) return null;
    if (raw.any((value) => value is! String || !pattern.hasMatch(value))) {
      return null;
    }
    return Set.unmodifiable(raw.cast<String>());
  }

  static String profile(String id, String publisher) =>
      'source_${sha256.convert(utf8.encode('$id\n$publisher')).toString().substring(0, 48)}';

  Map<String, Object> arguments(String profile, String title) => {
    'profile': profile,
    'title': title,
    'entryUrl': entryUrl.toString(),
    'cookieUrl': cookieUrl.toString(),
    'navigationHosts': navigationHosts.toList(),
    'sessionCookies': sessionCookies.toList(),
  };

  Future<String?> open(
    String profile,
    String title, {
    bool? dark,
    bool eink = false,
  }) => _channel.invokeMethod<String>('login', {
    ...arguments(profile, title),
    'dark': ?dark,
    'eink': eink,
  });

  static Future<void> clear(String profile) =>
      _channel.invokeMethod<void>('clearSession', {'profile': profile});

  static Future<void> cancel(String profile) async {
    try {
      await _channel.invokeMethod<void>('cancelLogin', {'profile': profile});
    } on PlatformException {
      // The window may already be closing.
    } on MissingPluginException {
      // No window was opened on this platform.
    }
  }
}
