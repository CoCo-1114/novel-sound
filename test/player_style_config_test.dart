import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/player_style_config.dart';

/// 播放器配置的解析用例。
///
/// `assets/config/config.json` 由插件配置归一化为 `player_style` 节；
/// `newBottomStyle` 是「或」，清屏反转、横屏锁定与更多面板样式各自独立，
/// 默认全部关闭。
void main() {
  tearDown(() => PlayerStyleConfig.instance = PlayerStyleConfig.defaults);

  test('defaults match the official shipped defaults', () {
    const config = PlayerStyleConfig.defaults;
    // 官方 `PlayerBottomStyleConfig()` 默认 (false, false)，但本仓库发布的
    // config.json 显式打开新底栏；默认常量本身按官方类走。
    expect(config.useNewPlayerBottomStyle, isFalse);
    expect(config.hasBanner, isFalse);
    expect(config.padNewBottomStyle, isFalse);
    expect(config.reverseClearScreen, isFalse);
    expect(config.landscapeLockEnabled, isFalse);
  });

  test('the bottom style is an OR of both fields', () {
    expect(const PlayerStyleConfig().newBottomStyle, isFalse);
    expect(
      const PlayerStyleConfig(
        useNewPlayerBottomStyle: false,
        hasBanner: true,
      ).newBottomStyle,
      isTrue,
    );
    expect(
      const PlayerStyleConfig(useNewPlayerBottomStyle: true).newBottomStyle,
      isTrue,
    );
  });

  test('parses the bundled player_style keys out of config.json', () {
    final config = PlayerStyleConfig.fromJson({
      'player_style': {
        'use_new_bottom_style': true,
        'has_banner': false,
        'reverse_clear_screen': true,
        'landscape_lock_enabled': true,
        'pad_new_bottom_style': true,
      },
    });
    expect(config.useNewPlayerBottomStyle, isTrue);
    expect(config.hasBanner, isFalse);
    expect(config.reverseClearScreen, isTrue);
    expect(config.landscapeLockEnabled, isTrue);
    expect(config.padNewBottomStyle, isTrue);
  });

  test('a missing section keeps every switch off', () {
    final config = PlayerStyleConfig.fromJson({'port': 18921});
    expect(config.useNewPlayerBottomStyle, isFalse);
    expect(config.reverseClearScreen, isFalse);
    expect(config.landscapeLockEnabled, isFalse);
  });

  test('more_panel_style 未下发或 style=0 走浅色面板', () {
    // style 为 null（键缺失/空配置/未下发）或 0
    // 都是浅色支（用户设备命中的形态）；d() 只看 style，enable 不参与。
    expect(
      PlayerStyleConfig.fromJson({'port': 18921}).morePanelDarkStyle,
      isFalse,
    );
    expect(
      PlayerStyleConfig.fromJson({
        'player_style': <String, dynamic>{},
      }).morePanelDarkStyle,
      isFalse,
    );
    expect(
      PlayerStyleConfig.fromJson({
        'player_style': {'more_panel_style': 0},
      }).morePanelDarkStyle,
      isFalse,
    );
    // enable=false 不改变分支（官方 c() 默认 true，与 d() 正交）；style=0
    // 照实解析进字段，浅色判定由 morePanelDarkStyle 收口。
    final zero = PlayerStyleConfig.fromJson({
      'player_style': {'more_panel_style': 0, 'enable': false},
    });
    expect(zero.morePanelStyle, 0);
    expect(zero.morePanelDarkStyle, isFalse);
  });

  test('more_panel_style style=1/2 走深色面板', () {
    // 深色 V2 分支由这两个值开门。
    expect(
      PlayerStyleConfig.fromJson({
        'player_style': {'more_panel_style': 1},
      }).morePanelDarkStyle,
      isTrue,
    );
    expect(
      PlayerStyleConfig.fromJson({
        'player_style': {'more_panel_style': 2},
      }).morePanelDarkStyle,
      isTrue,
    );
  });

  test(
    'load reads the bundled config and survives a malformed bundle',
    () async {
      final loaded = await PlayerStyleConfig.load(
        bundle: _StringBundle('''
{
  "player_style": {
    "use_new_bottom_style": true,
    "landscape_lock_enabled": true
  }
}
'''),
      );
      expect(loaded.useNewPlayerBottomStyle, isTrue);
      expect(loaded.landscapeLockEnabled, isTrue);
      expect(PlayerStyleConfig.instance.landscapeLockEnabled, isTrue);

      PlayerStyleConfig.instance = PlayerStyleConfig.defaults;
      final broken = await PlayerStyleConfig.load(
        bundle: _StringBundle('not json at all'),
      );
      expect(broken, same(PlayerStyleConfig.defaults));
      expect(PlayerStyleConfig.instance.landscapeLockEnabled, isFalse);
    },
  );
}

class _StringBundle extends CachingAssetBundle {
  _StringBundle(this.contents);

  final String contents;

  @override
  Future<ByteData> load(String key) async =>
      ByteData.sublistView(Uint8List.fromList(contents.codeUnits));
}
