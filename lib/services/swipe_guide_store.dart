import 'package:hive_ce/hive.dart';

import 'encrypted_hive.dart';

/// Records whether the playback seek gesture has been explained.
class SwipeGuideStore {
  SwipeGuideStore._();

  static final SwipeGuideStore instance = SwipeGuideStore._();

  static const boxName = 'guide';

  /// 播放页「左右滑动可调整进度」引导（`@string/cha`，`of3/a.java`）——
  /// 官方同类的首次引导，同一「每台设备一次」语义。
  static const _seekHintKey = 'horizontal_seek_hint_shown_v1';

  Box<dynamic>? _box;

  Box<dynamic>? get _openBox {
    final box = _box;
    return box != null && box.isOpen ? box : null;
  }

  Future<void> init() async {
    if (_openBox != null) return;
    _box = await EncryptedHive.openBox<dynamic>(Hive, boxName);
  }

  /// Whether the box is usable. `seekHintShown` degrades to false on a closed
  /// box, which would re-show the 播放页 seek hint every launch in a host that
  /// never called [init]; callers that gate *display* should test this first.
  bool get ready => _openBox != null;

  bool get seekHintShown => _openBox?.get(_seekHintKey) == true;

  Future<void> markSeekHintShown() async {
    final box = _openBox;
    if (box == null) return;
    await box.put(_seekHintKey, true);
  }

  /// Test seam: forget the flag so a case can exercise the first-run path.
  Future<void> reset() async {
    final box = _openBox;
    if (box == null) return;
    await box.delete(_seekHintKey);
  }
}
