part of '../reader_page.dart';

/// Reader preferences, device/brightness control and the settings sheets.
extension _ReaderPagePreferences on _ReaderPageState {
  bool get _paged => _preferences.pageMode == ReaderPageMode.paged;

  bool get _ownsDesktopShell =>
      isWindowsDesktop &&
      mounted &&
      widget.chapters.isNotEmpty &&
      (_routeCurrent || _ideasSheetOpen || _readerPanelOpen);

  void _setDesktopSidebarOpen(bool open) {
    if (_preferences.desktopSidebarOpen == open) return;
    _preferencesDirty = true;
    _setState(() {
      _preferences = _preferences.copyWith(desktopSidebarOpen: open);
    });
    _syncDesktopShell();
    if (_preferencesReady) {
      unawaited(_savePreferences());
    }
  }

  void _toggleDesktopSidebar() =>
      _setDesktopSidebarOpen(!_preferences.desktopSidebarOpen);

  /// 阅读器自己的书架条目（issue #103）：详情页传了原 item 就用它，否则按本页
  /// 已有的书籍字段兜底。书架 key 是 `kind:id`，这里固定 'book'——漫画走自己的
  /// 阅读器（kind 'manga'），两者在书架上本就是两条。
  MediaItem get _shelfEntry =>
      widget.shelfItem ??
      MediaItem(
        id: parseScopedBookId(widget.bookId)?.bookId ?? widget.bookId,
        source: parseScopedBookId(widget.bookId)?.source ?? 'catalog',
        title: widget.title,
        cover: widget.cover,
        author: '',
        badge: '',
        ep: '',
        kind: 'book',
      );

  bool get _nightAppearance =>
      isDarkAppearance(systemBrightness: _systemAppearanceBrightness);

  /// 明暗跟随应用外观，浅色模式下恢复保存的阅读纸色。
  ReaderThemePreset get _effectivePreset => _preferences.themePreset
      .forAppAppearance(night: _nightAppearance, eink: einkModeNotifier.value);

  Color get _effectiveBackgroundColor =>
      _displayPreferences.effectiveBackgroundColor;

  /// 让纸面、正文、标题和控制栏使用同一套显示偏好。
  ReaderPreferences get _displayPreferences {
    final eink = einkModeNotifier.value;
    final display = _preferences.forAppAppearance(
      night: _nightAppearance,
      eink: eink,
    );
    // 墨水屏最低 500 字重，用加粗让文字在刷新后更清晰。
    return eink
        ? display.copyWith(
            fontWeight: einkEffectiveFontWeight(
              eink: true,
              fontWeight: display.fontWeight,
            ),
          )
        : display;
  }

  /// 原生层（MainActivity.dispatchKeyEvent）拦截到音量键后回调：仅在阅读页
  /// 当前路由、未显示控制栏、已开启音量键翻页、且为分页模式时翻页。
  void _onVolumeKey(int direction) {
    if (!mounted ||
        !_routeCurrent ||
        _controlsVisible ||
        !_preferences.volumeKeyTurn ||
        !_paged) {
      return;
    }
    _takeOverListening();
    _stopAutoTurn();
    unawaited(_turnPage(direction));
  }

  /// 根据当前状态同步原生是否拦截音量键：仅当阅读页是当前路由、未显示控制栏、
  /// 已开启音量键翻页、且为分页模式时启用。其余情况放行系统音量。
  void _syncVolumeKeyEnabled() {
    unawaited(
      VolumeKeyService.instance.setEnabled(
        _routeCurrent &&
            _preferences.volumeKeyTurn &&
            !_controlsVisible &&
            _paged,
      ),
    );
  }

  void _syncSystemBars() {
    if (!_preferencesReady) return;
    unawaited(
      _device.setImmersive(
        _appActive &&
            (_routeCurrent || _ideasSheetOpen || _readerPanelOpen) &&
            widget.chapters.isNotEmpty,
        showStatusBar: _preferences.showSystemStatusBar,
        showNavigationBar: _preferences.showSystemNavigationBar,
      ),
    );
  }

