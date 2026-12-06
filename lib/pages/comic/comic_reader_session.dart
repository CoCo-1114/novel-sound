part of '../comic_reader_page.dart';

/// 漫画阅读器的会话逻辑：章节加载、位置记录、阅读时长与章节跳转。
///
extension _ComicReaderSession on _ComicReaderPageState {
  /// 记住目录，让「最近阅读/书架」下次能跳过详情页直接进漫画。
  ///
  /// 写入失败不影响阅读：拿不到目录最多是下次仍走详情页。
  Future<void> _rememberCatalogue() async {
    try {
      final store = widget.cache ?? ChapterCacheStore.instance;
      await store.saveBook(
        CachedBook(
          id: widget.bookId,
          title: widget.title,
          cover: widget.cover,
          chapters: widget.chapters,
        ),
      );
    } catch (_) {
      // 缓存不可写时保持原有入口。
    }
  }

  Future<void> _loadChapter() async {
    if (widget.chapters.isEmpty) return;
    final generation = ++_loadGeneration;
    final chapter = _chapter;
    _saveTimer?.cancel();
    ++_restoreTicket;
    // 换章后由新的 PageController(initialPage) 决定翻页起点。
    _pageController?.dispose();
    _pageController = null;
    _nextImageRequest?.cancel();
    _nextImageRequest = null;
    _setState(() {
      _loading = true;
      _error = null;
      _progressReady = false;
      _restoring = true;
      _sessionActive = false;
      _images = const [];
      _ratios = const [];
      _spans.clear();
      _nextChapterError = null;
      _readyImages.clear();
      _layout = null;
      _previousLayout = null;
      _restoreAnchor = null;
      _zoomAnchor = null;
      _visiblePage = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    // Serialized history reads also wait for the departing reader's save.
    final history = _history.load(widget.bookId).catchError((Object _) => null);
    try {
      _imageRequest?.cancel();
      final request = _imageRequest = BackendRequest();
      final images = await _requestChapterImages(chapter, request);
      if (!mounted || generation != _loadGeneration) return;
      final saved = await history;
      if (!mounted || generation != _loadGeneration) return;
      var position = 0.0;
      if (saved?['chapterId']?.toString() == chapter.itemId &&
          saved?['positionUnit'] == 'comic-page') {
        final value = saved?['position'];
        if (value is num && value.isFinite) {
          position = value.toDouble().clamp(0.0, images.length.toDouble());
        }
      }
      _setState(() {
        _images = List.unmodifiable(images);
        _ratios = images.map(_initialRatio).toList();
        _spans.add((chapter: _chapterIndex, start: 0, length: images.length));
        _restoreAnchor = _pagedMode ? null : position;
        _restoring = !_pagedMode;
        _lastPosition = position;
        _visiblePage = position.floor().clamp(0, images.length - 1);
        ++_layoutRevision;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      _setState(() {
        _error = userFacingError(error);
        _loading = false;
      });
    }
  }

  Future<List<ComicImage>> _requestChapterImages(
    Chapter chapter,
    BackendRequest request,
  ) async {
    final api = widget.comicApi ?? ApiClient.instance;
    final images = await api.withCancellation(
      request,
      () =>
          widget.chapterLoader?.call(chapter) ??
          api.comicImages(chapter.itemId, bookId: widget.bookId),
    );
    if (images.isEmpty) throw const ApiException('本章暂无可阅读图片');
    return images;
  }

  _ComicChapterSpan _spanAt(int page) =>
      _spans.lastWhere((span) => span.start <= page);

  int _pageNumberAt(int page) => page - _spanAt(page).start + 1;

  bool get _hasFollowingChapter =>
      _spans.isNotEmpty && _spans.last.chapter + 1 < widget.chapters.length;

  Future<void> _joinNextChapter({bool retry = false}) async {
    if (!_hasFollowingChapter || _nextImageRequest != null) return;
    if (!retry && _nextChapterError != null) return;
    final index = _spans.last.chapter + 1;
    final generation = _loadGeneration;
    final request = BackendRequest();
    _setState(() {
      _nextImageRequest = request;
      _nextChapterError = null;
    });
    try {
      final images = await _requestChapterImages(
        widget.chapters[index],
        request,
      );
      if (!mounted || generation != _loadGeneration) return;
      _setState(() {
        _spans.add((
          chapter: index,
          start: _images.length,
          length: images.length,
        ));
        _images = List.unmodifiable([..._images, ...images]);
        _ratios.addAll(images.map(_initialRatio));
        _nextImageRequest = null;
        ++_layoutRevision;
      });
    } catch (error) {
      if (!mounted || generation != _loadGeneration) return;
      _setState(() {
        _nextImageRequest = null;
        _nextChapterError = userFacingError(error);
      });
    }
  }

  static double _initialRatio(ComicImage image) {
    final width = image.width;
    final height = image.height;
    return width != null && height != null && width > 0 && height > 0
        ? (width / height).clamp(0.01, 20.0)
        : 2 / 3;
  }

  double _logicalPosition() {
    if (_pagedMode) {
      final controller = _pageController;
      if (controller != null && controller.hasClients) {
        final page = controller.page;
        if (page != null && page.isFinite) return page.roundToDouble();
      }
      return _lastPosition;
    }
    if (_layout == null || !_scroll.hasClients) return _lastPosition;
    final scroll = _scroll.position;
    if (scroll.hasContentDimensions &&
        scroll.maxScrollExtent > 0 &&
        scroll.pixels >= scroll.maxScrollExtent - 1 &&
        _readyImages.contains(_images.length - 1)) {
      return _images.length.toDouble();
    }
    return _layout!.positionAtOffset(scroll.pixels);
  }

  void _updateImageSize(int generation, int index, int width, int height) {
    if (!mounted || generation != _loadGeneration || index >= _images.length) {
      return;
    }
    final newlyReady = _readyImages.add(index);
    final ratio = (width / height).clamp(0.01, 20.0);
    if ((_ratios[index] - ratio).abs() > 0.0001) {
      _ratios[index] = ratio;
      ++_layoutRevision;
      if (!_pagedMode) {
        _setState(() {});
        return;
      }
    }
    if (newlyReady) {
      _recordVisiblePosition();
    }
  }

  void _imageFailed(int generation, int index) {
    if (!mounted || generation != _loadGeneration) return;
    _readyImages.remove(index);
    if (_visiblePage == index) {
      _settleReadTime();
      _sessionActive = false;
    }
  }

  ComicPageLayout _layoutFor(double width) {
    if (_layout != null &&
        _layoutWidth == width &&
        _builtLayoutRevision == _layoutRevision) {
      return _layout!;
    }
    _previousLayout = _restoreAnchor == null ? _layout : null;
    _layout = ComicPageLayout(
      List.generate(
        _ratios.length,
        (index) =>
            (width / _ratios[index]).clamp(96.0, width * 100) +
            (index < _ratios.length - 1 ? _readingMode.pageGap : 0),
      ),
    );
    _layoutWidth = width;
    _builtLayoutRevision = _layoutRevision;
    _scheduleRestore();
    return _layout!;
  }

  /// 在绘制前按最新手势位置补偿页高变化，避免打断拖动或惯性滚动。
  double _takeLayoutCorrection() {
    final previous = _previousLayout;
    _previousLayout = null;
    final zoomAnchor = _zoomAnchor;
    _zoomAnchor = null;
    if (previous == null || !_scroll.hasClients) return 0;
    final scroll = _scroll.position;
    if (!scroll.hasContentDimensions || !scroll.hasPixels) return 0;
    final oldMax = scroll.maxScrollExtent;
    final oldOffset = scroll.pixels.clamp(0.0, oldMax);
    final newLayout = _layout!;
    final newMax = math.max(
      0.0,
      newLayout.totalHeight - scroll.viewportDimension,
    );
    final atEnd =
        zoomAnchor == null &&
        previous.pageCount == newLayout.pageCount &&
        oldMax > 0 &&
        oldOffset >= oldMax - 1 &&
        _readyImages.contains(_images.length - 1);
    final oldPosition = previous.positionAtOffset(
      oldOffset + (zoomAnchor?.from ?? 0),
    );
    final newOffset = atEnd
        ? newMax
        : (newLayout.offsetForPosition(oldPosition) - (zoomAnchor?.to ?? 0))
              .clamp(0.0, newMax);
    return newOffset - oldOffset;
  }

  /// 只有打开章节或切回条漫时才主动跳转。
  void _scheduleRestore() {
    final generation = _loadGeneration;
    final ticket = ++_restoreTicket;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _loadGeneration ||
          ticket != _restoreTicket ||
          _pagedMode ||
          !_scroll.hasClients ||
          _layout == null) {
        return;
      }
      final anchor = _restoreAnchor;
      _restoreAnchor = null;
      if (anchor != null) {
        _scroll.jumpTo(
          _layout!
              .offsetForPosition(anchor)
              .clamp(0.0, _scroll.position.maxScrollExtent),
        );
      }
      _restoring = false;
      _recordVisiblePosition();
    });
  }

  void _recordVisiblePosition() {
    if (_restoring || _images.isEmpty) return;
    if (!_pagedMode && !_scroll.hasClients) return;
    final position = _logicalPosition();
    final page = position.floor().clamp(0, _images.length - 1);
    if (_visiblePage != page) _setState(() => _visiblePage = page);
    if (!_readyImages.contains(page)) {
      _settleReadTime();
      _sessionActive = false;
      return;
    }
    final chapter = _spanAt(page).chapter;
    final changedChapter = _chapterIndex != chapter;
    if (changedChapter) _setState(() => _chapterIndex = chapter);
    _lastPosition = position;
    final firstDisplay = !_progressReady;
    _progressReady = true;
    _startReadTime();
    if (firstDisplay || changedChapter) {
      unawaited(_saveProgress(createHistory: true));
    }
    if (_hasFollowingChapter && _isNearEnd(page)) {
      unawaited(_joinNextChapter());
    }
  }

  bool _isNearEnd(int page) {
    final firstUpcomingPage = math.max(_spans.last.start, _images.length - 2);
    if (page >= firstUpcomingPage) return true;
    final layout = _layout;
    if (_pagedMode || layout == null || !_scroll.hasClients) return false;
    final scroll = _scroll.position;
    return scroll.hasContentDimensions &&
        layout.positionAtOffset(scroll.pixels + scroll.viewportDimension) >
            firstUpcomingPage;
  }

  void _onScroll() {
    _saveTimer?.cancel();
    if (_restoring) return;
    _recordVisiblePosition();
    if (!_progressReady) return;
    _saveTimer = Timer(const Duration(milliseconds: 500), () {
      _settleReadTime();
      unawaited(_saveProgress());
    });
  }

  /// 翻页模式的位置回调：与滚动模式共用同一套记录/保存路径。
  void _onPageChanged(int page) {
    if (page >= _images.length) {
      unawaited(_joinNextChapter());
      return;
    }
    if (_visiblePage != page) _setState(() => _visiblePage = page);
    if (_restoring) return;
    _recordVisiblePosition();
    if (!_progressReady) return;
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 500), () {
      _settleReadTime();
      unawaited(_saveProgress());
    });
  }

  int _currentPageIndex() {
    if (_images.isEmpty) return 0;
    return _logicalPosition().floor().clamp(0, _images.length - 1).toInt();
  }

  /// 切换版式时保留当前图片。条漫之间切换也保留页内位置。
  void _changeReadingMode(ComicReadingMode mode, {required bool asDefault}) {
    ++_readingModeRevision;
    final preference = asDefault
        ? _ComicReaderPageState._defaultReadingModeKey
        : _comicModeKey;
    _applyReadingModes(
      asDefault ? _comicMode : mode,
      asDefault ? mode : _defaultMode,
    );
    unawaited(_saveReadingMode(preference, mode));
  }

  void _applyReadingModes(
    ComicReadingMode comicMode,
    ComicReadingMode defaultMode,
  ) {
    if (_comicMode == comicMode && _defaultMode == defaultMode) return;
    final oldMode = _readingMode;
    final next = comicMode == ComicReadingMode.inherit
        ? defaultMode
        : comicMode;
    final updateViewport = oldMode != next && _images.isNotEmpty;
    final position = _logicalPosition();
    final page = _currentPageIndex();
    final stale = _pageController;
    _setState(() {
      _comicMode = comicMode;
      _defaultMode = defaultMode;
      if (!updateViewport) return;
      _zoomAnchor = null;
      _previousLayout = null;
      ++_layoutRevision;
      if (_pagedMode) {
        _restoreAnchor = null;
        _visiblePage = page;
        if (_readyImages.contains(page)) _lastPosition = page.toDouble();
        _restoring = false;
        _pageController = PageController(initialPage: page, keepPage: false);
      } else {
        _pageController = null;
        _restoreAnchor = oldMode.isPaged ? page.toDouble() : position;
        _restoring = true;
      }
    });
    if (!updateViewport) return;
    stale?.dispose();
    if (!_pagedMode) {
      // 布局可能命中缓存，不会自动排队恢复回调，这里显式回到当前页。
      _scheduleRestore();
    }
  }

  Future<void> _saveReadingMode(String key, ComicReadingMode mode) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (await preferences.setString(key, mode.name)) return;
    } catch (_) {
      // The active reading mode is still available for this session.
    }
    if (mounted) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('阅读模式保存失败')));
    }
  }

  void _anchorStripZoom(double from, double to) {
    _zoomAnchor = (from: _zoomAnchor?.from ?? from, to: to);
  }

  void _startReadTime() {
    if (_appActive &&
        _progressReady &&
        !_sessionActive &&
        _readyImages.contains(_visiblePage)) {
      _readStart = DateTime.now();
      _sessionActive = true;
    }
  }

  void _settleReadTime() {
    if (!_sessionActive) return;
    final now = DateTime.now();
    final seconds = now.difference(_readStart).inMilliseconds / 1000;
    _readStart = now;
    if (seconds >= 1) {
      unawaited(
        _readerStore
            .accumulateReadTime(widget.bookId, 'manga', seconds)
            .catchError((Object _) {}),
      );
    }
  }

  Future<void> _saveProgress({bool createHistory = false}) async {
    if (!_progressReady || _images.isEmpty) return;
    // Only a successfully displayed image advances the durable position.
    // _logicalPosition falls back to _lastPosition when no controller is
    // attached, and _lastPosition itself only moves on displayed pages.
    if (!_restoring) {
      final position = _logicalPosition();
      final page = position.floor().clamp(0, _images.length - 1);
      if (_readyImages.contains(page)) _lastPosition = position;
    }
    final page = _lastPosition.floor().clamp(0, _images.length - 1);
    final span = _spanAt(page);
    final chapterPosition = _lastPosition - span.start;
    await _history.save({
      'id': widget.bookId,
      'bookId': widget.bookId,
      'kind': 'manga',
      'title': widget.title,
      'cover': widget.cover,
      'chapterId': widget.chapters[span.chapter].itemId,
      'episode': span.chapter,
      'position': chapterPosition,
      'maxScroll': span.length.toDouble(),
      'positionUnit': 'comic-page',
      'progress':
          ((span.chapter + chapterPosition / span.length) /
                  widget.chapters.length)
              .clamp(0.0, 1.0),
      'time': DateTime.now().millisecondsSinceEpoch,
    }, createHistory: createHistory);
  }

  void _changeChapter(int index) {
    if (index < 0 ||
        index >= widget.chapters.length ||
        index == _chapterIndex) {
      return;
    }
    _saveTimer?.cancel();
    _settleReadTime();
    unawaited(
      _saveProgress(),
    ); // Snapshot is captured before changing chapters.
    _setState(() => _chapterIndex = index);
    unawaited(_loadChapter());
  }

  void _reloadChapter() {
    _settleReadTime();
    unawaited(_saveProgress());
    unawaited(_loadChapter());
  }

  Future<void> _showDirectory() async {
    _readerPanelOpen = true;
    final selected = await showComicDirectorySheet(
      context: context,
      chapters: widget.chapters,
      currentIndex: _chapterIndex,
    );
    if (mounted && selected != null) _changeChapter(selected);
  }

  PageController _ensurePageController() => _pageController ??= PageController(
    initialPage: _visiblePage,
    keepPage: false,
  );

  void _updateImageSizeForGeneration(int index, int width, int height) =>
      _updateImageSize(_loadGeneration, index, width, height);

  void _imageFailedForGeneration(int index) =>
      _imageFailed(_loadGeneration, index);
}
