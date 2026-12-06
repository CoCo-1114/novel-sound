import '../services/desktop_platform.dart';
import '../services/audio_floating_routes.dart';
import '../widgets/desktop_chapter_sidebar.dart';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/chapter_media.dart';
import '../models/comic_reading_mode.dart';
import '../models/media_item.dart';
import '../services/api_client.dart';
import '../services/backend_transport.dart';
import '../services/comic_page_layout.dart';
import '../services/fair_memory.dart';
import '../services/library_store.dart';
import '../services/chapter_cache_store.dart';
import '../services/media_history_store.dart';
import '../services/reader_device.dart';
import '../services/reader_history.dart';
import '../services/shelf_store.dart';
import '../services/shelf_toggle.dart';
import '../services/user_facing_error.dart';
import '../widgets/comic/comic_chapter_bar.dart';
import '../widgets/comic/comic_chrome_button.dart';
import '../widgets/comic/comic_directory_sheet.dart';
import '../widgets/comic/comic_reader_toolbar.dart';
import '../widgets/comic/comic_reader_viewport.dart';
import '../widgets/home/home_back_button.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_feed_states.dart';
import '../widgets/home/home_sheet.dart';
import '../widgets/reader/reader_cutout_insets.dart';

// 漫画图的默认提供方放在 ComicImageTile 里（墨水屏包装也在那），这里转出
// 给既有调用方 / 测试继续从本页面导入。
export '../widgets/comic/comic_image_tile.dart' show defaultComicImageProvider;

part 'comic/comic_reader_build.dart';
part 'comic/comic_reader_session.dart';

typedef ComicChapterLoader = Future<List<ComicImage>> Function(Chapter chapter);
typedef ComicImageProviderFactory =
    ImageProvider<Object> Function(ComicImage image);
typedef _ComicChapterSpan = ({int chapter, int start, int length});

class ComicReaderPage extends StatefulWidget {
  final String bookId;
  final String title;
  final String cover;
  final List<Chapter> chapters;
  final int startIndex;
  final ReaderStore? readerStore;
  final ApiClient? comicApi;
  final ComicChapterLoader? chapterLoader;
  final ComicImageProviderFactory? imageProviderFactory;

  /// 目录缓存，供「最近阅读/书架」下次直接续读漫画用。
  ///
  /// 漫画没有正文缓存（图片带 per-launch 能力值，不能落盘），所以这里只存
  /// 目录本身；空表示用默认的 ChapterCacheStore。
  final ChapterCache? cache;

  /// 加入书架时用的条目（issue #103）。详情页传入原 `MediaItem`，书架卡片因此
  /// 保留作者/徽标；其他入口省略，按 [bookId]/[title]/[cover] 兜底成漫画条目。
  final MediaItem? shelfItem;

  const ComicReaderPage({
    super.key,
    required this.bookId,
    required this.title,
    this.cover = '',
    required this.chapters,
    required this.startIndex,
    this.readerStore,
    this.comicApi,
    this.chapterLoader,
    this.imageProviderFactory,
    this.cache,
    this.shelfItem,
  });

  @override
  State<ComicReaderPage> createState() => _ComicReaderPageState();
}