  Future<void> _loadPreferences() async {
    ReaderPreferences preferences;
    try {
      preferences = await ReaderPreferences.load();
    } catch (_) {
      preferences = const ReaderPreferences();
    }
    if (!mounted) return;
    _setState(() {
      _preferences = preferences;
      _preferencesReady = true;
    });
    _syncDesktopShell();
    if (_controlsVisible) _loadReaderMenuData();
    _syncSystemBars();
    _syncVolumeKeyEnabled();
    await _loadFont(preferences.fontPath);
    if (mounted && _appActive) unawaited(_refreshDevice());
  }

  Future<void> _refreshDevice() async {
    if (!_preferencesReady || !_appActive || widget.chapters.isEmpty) return;
    final generation = ++_deviceGeneration;
    final status = await _device.start(
      followSystem: _preferences.followSystemBrightness,
      brightness: _preferences.brightness,
    );
    if (!mounted || generation != _deviceGeneration || !_appActive) return;
    _setState(() {
      _deviceAvailable = status != null;
      if (status != null) _deviceStatus = status;
    });
    if (status != null) {
      _deviceSubscription ??= _device.changes.listen((status) {
        if (mounted && _appActive) _setState(() => _deviceStatus = status);
      }, onError: (Object _) {});
    }
    // 进入阅读器即按偏好应用常亮(否则只有动过设置才生效)。
    unawaited(_device.keepScreenOn(_preferences.keepScreenOn));
  }

  Future<void> _loadFont(String path) async {
    final generation = ++_fontGeneration;
    try {
      final family = await ReaderFonts.load(path);
      if (!mounted || generation != _fontGeneration) return;
      _setState(() => _fontFamily = family);
    } on ReaderFontLimitException {
      if (!mounted || generation != _fontGeneration) return;
      _setState(() => _fontFamily = null);
      _showMessage('已导入字体过多，重启应用后可继续更换字体');
    } catch (_) {
      if (!mounted || generation != _fontGeneration) return;
      _setState(() {
        _fontFamily = null;
        _preferences = _preferences.copyWith(fontPath: '', fontName: '');
        _preferencesDirty = true;
      });
      _showMessage('字体无法读取，已使用系统字体');
    }
  }

  Future<ReaderFont?> _pickFont() async {
    final font = await _device.pickFont();
    if (font == null) return null;
    try {
      await ReaderFonts.load(font.path);
    } on ReaderFontLimitException {
      if (mounted) _showMessage('已导入字体过多，重启应用后可继续更换字体');
      return null;
    }
    return font;
  }

  Future<void> _savePreferences({bool applyKeepScreenOn = true}) async {
    if (applyKeepScreenOn) {
      unawaited(_device.keepScreenOn(_preferences.keepScreenOn));
    }
    if (!_preferencesReady || !_preferencesDirty) return;
    final snapshot = _preferences;
    _preferencesDirty = false;
    try {
      await snapshot.save();
    } catch (_) {
      _preferencesDirty = true;
      if (mounted) _showMessage('设置保存失败，请重试');
    }
  }

