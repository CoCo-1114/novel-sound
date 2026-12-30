import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../../services/chapter_cache_store.dart';
import '../../services/chapter_offline_images.dart';
import '../../services/chapter_text_formatter.dart';
import '../../services/legado_local_script.dart';
import '../../services/poster_cache.dart';
import '../../services/wic_heif_decoder.dart';
import 'heif_illustration_provider.dart';
import 'legado_image_provider.dart';
import 'reader_illustration.dart';

/// Tries the downloaded copy before mounting the ordinary network provider.
class ReaderDownloadedIllustration extends StatefulWidget {
  const ReaderDownloadedIllustration({
    super.key,
    required this.image,
    required this.scope,
    @visibleForTesting this.cacheManager,
  });

  final ChapterImage image;
  final ChapterIllustrationScope scope;
  final PosterCache? cacheManager;

  @override
  State<ReaderDownloadedIllustration> createState() =>
      _ReaderDownloadedIllustrationState();
}

class _ReaderDownloadedIllustrationState
    extends State<ReaderDownloadedIllustration> {
  late Future<Uint8List?> _bytes = _read();
  Uint8List? _providerBytes;
  ReaderImageProviderFactory? _downloadedProvider;
  ReaderImageProviderFactory? _scriptProvider;
  LegadoImageScript? _imageScript;
  int _generation = 0;

  Future<Uint8List?> _read() => widget.scope.cache
      .offlineIllustration(
        widget.scope.bookId,
        widget.scope.chapterId,
        widget.image.cacheKey,
      )
      .timeout(const Duration(seconds: 3));

  @override
  void initState() {
    super.initState();
    widget.scope.cache.offlineImageChanges.addListener(_offlineChanged);
  }

  void _offlineChanged() {
    final event = widget.scope.cache.offlineImageChanges.value;
    final url = event?.url;
    if (event == null ||
        (event.bookId != null && event.bookId != widget.scope.bookId) ||
        (event.chapterId != null &&
            event.chapterId != widget.scope.chapterId) ||
        (url != null &&
            (_downloadedProvider != null ||
                !ChapterOfflineImages.sameResource(
                  url,
                  widget.image.cacheKey,
                )))) {
      return;
    }
    setState(_reload);
  }

  void _reload() {
    ++_generation;
    _bytes = _read();
    _providerBytes = null;
    _downloadedProvider = null;
    _imageScript = null;
    _scriptProvider = null;
  }

  /// Drops a corrupt offline copy on user retry so [ReaderIllustration] can
  /// fall back to its ordinary network/disk-cache provider.
  Future<void> _dropCorruptOfflineCopy(
    ChapterIllustrationScope scope,
    String url,
    int generation,
  ) async {
    try {
      await scope.cache.removeOfflineIllustration(
        scope.bookId,
        scope.chapterId,
        url,
      );
    } catch (_) {
      // A store error must not block falling back to the network provider.
    }
    // The inline widget may already show another chapter while an old retry
    // (including one in its fullscreen route) is still deleting its source.
    if (!mounted || generation != _generation) return;
    setState(() {
      ++_generation;
      _bytes = Future<Uint8List?>.value(null);
      _providerBytes = null;
      _downloadedProvider = null;
      _imageScript = null;
      _scriptProvider = null;
    });
  }

  @override
  void didUpdateWidget(ReaderDownloadedIllustration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scope.cache != widget.scope.cache) {
      oldWidget.scope.cache.offlineImageChanges.removeListener(_offlineChanged);
      widget.scope.cache.offlineImageChanges.addListener(_offlineChanged);
    }
    if (oldWidget.scope != widget.scope ||
        oldWidget.cacheManager != widget.cacheManager ||
        oldWidget.image.cacheKey != widget.image.cacheKey) {
      _reload();
    }
  }

  @override
  void dispose() {
    widget.scope.cache.offlineImageChanges.removeListener(_offlineChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List?>(
    future: _bytes,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Center(child: CircularProgressIndicator.adaptive());
      }
      final bytes = snapshot.data;
      final scope = widget.scope;
      final image = widget.image;
      final url = image.url;
      final key = image.cacheKey;
      final generation = _generation;
      final source = LegadoLocalScript.forBook(scope.bookId);
      final offlineOnly =
          scope.bookId.startsWith('legado:') &&
          (source == null ||
              ReaderIllustrationBookScope.offlineOnlyOf(context));
      if (offlineOnly && bytes == null) {
        return const Center(
          child: FittedBox(fit: BoxFit.scaleDown, child: Text('插图未下载')),
        );
      }
      final script = _imageScript?.isCurrent == true
          ? _imageScript
          : source?.image(url, cover: false);
      if (!identical(_imageScript, script) ||
          !identical(bytes, _providerBytes)) {
        _imageScript = script;
        _providerBytes = bytes;
        _scriptProvider = null;
        _downloadedProvider = null;
        if (script != null) {
          final cache = widget.cacheManager;
          ReaderImageProviderFactory factory(Uint8List? offline) =>
              (_) => legadoImageProvider(
                script,
                image: image,
                width: 2048,
                height: 4096,
                offline: offline,
                cache: cache,
              );
          _scriptProvider = factory(null);
          if (bytes != null) _downloadedProvider = factory(bytes);
        } else if (bytes != null) {
          final ImageProvider<Object> provider =
              Platform.isWindows && looksLikeHeif(bytes)
              ? HeifIllustrationProvider(
                  'offline:$key',
                  loader: (_) async => bytes,
                  maxWidth: 2048,
                  maxHeight: 4096,
                )
              : ResizeImage(
                  MemoryImage(bytes),
                  width: 2048,
                  height: 4096,
                  policy: ResizeImagePolicy.fit,
                );
          _downloadedProvider = (_) => provider;
        }
      }
      return ReaderIllustration(
        image: widget.image,
        providerFactory: _downloadedProvider,
        networkProviderFactory: offlineOnly ? null : _scriptProvider,
        cacheManager: widget.cacheManager,
        onRetryProviderFailure: offlineOnly || _downloadedProvider == null
            ? null
            : () => _dropCorruptOfflineCopy(scope, key, generation),
      );
    },
  );
}
