/// Monotonic elapsed time. Android samples also include time spent suspended.
class PlaybackClock {
  PlaybackClock({int Function()? readLocal, this.readNative}) {
    final watch = Stopwatch()..start();
    _readLocal = readLocal ?? () => watch.elapsedMilliseconds;
  }

  late final int Function() _readLocal;
  final Future<int?> Function()? readNative;
  int? _nativeOrigin;
  int _offset = 0;
  Future<void>? _sync;

  int get now => _readLocal() + _offset;

  Future<void> synchronize() =>
      _sync ??= _synchronize().whenComplete(() => _sync = null);

  Future<void> _synchronize() async {
    try {
      final sample = await readNative?.call();
      if (sample == null || sample < 0) return;
      _nativeOrigin ??= sample - now;
      final elapsed = sample - _nativeOrigin!;
      final correction = elapsed - now;
      if (correction > 0) _offset += correction;
    } catch (_) {
      // Monotonic local time remains usable if the platform is unavailable.
    }
  }
}
