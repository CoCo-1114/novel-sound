import 'dart:convert';

import 'package:flutter/services.dart';

/// 本地短剧播放器的界面与交互默认设置。
class PlayerStyleConfig {
  const PlayerStyleConfig({
    this.useNewPlayerBottomStyle = false,
    this.hasBanner = false,
    this.padNewBottomStyle = false,
    this.reverseClearScreen = false,
    this.landscapeLockEnabled = false,
    this.defaultVideoSizeAspectFit = false,
    this.relateBookInEpisodesDialog = false,
    this.morePanelStyle,
  });

  static const PlayerStyleConfig defaults = PlayerStyleConfig();

  /// Process-wide value. It is read by the player chrome, so it must be the
  /// same for every route; tests assign it directly.
  static PlayerStyleConfig instance = defaults;

  /// Guards the one bundle read (see [load]).
  static bool _loaded = false;

  final bool useNewPlayerBottomStyle;
  final bool hasBanner;
  final bool padNewBottomStyle;
  final bool reverseClearScreen;
  final bool landscapeLockEnabled;

  /// Whether the initial video size uses aspect fit.
  final bool defaultVideoSizeAspectFit;

  /// Whether the episode picker shows a related book when one is available.
  final bool relateBookInEpisodesDialog;

  final int? morePanelStyle;

  bool get newBottomStyle => useNewPlayerBottomStyle || hasBanner;

  bool get morePanelDarkStyle => morePanelStyle != null && morePanelStyle != 0;

  static PlayerStyleConfig fromJson(Map<String, dynamic> json) {
    final style = json['player_style'];
    if (style is! Map) return defaults;
    final morePanelStyle = style['more_panel_style'];
    return PlayerStyleConfig(
      useNewPlayerBottomStyle: style['use_new_bottom_style'] == true,
      hasBanner: style['has_banner'] == true,
      padNewBottomStyle: style['pad_new_bottom_style'] == true,
      reverseClearScreen: style['reverse_clear_screen'] == true,
      landscapeLockEnabled: style['landscape_lock_enabled'] == true,
      defaultVideoSizeAspectFit: style['default_video_size_aspect_fit'] == true,
      relateBookInEpisodesDialog:
          style['relate_book_in_episodes_dialog'] == true,
      morePanelStyle: morePanelStyle is int ? morePanelStyle : null,
    );
  }

  /// Loads the bundled config. A missing or malformed file keeps the defaults
  /// rather than failing startup: the switches are decoration compared to a
  /// playable series.
  ///
  /// The bundle read happens at most once per process: widget tests preload it
  /// inside `runAsync`, and a second asset read would land on the fake-async
  /// path and never complete.
  static Future<PlayerStyleConfig> load({
    AssetBundle? bundle,
    bool force = false,
  }) async {
    if (_loaded && !force) return instance;
    _loaded = true;
    try {
      final raw = await (bundle ?? rootBundle).loadString(
        'assets/config/config.json',
      );
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        instance = fromJson(decoded);
      }
    } catch (_) {
      // 保留默认值。
    }
    return instance;
  }
}