class _ComicReaderPageState extends State<ComicReaderPage>
    with WidgetsBindingObserver {
  static const _showStatusBarKey = 'comic_reader_show_system_status_bar';
  static const _defaultReadingModeKey = 'comic_reader_default_reading_mode';

  final _device = ReaderDevice();
  final _scroll = ScrollController(keepScrollOffset: false);
  // 翻页模式专用；条漫模式不用控制器，位置由 _scroll 负责。
  PageController? _pageController;
  late final ReaderStore _readerStore = scopedHistoryStore(
    widget.readerStore ?? LibraryStore.instance,
    'manga',
  );
  late final _history = ReaderHistory(_readerStore);

  /// 漫画阅读器自己的书架条目（issue #103）：详情页传了原 item 就用它，否则按
  /// 本页已有的书籍字段兜底。书架 key 是 `kind:id`，漫画固定 'manga'。
  MediaItem get _shelfEntry =>
      widget.shelfItem ??
      MediaItem(
        id: widget.bookId,
        title: widget.title,
        cover: widget.cover,
        author: '',
        badge: '',
        ep: '',
        kind: 'manga',
      );
  late int _chapterIndex;
  final List<_ComicChapterSpan> _spans = [];
  List<ComicImage> _images = const [];
  List<double> _ratios = const [];
  final Set<int> _readyImages = {};
  ComicPageLayout? _layout;
  ComicPageLayout? _previousLayout;
  double _layoutWidth = 0;
  int _layoutRevision = 0;
  int _builtLayoutRevision = -1;
  double? _restoreAnchor;
  ({double from, double to})? _zoomAnchor;
  int _restoreTicket = 0;
  int _loadGeneration = 0;

  /// In-flight comic image request; cancelled when a newer chapter load wins or
  /// the page is disposed.
  BackendRequest? _imageRequest;
  BackendRequest? _nextImageRequest;
  String? _nextChapterError;
  int _visiblePage = 0;
  double _lastPosition = 0;
  bool _restoring = true;
  bool _loading = true;
  bool _menusVisible = false;
  ComicReadingMode _comicMode = ComicReadingMode.inherit;
  ComicReadingMode _defaultMode = ComicReadingMode.strip;
  int _readingModeRevision = 0;
  bool _progressReady = false;
  bool _appActive = true;
  bool? _routeCurrent;
  bool _readerPanelOpen = false;
  bool? _showSystemStatusBar;
  bool _sessionActive = false;
  bool _desktopSidebarOpen = true;
  DateTime _readStart = DateTime.now();
  Timer? _saveTimer;
  // 小米公平运行内存 KILL 广播的刷盘注销函数，见 reader_page.dart。
  VoidCallback? _unregisterFairMemoryFlush;
  String? _error;

  Chapter get _chapter => widget.chapters[_chapterIndex];
  String get _comicModeKey => 'comic_reader_mode.${widget.bookId}';
  ComicReadingMode get _readingMode =>
      _comicMode == ComicReadingMode.inherit ? _defaultMode : _comicMode;
  bool get _pagedMode => _readingMode.isPaged;

  bool get _hasSystemStatusBarSetting =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  /// part 里的扩展不是 [State] 子类，不能直接调受保护的 `setState`，
  /// 统一转一层（与 reader_page 的 `_setState` 相同）。
  void _setState(VoidCallback fn) => setState(fn);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AudioFloatingRouteScope.configure(context, hidden: true);
    if (!_hasSystemStatusBarSetting) return;
    final current = ModalRoute.isCurrentOf(context) ?? true;
    if (_routeCurrent != current) {
      _routeCurrent = current;
      if (current) _readerPanelOpen = false;
      _syncSystemBars();
    }
  }

  void _syncSystemBars() {
    final showStatusBar = _showSystemStatusBar;
    if (showStatusBar == null || widget.chapters.isEmpty) return;
    unawaited(
      _device.setImmersive(
        _appActive && (_routeCurrent == true || _readerPanelOpen),
        showStatusBar: showStatusBar,
        showNavigationBar: showStatusBar,
      ),
    );
  }

  Future<void> _loadStatusBarPreference() async {
    var show = true;
    try {
      final preferences = await SharedPreferences.getInstance();
      show = preferences.get(_showStatusBarKey) != false;
    } catch (_) {
      // Keep the status bar visible if preferences are unavailable.
    }
    if (!mounted) return;
    setState(() => _showSystemStatusBar = show);
    _syncSystemBars();
  }

  Future<void> _saveStatusBarPreference(bool show) async {
    try {
      final preferences = await SharedPreferences.getInstance();
      if (await preferences.setBool(_showStatusBarKey, show)) return;
    } catch (_) {
      // The system bar still follows the switch for this reading session.
    }
    if (mounted) {
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(const SnackBar(content: Text('设置保存失败，请重试')));
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // 小米公平运行内存：KILL 广播到达时刷一次漫画进度，避免被杀丢进度。
    _unregisterFairMemoryFlush = FairMemoryService.instance
        .registerFlushHandler(_saveProgress);
    _appActive =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (_hasSystemStatusBarSetting && widget.chapters.isNotEmpty) {
      unawaited(_loadStatusBarPreference());
    }
    _chapterIndex = widget.chapters.isEmpty
        ? 0
        : widget.startIndex.clamp(0, widget.chapters.length - 1);
    _scroll.addListener(_onScroll);
    if (widget.chapters.isEmpty) {
      _loading = false;
      _error = '暂无可阅读章节';
    } else {
      unawaited(_rememberCatalogue());
      unawaited(_loadReadingPreferences());
      unawaited(_loadChapter());
    }
  }

  Future<void> _loadReadingPreferences() async {
    final revision = _readingModeRevision;
    try {
      final preferences = await SharedPreferences.getInstance();
      if (!mounted || revision != _readingModeRevision) return;
      final savedDefault = ComicReadingMode.parse(
        preferences.get(_defaultReadingModeKey),
      );
      _applyReadingModes(
        ComicReadingMode.parse(preferences.get(_comicModeKey)) ??
            ComicReadingMode.inherit,
        savedDefault == null || savedDefault == ComicReadingMode.inherit
            ? ComicReadingMode.strip
            : savedDefault,
      );
    } catch (_) {
      // The reader can open with its built-in mode when storage is unavailable.
    }
  }

  @override
  void dispose() {
    _imageRequest?.cancel();
    _nextImageRequest?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    if (_hasSystemStatusBarSetting) unawaited(_device.close());
    _unregisterFairMemoryFlush?.call();
    _unregisterFairMemoryFlush = null;
    _saveTimer?.cancel();
    _settleReadTime();
    _sessionActive = false;
    unawaited(_saveProgress());
    _scroll.dispose();
    _pageController?.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (!active && _appActive) {
      _settleReadTime();
      _sessionActive = false;
      _appActive = false;
      _syncSystemBars();
      unawaited(_saveProgress());
    } else if (active && !_appActive) {
      _appActive = true;
      _syncSystemBars();
      _startReadTime();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_hasSystemStatusBarSetting) {
      return MediaQuery(
        data: readerMediaQueryWithCutoutInsets(MediaQuery.of(context)),
        child: Builder(builder: _buildSurface),
      );
    }
    if (!isWindowsDesktop) return _buildSurface(context);
    final palette = HomePalette.of(context);
    return ValueListenableBuilder<bool>(
      valueListenable: DesktopPlatform.fullscreen,
      builder: (context, fullscreen, _) => LayoutBuilder(
        builder: (context, bounds) {
          final showSidebar =
              bounds.maxWidth >= 1000 && _desktopSidebarOpen && !fullscreen;
          return ColoredBox(
            color: palette.canvas,
            child: Row(
              children: [
                if (showSidebar)
                  DesktopChapterSidebar(
                    chapters: widget.chapters,
                    currentIndex: _chapterIndex,
                    onCollapse: () =>
                        setState(() => _desktopSidebarOpen = false),
                    onSelected: (index) => _changeChapter(index),
                  ),
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 1000),
                          child: _buildSurface(context),
                        ),
                      ),
                      if (bounds.maxWidth >= 1000 &&
                          !_desktopSidebarOpen &&
                          !fullscreen)
                        Positioned(
                          top: 12,
                          left: 12,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: palette.surface.withValues(alpha: 0.94),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: palette.line),
                            ),
                            child: IconButton(
                              key: const Key('comic-desktop-sidebar-toggle'),
                              tooltip: '展开目录',
                              visualDensity: VisualDensity.compact,
                              constraints: const BoxConstraints.tightFor(
                                width: 34,
                                height: 32,
                              ),
                              padding: EdgeInsets.zero,
                              onPressed: () =>
                                  setState(() => _desktopSidebarOpen = true),
                              icon: Icon(
                                LucideIcons.panel_left_open,
                                size: 16,
                                color: palette.ink,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
