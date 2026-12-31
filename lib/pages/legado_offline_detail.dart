part of 'legado_book_pages.dart';

/// A saved directory only contains reader IDs. Browsing it must not resume
/// another reader, change progress, or contact a deleted/disabled source.
class LegadoOfflineDetailPage extends StatefulWidget {
  const LegadoOfflineDetailPage({
    super.key,
    required this.item,
    required this.book,
    required this.chapters,
    required this.reason,
    this.cached,
    this.currentIndex,
  });

  final MediaItem item;
  final LegadoBookItem? book;
  final List<Chapter> chapters;
  final String reason;
  final Set<String>? cached;
  final int? currentIndex;

  @override
  State<LegadoOfflineDetailPage> createState() =>
      _LegadoOfflineDetailPageState();
}

class _LegadoOfflineDetailPageState extends State<LegadoOfflineDetailPage> {
  bool _expanded = true;

  Widget _intro(BuildContext context) {
    final palette = HomePalette.of(context);
    final book = widget.book;
    final item = widget.item;
    final chapters = widget.chapters;
    final current = widget.currentIndex;
    final cached = widget.cached;
    final display = item.copyWith(
      author: item.author.trim().isEmpty ? book?.author : null,
      cover: item.cover.trim().isEmpty ? book?.coverUrl : null,
    );
    final intro = item.intro.trim().isNotEmpty
        ? item.intro.trim()
        : book?.intro.trim() ?? '';
    return ListView(
      key: PageStorageKey('legado-offline-${item.id}'),
      padding: const EdgeInsets.only(top: 8, bottom: 32),
      children: [
        _LegadoDetailHeader(
          item: display,
          book: book,
          sourceName: book?.sourceName ?? item.badge,
          cover: ShelfCoverImage(
            item: display,
            cacheOnly: true,
            width: 92,
            height: 128,
            radius: 10,
          ),
          extra: [
            if (chapters.isNotEmpty)
              Text(
                cached == null
                    ? '缓存状态暂不可用'
                    : '已缓存 ${cached.length} / ${chapters.length} 章',
                style: TextStyle(
                  color: palette.accentText,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: homeGutter,
            vertical: 16,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.cloud_off_outlined, color: palette.muted, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${widget.reason}。仅显示本机保存的信息，暂时无法查看书评。',
                  style: TextStyle(
                    color: palette.muted,
                    fontSize: 13,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (chapters.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 16),
            child: _LegadoDirectoryCard(
              title: '目录 · 共 ${chapters.length} 章',
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(current == null ? '首章 · ' : '读到 · '),
                      Expanded(
                        child: Text(
                          chapters[current ?? 0].title,
                          style: current == null
                              ? null
                              : TextStyle(color: palette.accentText),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  if ((current ?? 0) < chapters.length - 1)
                    Text(
                      '末章 · ${chapters.last.title}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                ],
              ),
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(homeGutter, 0, homeGutter, 16),
            child: Text('暂无离线目录', style: TextStyle(color: palette.muted)),
          ),
        DetailDescription(
          text: intro,
          showHeader: false,
          expanded: _expanded,
          onExpandedChanged: (value) => setState(() => _expanded = value),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final hasDirectory = widget.chapters.isNotEmpty;
    return DefaultTabController(
      length: hasDirectory ? 2 : 1,
      child: Scaffold(
        backgroundColor: palette.canvas,
        appBar: AppBar(
          foregroundColor: palette.ink,
          backgroundColor: palette.canvas,
          title: const Text('离线详情'),
          bottom: hasDirectory
              ? const TabBar(
                  tabs: [
                    Tab(text: '简介'),
                    Tab(text: '目录'),
                  ],
                )
              : null,
        ),
        body: ThemeBackdrop(
          child: ThemeContainerSurface(
            slot: 'detail',
            surfaceColor: palette.canvas,
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: hasDirectory
                      ? TabBarView(
                          children: [
                            Builder(builder: _intro),
                            LegadoBookDirectory.offline(
                              bookId: widget.item.id,
                              chapters: widget.chapters,
                              currentIndex: widget.currentIndex,
                              cachedIds: widget.cached,
                            ),
                          ],
                        )
                      : Builder(builder: _intro),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
