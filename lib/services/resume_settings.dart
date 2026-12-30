import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'shell_layout.dart';

enum ResumeStyle {
  player('迷你播放器式'),
  capsule('悬浮阅读胶囊'),
  tinted('封面取色卡片'),
  bookmark('迷你悬浮书签'),
  banner('原版顶部横幅'),
  off('关闭');

  const ResumeStyle(this.label);
  final String label;
}

@immutable
class ResumeOptions {
  const ResumeOptions({
    this.style = ResumeStyle.tinted,
    this.seconds = 5,
    this.keepBookmark = false,
    this.hideOnScroll = true,
    this.swipeToDismiss = true,
    this.oncePerLaunch = true,
  });

  final ResumeStyle style;

  /// Zero disables the timeout.
  final int seconds;
  final bool keepBookmark;
  final bool hideOnScroll;
  final bool swipeToDismiss;
  final bool oncePerLaunch;

  ResumeOptions copyWith({
    ResumeStyle? style,
    int? seconds,
    bool? keepBookmark,
    bool? hideOnScroll,
    bool? swipeToDismiss,
    bool? oncePerLaunch,
  }) => ResumeOptions(
    style: style ?? this.style,
    seconds: seconds ?? this.seconds,
    keepBookmark: keepBookmark ?? this.keepBookmark,
    hideOnScroll: hideOnScroll ?? this.hideOnScroll,
    swipeToDismiss: swipeToDismiss ?? this.swipeToDismiss,
    oncePerLaunch: oncePerLaunch ?? this.oncePerLaunch,
  );

  String encode() => jsonEncode({
    'style': style.name,
    'seconds': seconds,
    'keepBookmark': keepBookmark,
    'hideOnScroll': hideOnScroll,
    'swipeToDismiss': swipeToDismiss,
    'oncePerLaunch': oncePerLaunch,
  });

  static ResumeOptions decode(Object? raw) {
    const defaults = ResumeOptions();
    if (raw is! String) return defaults;
    try {
      final data = jsonDecode(raw);
      if (data is! Map) return defaults;
      final seconds = data['seconds'];
      return defaults.copyWith(
        style: ResumeStyle.values.asNameMap()[data['style']],
        seconds: seconds is int && seconds >= 0 && seconds <= 3600
            ? seconds
            : null,
        keepBookmark: data['keepBookmark'] == true,
        hideOnScroll: data['hideOnScroll'] != false,
        swipeToDismiss: data['swipeToDismiss'] != false,
        oncePerLaunch: data['oncePerLaunch'] != false,
      );
    } on FormatException {
      return defaults;
    }
  }
}

/// The existing shell layout owns the master switch. Remember the user's
/// preferred presentation even while that switch is turned off.
class ResumeSettings extends ValueNotifier<ResumeOptions> {
  ResumeSettings() : super(const ResumeOptions());

  static final instance = ResumeSettings();
  static const key = 'resume_card_v1';
  bool _loaded = false;
  Future<void>? _loading;
  Future<void>? _writes;
  int _selection = 0;
  ResumeOptions _saved = const ResumeOptions();

  Future<void> select(ResumeStyle style) async {
    final selection = ++_selection;
    final enabled = style != ResumeStyle.off;
    if (enabled) await update(value.copyWith(style: style));
    // A later selection, including one on a reopened page, takes precedence.
    if (_selection != selection) return;
    final layout = ShellLayoutStore.instance;
    await layout.save(layout.value.copyWith(continueReading: enabled));
  }

  void loadFrom(SharedPreferences prefs) {
    if (_loaded) return;
    _loaded = true;
    value = _saved = ResumeOptions.decode(prefs.get(key));
  }

  Future<void> load() async {
    if (_loaded) return;
    await (_loading ??= _read());
  }

  Future<void> _read() async {
    try {
      loadFrom(await SharedPreferences.getInstance());
    } catch (_) {
      // Optional appearance settings must not prevent opening the home tab.
      _loading = null;
    }
  }

  Future<void> update(ResumeOptions options) {
    _loaded = true;
    value = options;
    final previous = _writes;
    final write = () async {
      if (previous != null) await previous;
      SharedPreferences? prefs;
      try {
        prefs = await SharedPreferences.getInstance();
        _saved = ResumeOptions.decode(prefs.get(key));
        if (!await prefs.setString(key, options.encode())) {
          throw StateError('续读卡片设置保存失败');
        }
        _saved = options;
      } catch (_) {
        // SharedPreferences caches optimistically. Keep a newer pending edit visible.
        if (identical(value, options)) value = _saved;
        await prefs?.reload();
        rethrow;
      }
    }();
    final pending = _writes = write.catchError((Object _) {});
    return write.whenComplete(() {
      if (identical(_writes, pending)) _writes = null;
    });
  }
}