  void _showMessage(String message) {
    // Only the solid panel spans the viewport. The enclosing controls Column
    // also contains the right-hand listen/video buttons and their empty space.
    final classic = AppUiScope.isClassic(context);
    if (classic) {
      _readerNotice?.close();
      _readerNotice = null;
      _readerToastTimer?.cancel();
      _readerNoticeClassic = true;
      _setState(() {
        _readerToastImmediateDismiss = false;
        _readerToastMessage = message;
      });
      _readerToastTimer = Timer(const Duration(seconds: 2), () {
        if (!mounted) return;
        _setState(() {
          _readerToastMessage = null;
          _readerNoticeClassic = null;
        });
      });
      return;
    }
    final capsule = _readerCapsuleKey.currentContext?.findRenderObject();
    final hasCapsule =
        capsule is RenderBox && capsule.hasSize && capsule.size.height > 0;
    final controls = (hasCapsule ? _bottomControlsKey : _classicControlsKey)
        .currentContext
        ?.findRenderObject();
    final clearance =
        classic && _controlsVisible && controls is RenderBox && controls.hasSize
        ? math
              .min(
                controls.size.height + 12,
                math.max(12, MediaQuery.sizeOf(context).height - 160),
              )
              .toDouble()
        : 12.0;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    final notice = messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
        // Keep the notice centered even when it overlaps the listen button.
        margin: EdgeInsets.fromLTRB(16, 0, 16, clearance),
      ),
    );
    _readerNotice = notice;
    _readerNoticeClassic = AppUiScope.isClassic(context);
    unawaited(
      notice.closed.then((_) {
        if (identical(_readerNotice, notice)) {
          _readerNotice = null;
          _readerNoticeClassic = null;
        }
      }),
    );
  }

  // Clear only this reader's short notice; actionable AI snackbars are owned
  // by their original flow and remain available.
  void _dismissReaderNotice() {
    _readerNotice?.close();
    _readerNotice = null;
    _readerToastTimer?.cancel();
    _readerToastTimer = null;
    final hadToast = !_readerToastImmediateDismiss;
    _readerToastImmediateDismiss = true;
    _readerToastMessage = null;
    _readerNoticeClassic = null;
    if (hadToast && mounted) {
      // didChangeDependencies is also a caller. Its own rebuild already
      // schedules this element; setState here only marks the changed overlay.
      _setState(() {});
    }
  }

  void _changeBrightness(double value, {bool followSystem = false}) {
    _preferencesDirty = true;
    final generation = ++_brightnessGeneration;
    _setState(
      () => _preferences = _preferences.copyWith(
        brightness: value,
        followSystemBrightness: followSystem,
      ),
    );
    unawaited(
      _device.setBrightness(followSystem: followSystem, brightness: value).then(
        (applied) {
          if (!applied && mounted && generation == _brightnessGeneration) {
            _showMessage('暂时无法调整亮度，请重新进入阅读界面');
          }
        },
      ),
    );
  }

  void _toggleControls() {
    _stopAutoTurn();
    if (!_controlsVisible) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
    }
    _setControlsVisible(!_controlsVisible);
    if (_controlsVisible) _loadReaderMenuData();
  }

  void _setControlsVisible(bool visible) {
    if (visible != _controlsVisible) _dismissReaderNotice();
    if (!visible) {
      _cancelVideoOpen();
      _finishChapterPreview();
    }
    _setState(() => _controlsVisibility.value = visible);
    if (_reduceReaderMotion || _effectivePreset.isEink) {
      _chrome.value = visible ? 1 : 0;
    } else if (visible) {
      unawaited(_chrome.forward());
    } else {
      unawaited(_chrome.reverse());
    }
    _syncVolumeKeyEnabled();
  }

  /// 点击区域九宫格分发：按点按位置取九宫格动作执行。
  void _handleTapZone(Offset position, BoxConstraints constraints) {
    final action = readerTapZoneActionAt(
      zones: _preferences.tapZones,
      dx: position.dx,
      dy: position.dy,
      width: constraints.maxWidth,
      height: constraints.maxHeight,
    );
    switch (action) {
      case ReaderTapZoneAction.none:
        break;
      case ReaderTapZoneAction.menu:
        _toggleControls();
      case ReaderTapZoneAction.prevPage:
        _takeOverListening();
        unawaited(_turnPage(-1));
      case ReaderTapZoneAction.nextPage:
        _takeOverListening();
        unawaited(_turnPage(1));
      case ReaderTapZoneAction.prevChapter:
        unawaited(_prev());
      case ReaderTapZoneAction.nextChapter:
        unawaited(_next());
      case ReaderTapZoneAction.toc:
        unawaited(_showDirectory());
    }
  }

  void _previewPreferences(ReaderPreferences preferences) {
    if (!preferences.showVideoButton ||
        preferences.videoChapterSync != _preferences.videoChapterSync) {
      _cancelVideoOpen();
    }
    if (!_settingsPreviewActive) {
      _captureScrollProgress(updateTextOffset: true);
    } else if (_settingsPreviewSourceOffset case final source?) {
      _textOffset =
          _chapterLayout?.displayOffsetForSource(source) ?? _textOffset;
    }
    _preferencesDirty = true;
    final fontChanged = preferences.fontPath != _preferences.fontPath;
    final intervalChanged =
        preferences.einkRefreshInterval != _preferences.einkRefreshInterval;
    final joinChanged =
        preferences.scrollChapterMode != _preferences.scrollChapterMode;
    _setState(() {
      if (joinChanged) _chapterLayout = null;
      _preferences = preferences.normalized();
      // 刷新间隔改变时清零计数，避免沿用旧阈值导致久不刷新或立刻刷新。
      if (intervalChanged) _einkPageCounter = 0;
    });
    _syncDesktopShell();
    _syncSystemBars();
    _syncVolumeKeyEnabled();
    unawaited(_device.keepScreenOn(_preferences.keepScreenOn));
    if (fontChanged) unawaited(_loadFont(preferences.fontPath));
    if (_controlsVisible) unawaited(_loadVideoMatch());
  }

  Future<void> _showTextReplacement() async {
    _readerPanelOpen = false;
    _syncDesktopShell();
    _syncSystemBars();
    await Navigator.push<void>(
      context,
      MaterialPageRoute(
        builder: (_) => TextReplacementPage(store: _replacementStore),
      ),
    );
  }

  Future<void> _showAppearanceSettings({
    ReaderSettingsSection section = ReaderSettingsSection.all,
  }) async {
    _stopAutoTurn();
    _readerPanelOpen = true;
    final eink = einkModeNotifier.value;
    final oled = oledActive(systemBrightness: _systemAppearanceBrightness);
    var sheetPreferences = eink || oled ? _preferences : _displayPreferences;
    // The reader's own overlays retain its brightness and system-bar policy.
    // Navigation to a different page still releases that ownership.
    try {
      await showReaderSettingsSheet(
        context: context,
        initialValue: sheetPreferences,
        onChanged: (next) {
          final paperChanged =
              next.themePreset != sheetPreferences.themePreset ||
              next.customBackgroundColor !=
                  sheetPreferences.customBackgroundColor;
          sheetPreferences = next;
          // 合并排版设置时保留保存的纸色。选择普通夜间背景也保留日间纸色。
          final keepPaper =
              !paperChanged ||
              (next.themePreset.isDark &&
                  next.customBackgroundColor == null &&
                  !_preferences.themePreset.isDark);
          _previewPreferences(
            keepPaper
                ? next.copyWith(
                    themePreset: _preferences.themePreset,
                    customBackgroundColor: _preferences.customBackgroundColor,
                    clearCustomBackground:
                        _preferences.customBackgroundColor == null,
                  )
                : next,
          );
          if (paperChanged && next.themePreset.isDark != _nightAppearance) {
            unawaited(_setReaderNightTheme(next.themePreset.isDark));
          }
        },
        onPickFont: _pickFont,
        deviceAvailable: _deviceAvailable,
        systemBrightness: _deviceStatus.systemBrightness,
        onBrightness: _changeBrightness,
        onBrightnessEnd: () => unawaited(_savePreferences()),
        onFollowSystem: _followSystemBrightness,
        autoTurnActive: _autoTurnTimer != null,
        onAutoTurn: _toggleAutoTurn,
        einkOverride: eink,
        oledOverride: oled,
        onTextReplacement: _showTextReplacement,
        onListeningSource: () => unawaited(_openListening()),
        initialSection: section,
        onPreviewChanged: _setSettingsPreview,
        onMarks: AppUiScope.isClassic(context)
            ? null
            : () => unawaited(_showBookmarks()),
      );
    } finally {
      if (mounted) {
        _setSettingsPreview(false);
        // didChangeDependencies releases panel ownership after reverse motion.
        _maybeEinkRefresh();
        await _savePreferences();
      }
    }
  }

  void _setSettingsPreview(bool active) {
    if (!mounted || _settingsPreviewActive == active) return;
    final revision = ++_settingsPreviewRevision;
    if (active) {
      _saveTimer?.cancel();
      _captureScrollProgress(updateTextOffset: true);
      _setState(() {
        _settingsPreviewSourceOffset =
            _chapterLayout?.sourceOffsetForDisplay(_textOffset) ?? _textOffset;
        _settingsPreviewActive = true;
      });
      return;
    }
    _setState(() => _settingsPreviewActive = false);
    final generation = _loadGeneration;
    // Keep the fixed anchor until the last pending preview has laid out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          revision != _settingsPreviewRevision ||
          generation != _loadGeneration) {
        return;
      }
      _settingsPreviewSourceOffset = null;
      _captureScrollProgress(updateTextOffset: true);
      unawaited(_persistProgress());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// 跟随系统：在跟随与手动之间切换，亮度取当前系统值或用户值。
  void _followSystemBrightness() {
    _changeBrightness(
      _preferences.followSystemBrightness
          ? _deviceStatus.systemBrightness ?? _preferences.brightness
          : _preferences.brightness,
      followSystem: !_preferences.followSystemBrightness,
    );
    unawaited(_savePreferences());
  }

  void _toggleNightTheme() {
    // 全局墨水屏覆盖显示，点夜间不会有任何可见变化，先提示而非静默无响应。
    if (einkModeNotifier.value) {
      _showMessage('全局墨水屏已开启，先在 设置 → 外观 换成其它主题');
      return;
    }
    unawaited(_setReaderNightTheme(!_nightAppearance));
  }

  Future<void> _setReaderNightTheme(bool night) async {
    final mode = night ? ThemeMode.dark : ThemeMode.light;
    applyAppAppearance(mode, eink: false);
    if (!await saveAppAppearance(mode, eink: false) && mounted) {
      _showMessage('外观已更新，但未能保存');
    }
  }

  Future<void> _showDirectory() async {
    if (AppUiScope.isClassic(context)) return _showClassicBookPanel();
    _readerPanelOpen = true;
    _setControlsVisible(false);
    Set<String> cachedIds = {};
    try {
      cachedIds = await _diskCache.cachedChapterIds(widget.bookId);
    } catch (_) {}
    var aiStatuses = const <AiChapterCheckStatus>[];
    try {
      final controller = AiReadingController.instance;
      if (controller.isReady) {
        aiStatuses = await controller.chapterStatuses(widget.bookId);
      }
    } catch (_) {
      // AI storage may still be opening (or unavailable in a test); the
      // directory is still usable and live statuses keep updating.
    }
    if (!mounted) return;
    final preset = _effectivePreset;
    final selected = await showModalBottomSheet<int>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      // 与 ReaderSettingsSheetFrame 的顶部圆角一致，只用于裁掉越界内容。
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => ReaderDirectorySheet(
        chapters: widget.chapters,
        currentIndex: _index,
        cachedIds: cachedIds,
        bookId: widget.bookId,
        aiStatuses: aiStatuses,
        aiController: AiReadingController.instance,
        preset: preset,
      ),
    );
    // 墨水屏：目录关闭后刷一次（选了章节时切章本身也会刷一次，不叠加也无妨）。
    _maybeEinkRefresh();
    if (selected != null && mounted) await _jumpToChapter(selected);
  }

  Future<void> _showCache() {
    _readerPanelOpen = true;
    _setControlsVisible(false);
    final preset = _effectivePreset;
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      clipBehavior: Clip.antiAlias,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (context) => ChapterCacheSheet(
        book: _cachedBook,
        currentIndex: _index,
        cache: _diskCache,
        loader: _fetchChapter,
        onContentAvailable: _onChapterContentAvailable,
        shell: ChapterCacheShell.reader,
        readerPreset: preset,
      ),
    );
  }
}
