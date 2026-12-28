import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Saved desktop video default, independent of mute and the volume slider.
/// Reapplying the same setting also clears temporary per-player overrides.
class DesktopVideoGain extends ChangeNotifier implements ValueListenable<int> {
  static final instance = DesktopVideoGain();
  static const key = 'desktop_video_gain_db';
  static const maxDb = 12;
  static const quickDb = 6;

  int _value = 0;
  @override
  int get value => _value;

  void loadFrom(SharedPreferences prefs) {
    final db = prefs.get(key);
    _value = db is int && db >= 0 && db <= maxDb ? db : 0;
    notifyListeners();
  }

  Future<bool> save(int db) async {
    if (db < 0 || db > maxDb) return false;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!await prefs.setInt(key, db)) return false;
    } catch (_) {
      return false;
    }
    _value = db;
    notifyListeners();
    return true;
  }
}

/// Per-player gain. The bundled Windows libmpv omits most FFmpeg filters,
/// including alimiter. With mpv's default ReplayGain mode (off), the fallback
/// is an independent dB gain, after the ordinary volume curve. It also works
/// before the audio device is ready and never changes mute or saved volume.
class DesktopVolumeBoost extends ChangeNotifier {
  DesktopVolumeBoost({
    required this.setProperty,
    required this.getProperty,
    this.onChanged,
  });

  final Future<void> Function(String, String) setProperty;
  final Future<String> Function(String) getProperty;
  final VoidCallback? onChanged;

  static const _property = 'replaygain-fallback';
  int _gainDb = 0;
  int get gainDb => _gainDb;
  bool get enabled => _gainDb > 0;
  bool _busy = false;
  bool get busy => _busy;
  bool _disposed = false;
  ValueListenable<int>? _preference;
  int? _pending;

  int get _defaultDb {
    final db = _preference?.value ?? 0;
    return db >= 0 && db <= DesktopVideoGain.maxDb ? db : 0;
  }

  int get quickDb {
    if (enabled) return gainDb;
    return _defaultDb > 0 ? _defaultDb : DesktopVideoGain.quickDb;
  }

  Future<void> bind(ValueListenable<int> preference) async {
    if (_disposed) return;
    _preference?.removeListener(_sync);
    _preference = preference..addListener(_sync);
    await _sync();
  }

  Future<void> _sync() async {
    if (_busy) {
      _pending = _defaultDb;
    } else {
      await _apply(_defaultDb);
    }
  }

  Future<bool> toggle() => _apply(enabled ? 0 : quickDb);

  Future<bool> _apply(int target) async {
    if (_busy || _disposed) return false;
    if (target == _gainDb) return true;
    _busy = true;
    notifyListeners();
    try {
      // Never race a preference change against a pending native readback.
      while (true) {
        final ok = await _write(target);
        if (_disposed || _pending == null) return ok;
        target = _pending!;
        _pending = null;
        if (target == _gainDb) return true;
      }
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<bool> _write(int target) async {
    final previous = _gainDb;
    try {
      await setProperty(_property, '$target');
      if (_disposed) return false;
      // media_kit does not propagate mpv_set_property_string's return code.
      final actual = double.tryParse(await getProperty(_property));
      if (_disposed) return false;
      if (actual != target) return false;
      _gainDb = target;
      onChanged?.call();
      return true;
    } catch (_) {
      return false;
    } finally {
      if (!_disposed && _gainDb != target) {
        try {
          await setProperty(_property, '$previous');
        } catch (_) {
          // The player may already be tearing down.
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _preference?.removeListener(_sync);
    super.dispose();
  }
}
