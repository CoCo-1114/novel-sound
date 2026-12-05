part of '../comic_reader_page.dart';

/// 漫画阅读器的 scaffold / 顶栏 / 底栏与空错态。
///
/// 顶栏与底栏的按钮本身在 `widgets/comic/`，这里只负责把状态接上。
extension _ComicReaderBuild on _ComicReaderPageState {
  Widget _buildSurface(BuildContext context) {
    final empty = widget.chapters.isEmpty;
    final palette = HomePalette.of(context);
    final showMenus = _menusVisible || _error != null;
    final overlayStyle = palette.dark && !palette.eink
        ? SystemUiOverlayStyle.light
        : SystemUiOverlayStyle.dark;
    final padding = MediaQuery.paddingOf(context);
    // 全屏时正文铺到屏幕边缘，菜单仍使用安全区。
    final readerPadding = _showSystemStatusBar == false
        ? EdgeInsets.zero
        : padding;
    final scaffold = Scaffold(
      backgroundColor: palette.canvas,
      // 菜单覆盖正文，显隐时保留同一个阅读视口和滚动位置。
      extendBody: _error == null,
      extendBodyBehindAppBar: _error == null,
      appBar: showMenus
          ? AppBar(
              backgroundColor: palette.canvas,
              foregroundColor: palette.ink,
              elevation: 0,
              scrolledUnderElevation: 0,
              surfaceTintColor: Colors.transparent,
              leading: const HomeBackButton(),
              title: Text(
                empty ? widget.title : _chapter.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: palette.ink),
              ),
              actions: empty
                  ? null
                  : [
                      ComicReaderToolbar(
                        pagedMode: _pagedMode,
                        enabled: !_loading,
                        onTogglePagedMode: _togglePagedMode,
                        onReload: _reloadChapter,
                        onDirectory: _showDirectory,
                        onSettings: _showSystemStatusBar != null
                            ? _showSettings
                            : null,
                        shelfAction: ValueListenableBuilder<int>(
                          valueListenable: ShelfStore.instance.listenable,
                          builder: (context, _, _) {
                            final inShelfNow = inShelf(_shelfEntry);
                            return ComicChromeButton(
                              key: const Key('comic_reader_shelf_button'),
                              tooltip: inShelfNow ? '已在书架' : '加入书架',
                              icon: inShelfNow
                                  ? LucideIcons.bookmark_check
                                  : LucideIcons.bookmark_plus,
                              onPressed: () =>
                                  unawaited(toggleShelf(context, _shelfEntry)),
                            );
                          },
                        ),
                      ),
                    ],
            )
          : null,
      bottomNavigationBar: !showMenus || empty
          ? null
          : ComicChapterBar(
              chapterIndex: _chapterIndex,
              chapterCount: widget.chapters.length,
              visiblePage: _visiblePage,
              pageCount: _images.length,
              onPrevious: _chapterIndex == 0
                  ? null
                  : () => _changeChapter(_chapterIndex - 1),
              onNext: _chapterIndex + 1 >= widget.chapters.length
                  ? null
                  : () => _changeChapter(_chapterIndex + 1),
            ),
      body: Padding(
        padding: _error == null
            ? readerPadding
            : EdgeInsets.only(left: padding.left, right: padding.right),
        child: _buildReaderArea(palette, empty),
      ),
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlayStyle.copyWith(
        statusBarColor: palette.canvas,
        systemNavigationBarColor: palette.canvas,
      ),
      child: scaffold,
    );
  }

  void _toggleMenus() => _setState(() => _menusVisible = !_menusVisible);

  void _showSettings() {
    _readerPanelOpen = true;
    unawaited(
      showHomeSheet<void>(
        context: context,
        title: '阅读设置',
        children: [
          StatefulBuilder(
            builder: (context, setSheetState) => SwitchListTile(
              title: const Text('系统状态栏'),
              subtitle: const Text('关闭后同时隐藏底部导航栏'),
              value: _showSystemStatusBar!,
              onChanged: (show) {
                _setState(() => _showSystemStatusBar = show);
                setSheetState(() {});
                _syncSystemBars();
                unawaited(_saveStatusBarPreference(show));
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReaderArea(HomePalette palette, bool empty) {
    if (_error != null) return _errorView(canRetry: !empty);
    return LayoutBuilder(
      builder: (context, constraints) {
        final center = Rect.fromCenter(
          center: constraints.biggest.center(Offset.zero),
          width: constraints.maxWidth / 3,
          height: constraints.maxHeight / 3,
        );
        bool handleMenuTap(Offset globalPosition) {
          final box = context.findRenderObject()! as RenderBox;
          if (!center.contains(box.globalToLocal(globalPosition))) return false;
          _toggleMenus();
          return true;
        }

        return Semantics(
          customSemanticsActions: {
            CustomSemanticsAction(label: _menusVisible ? '隐藏阅读菜单' : '显示阅读菜单'):
                _toggleMenus,
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) => handleMenuTap(details.globalPosition),
            child: _buildBody(palette, handleMenuTap),
          ),
        );
      },
    );
  }

  Widget _buildBody(HomePalette palette, bool Function(Offset) handleMenuTap) {
    if (_loading) {
      return Center(child: CircularProgressIndicator(color: palette.ink));
    }
    return ComicReaderViewport(
      images: _images,
      generation: _loadGeneration,
      pagedMode: _pagedMode,
      pageController: _pageController,
      ensurePageController: _ensurePageController,
      scrollController: _scroll,
      layoutFor: _layoutFor,
      takeLayoutCorrection: _takeLayoutCorrection,
      onPageChanged: _onPageChanged,
      onImageReady: _updateImageSizeForGeneration,
      onImageFailed: _imageFailedForGeneration,
      onOpenImage: _showImage,
      onMenuTap: handleMenuTap,
      providerFactory: widget.imageProviderFactory,
    );
  }

  Widget _errorView({required bool canRetry}) => HomeStateView(
    icon: canRetry ? LucideIcons.circle_alert : LucideIcons.inbox,
    title: canRetry ? '加载失败' : '暂无内容',
    message: _error,
    actionLabel: canRetry ? '重新加载本章' : null,
    actionIcon: canRetry ? LucideIcons.rotate_ccw : null,
    onAction: canRetry ? _reloadChapter : null,
    padding: const EdgeInsets.all(24),
    scrollable: true,
  );
}
