import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'backend_transport.dart';
import 'legado_http_tts_synthesizer.dart';
import 'native_player.dart';

/// Plays a fixed sample with the app's decoder, without creating a book
/// playback session, changing the default engine or saving the draft.
class LegadoHttpTtsPreview {
  LegadoHttpTtsPreview({
    NativePlayer Function()? playerFactory,
    Future<Directory> Function()? temporaryDirectory,
  }) : _playerFactory = playerFactory ?? (() => NativePlayer(audioOnly: true)),
       _temporaryDirectory = temporaryDirectory ?? getTemporaryDirectory;

  final NativePlayer Function() _playerFactory;
  final Future<Directory> Function() _temporaryDirectory;

  Future<void> play(
    LegadoHttpTtsAudio audio, {
    required BackendRequest cancellation,
    required void Function() onPlaying,
    double rate = 1,
  }) async {
    final extension = audio.extension;
    if (extension == null || audio.bytes.isEmpty) {
      throw const LegadoHttpTtsException('无法识别试听音频格式');
    }
    if (cancellation.isCancelled) throw BackendRequestAborted('试听已取消');
    final directory = await (await _temporaryDirectory()).createTemp('fq-tts-');
    final file = File.fromUri(directory.uri.resolve('preview.$extension'));
    NativePlayer? player;
    final subscriptions = <StreamSubscription>[];
    final finished = Completer<Object?>();
    void finish([Object? error]) {
      if (!finished.isCompleted) finished.complete(error);
    }

    void cancel() => finish(BackendRequestAborted('试听已取消'));
    try {
      await file.writeAsBytes(audio.bytes, flush: true);
      if (!cancellation.register(cancel)) throw BackendRequestAborted('试听已取消');
      final decoder = player = _playerFactory();
      var started = false;
      void playing(bool value) {
        if (!value || started || finished.isCompleted) return;
        started = true;
        onPlaying();
      }

      decoder.onAudioFocusLost = () =>
          finish(const LegadoHttpTtsException('试听已中断'));
      subscriptions.add(decoder.playingStream.listen(playing));
      subscriptions.add(decoder.errorStream.listen(finish));
      subscriptions.add(
        decoder.completedStream.listen((completed) {
          if (completed) finish();
        }),
      );

      Future<Object?> start() async {
        await decoder.create(file.uri.toString(), '');
        if (finished.isCompleted) return finished.future;
        if (decoder.lastError case final error?) return error;
        await decoder.setRate(rate);
        if (finished.isCompleted) return finished.future;
        await decoder.play();
        playing(decoder.playing);
        return finished.future;
      }

      final result = await Future.any([finished.future, start()]).timeout(
        const Duration(minutes: 1),
        onTimeout: () => const LegadoHttpTtsException('试听超时，请检查音频格式'),
      );
      if (result != null) throw result;
      if (!started) throw const LegadoHttpTtsException('本机未能播放试听音频');
    } on BackendRequestAborted {
      rethrow;
    } on LegadoHttpTtsException {
      rethrow;
    } catch (error) {
      throw LegadoHttpTtsException('本机无法解码或播放试听音频（${error.runtimeType}）');
    } finally {
      cancellation.unregister(cancel);
      finish();
      try {
        for (final subscription in subscriptions) {
          await subscription.cancel();
        }
        await player?.dispose();
      } finally {
        if (await file.exists()) await file.delete();
        await directory.delete();
      }
    }
  }
}
