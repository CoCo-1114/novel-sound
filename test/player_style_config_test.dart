import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/player_style_config.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => PlayerStyleConfig.instance = PlayerStyleConfig.defaults);

  test('defaults keep optional controls disabled', () {
    const config = PlayerStyleConfig.defaults;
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

  test('reads the local player style settings', () {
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

  test('the more panel is light by default and dark for a nonzero style', () {
    for (final style in [null, 0, 1, 2]) {
      final config = PlayerStyleConfig.fromJson({
        'player_style': {'more_panel_style': style},
      });
      expect(config.morePanelStyle, style);
      expect(config.morePanelDarkStyle, style != null && style != 0);
    }
  });

  test(
    'the bundled app settings enable the new bottom bar and landscape lock',
    () async {
      final config = await PlayerStyleConfig.load(force: true);
      expect(config.useNewPlayerBottomStyle, isTrue);
      expect(config.landscapeLockEnabled, isTrue);
      expect(config.morePanelDarkStyle, isFalse);
    },
  );

  test(
    'load reads the bundled config and survives a malformed bundle',
    () async {
      final loaded = await PlayerStyleConfig.load(
        force: true,
        bundle: _StringBundle('''
{
  "player_style": {"use_new_bottom_style": true, "landscape_lock_enabled": true}
}
'''),
      );
      expect(loaded.useNewPlayerBottomStyle, isTrue);
      expect(loaded.landscapeLockEnabled, isTrue);
      expect(PlayerStyleConfig.instance.landscapeLockEnabled, isTrue);

      PlayerStyleConfig.instance = PlayerStyleConfig.defaults;
      final broken = await PlayerStyleConfig.load(
        force: true,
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
