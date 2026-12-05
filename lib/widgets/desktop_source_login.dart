import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:webview_windows/webview_windows.dart';

import '../services/source_login.dart';

class DesktopSourceLogin extends StatefulWidget {
  const DesktopSourceLogin({
    super.key,
    required this.controller,
    required this.login,
    required this.title,
  });

  final WebviewController controller;
  final SourceLogin login;
  final String title;

  static Future<void>? _environment;
  static String? _activeProfile;
  static VoidCallback? _cancel;
  static bool _cancelled = false;

  static Future<void> _initializeEnvironment() async {
    final root = await getApplicationSupportDirectory();
    await WebviewController.initializeEnvironment(
      userDataPath: '${root.path}/source-login',
    );
  }

  static Future<WebviewController> _newController(String profile) async {
    final environment = _environment ??= _initializeEnvironment();
    try {
      await environment;
    } catch (_) {
      if (identical(_environment, environment)) _environment = null;
      rethrow;
    }
    final controller = WebviewController();
    try {
      await controller.initialize(profile: profile);
      return controller;
    } catch (_) {
      await controller.dispose();
      rethrow;
    }
  }

  static Future<String?> open(
    BuildContext context,
    String profile,
    String title,
    SourceLogin login,
  ) async {
    if (_activeProfile != null) {
      throw PlatformException(code: 'LOGIN_BUSY', message: '登录窗口正在处理');
    }
    _activeProfile = profile;
    _cancelled = false;
    WebviewController? controller;
    try {
      final browser = controller = await _newController(profile);
      await browser.setNavigationHosts(login.navigationHosts.toList());
      await browser.setPopupWindowPolicy(WebviewPopupWindowPolicy.deny);
      if (!context.mounted || _cancelled) return null;
      return await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (_) =>
            DesktopSourceLogin(controller: browser, login: login, title: title),
      );
    } finally {
      try {
        await controller?.dispose();
      } finally {
        _activeProfile = null;
        _cancelled = false;
        _cancel = null;
      }
    }
  }

  static void cancel(String profile) {
    if (_activeProfile != profile) return;
    _cancelled = true;
    _cancel?.call();
  }

  static Future<void> clearSession(String profile) async {
    if (_activeProfile != null) {
      throw PlatformException(code: 'LOGIN_BUSY', message: '登录窗口正在处理');
    }
    _activeProfile = profile;
    WebviewController? controller;
    try {
      final browser = controller = await _newController(profile);
      await browser.clearProfileData();
    } finally {
      try {
        await controller?.dispose();
      } finally {
        _activeProfile = null;
        _cancelled = false;
      }
    }
  }

  @override
  State<DesktopSourceLogin> createState() => _DesktopSourceLoginState();
}

class _DesktopSourceLoginState extends State<DesktopSourceLogin> {
  String _hint = '';
  Uri? _currentUrl;
  bool _reading = false;
  StreamSubscription<String>? _navigation;

  @override
  void initState() {
    super.initState();
    _hint = '登录站点 ${widget.login.entryUrl.host}';
    void dismiss() {
      if (!mounted) return;
      final route = ModalRoute.of(context);
      if (route != null && route.isActive) {
        route.navigator?.removeRoute(route);
      }
    }

    DesktopSourceLogin._cancel = dismiss;
    if (DesktopSourceLogin._cancelled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => dismiss());
    }
    _navigation = widget.controller.url.listen((url) {
      final uri = Uri.tryParse(url);
      if (!mounted) return;
      setState(() {
        _currentUrl = uri;
        if (uri != null && _allowed(uri)) _hint = '登录站点 ${uri.host}';
      });
    });
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await widget.controller.loadUrl(widget.login.entryUrl.toString());
    } catch (_) {
      if (mounted) setState(() => _hint = '无法打开登录站点');
    }
  }

  bool _allowed(Uri url) => widget.login.allowsNavigation(url);

  @override
  void dispose() {
    DesktopSourceLogin._cancel = null;
    _navigation?.cancel();
    super.dispose();
  }

  Future<void> _read() async {
    final current = _currentUrl;
    if (_reading || current == null || !_allowed(current)) return;
    setState(() => _reading = true);
    try {
      final result = await widget.controller.getCookiesForUrl(
        widget.login.cookieUrl.toString(),
      );
      final current = _currentUrl;
      if (!mounted || current == null || !_allowed(current)) return;
      final origin = widget.login.cookieUrl.host;
      final cookies = (result['cookies'] as List? ?? []).whereType<Map>().where(
        (cookie) {
          final raw = cookie['domain'];
          final name = cookie['name'];
          final value = cookie['value'];
          if (raw is! String || name is! String || value is! String) {
            return false;
          }
          final domain = raw.startsWith('.') ? raw.substring(1) : raw;
          return origin == domain ||
              (raw.startsWith('.') && origin.endsWith('.$domain'));
        },
      ).toList();
      final session = cookies.any(
        (cookie) =>
            widget.login.sessionCookies.contains(cookie['name']) &&
            (cookie['value'] as String).isNotEmpty,
      );
      if (!session) {
        if (mounted) setState(() => _hint = '尚未取得有效登录态，请在网页内完成登录');
        return;
      }
      final value = cookies.map((c) => '${c['name']}=${c['value']}').join('; ');
      if (utf8.encode(value).length > 12 * 1024) {
        throw StateError('cookie size');
      }
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        Navigator.pop(context, value);
      }
    } catch (_) {
      if (mounted) setState(() => _hint = '无法读取登录态，请重试');
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Dialog(
    insetPadding: const EdgeInsets.all(24),
    child: SizedBox(
      width: 1000,
      height: 700,
      child: Column(
        children: [
          ListTile(
            title: Text(widget.title),
            trailing: IconButton(
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close),
            ),
          ),
          Expanded(
            child: Webview(
              widget.controller,
              permissionRequested: (_, _, _) async =>
                  WebviewPermissionDecision.deny,
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(child: Text(_hint)),
                const SizedBox(width: 16),
                FilledButton(
                  onPressed: _reading || _currentUrl == null ? null : _read,
                  child: Text(_reading ? '正在读取…' : '完成登录'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
