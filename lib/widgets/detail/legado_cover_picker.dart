import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../models/media_item.dart';
import '../../services/aggregated_novel_search.dart';
import '../../services/legado_book_service.dart';
import '../../services/legado_cover_albums.dart';
import '../../services/legado_cover_search.dart';
import '../../services/shelf_cover_store.dart';
import '../shelf/shelf_cover_image.dart';

Future<ShelfCoverDraft?> showLegadoCoverPicker(
  BuildContext context, {
  required LegadoBookItem book,
  required MediaItem item,
  LegadoCoverAlbums? albums,
  ShelfCoverStore? picker,
  AggregatedNovelSearchService? search,
}) => showModalBottomSheet<ShelfCoverDraft>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (context) => FractionallySizedBox(
    heightFactor: .83,
    child: SafeArea(
      top: false,
      child: DefaultTabController(
        length: 2,
        child: Column(
          children: [
            Row(
              children: [
                const Expanded(
                  child: TabBar(
                    tabs: [
                      Tab(text: '同书封面'),
                      Tab(text: '我的相册'),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭选图',
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            Expanded(
              child: TabBarView(
                children: [
                  _RemoteCovers(item: item, book: book, search: search),
                  _Albums(
                    item: item,
                    albums: albums ?? LegadoCoverAlbums.instance,
                    picker: picker ?? ShelfCoverStore.instance,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  ),
);

class _RemoteCovers extends StatefulWidget {
  const _RemoteCovers({required this.item, required this.book, this.search});

  final MediaItem item;
  final LegadoBookItem book;
  final AggregatedNovelSearchService? search;

  @override
  State<_RemoteCovers> createState() => _RemoteCoversState();
}

class _RemoteCoversState extends State<_RemoteCovers> {
  late final _lookup = LegadoCoverSearch(widget.book, search: widget.search);
  AggregatedNovelSearchCancellation? _request;
  String? _group;
  String? _message;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await _lookup.load();
    } catch (_) {
      _message = '读取缓存失败，可重新搜索。';
    }
    if (mounted) setState(() => _loading = false);
  }

  @override
  void dispose() {
    _request?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    final request = AggregatedNovelSearchCancellation();
    setState(() {
      _message = '正在搜索…';
      _request = request;
    });
    try {
      final failed = await _lookup.refresh(
        group: _group,
        cancellation: request,
        progress: (done, total) {
          if (mounted && !request.isCancelled) {
            setState(() => _message = '已搜索 $done / $total 个书源');
          }
        },
      );
      _message = request.isCancelled
          ? '已取消搜索'
          : failed == 0
          ? null
          : '$failed 个书源未响应，已保留可用封面。';
    } catch (_) {
      _message = '搜索失败，请重试。';
    } finally {
      if (mounted) setState(() => _request = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (!_lookup.canMatch) return const Center(child: Text('缺少书名或作者，无法确认同书。'));
    final groups = _lookup.sources.expand((s) => s.groups).toSet().toList()
      ..sort();
    final covers = _lookup.visible(_group);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Text(
            '${widget.book.name} · ${widget.book.author}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Row(
            children: [
              Expanded(
                child: DropdownButton<String>(
                  key: const Key('legado-cover-group'),
                  value: groups.contains(_group) ? _group : '',
                  isExpanded: true,
                  items: [
                    const DropdownMenuItem(value: '', child: Text('全部书源')),
                    for (final group in groups)
                      DropdownMenuItem(
                        value: group,
                        child: Text(group, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: _request != null
                      ? null
                      : (value) => setState(() {
                          _group = value == '' ? null : value;
                          _message = null;
                        }),
                ),
              ),
              const SizedBox(width: 8),
              if (_request != null)
                TextButton(
                  onPressed: _request!.cancel,
                  child: const Text('取消搜索'),
                )
              else
                TextButton.icon(
                  key: const Key('legado-cover-refresh'),
                  onPressed: _lookup.canSearch(_group) ? _refresh : null,
                  icon: const Icon(Icons.refresh),
                  label: Text(covers.isEmpty ? '搜索' : '刷新'),
                ),
            ],
          ),
        ),
        if (_message case final message?) Text(message, maxLines: 2),
        Expanded(
          child: covers.isEmpty
              ? Center(
                  child: Text(
                    _lookup.sources.isEmpty ? '暂无可搜索封面的书源' : '暂无同名同作者的封面',
                  ),
                )
              : _CoverGrid(
                  item: widget.item,
                  entries: [
                    for (final hit in covers)
                      (path: hit.url, label: hit.source),
                  ],
                  select: (index) => Navigator.pop(
                    context,
                    ShelfCoverDraft.link(covers[index].url),
                  ),
                ),
        ),
      ],
    );
  }
}

class _Albums extends StatefulWidget {
  const _Albums({
    required this.item,
    required this.albums,
    required this.picker,
  });
  final MediaItem item;
  final LegadoCoverAlbums albums;
  final ShelfCoverStore picker;

  @override
  State<_Albums> createState() => _AlbumsState();
}

class _AlbumsState extends State<_Albums> {
  String? _album;
  bool _busy = false;
  bool _loaded = false;
  String? _error;
  LegadoCoverAlbums get _store => widget.albums;

  @override
  void initState() {
    super.initState();
    unawaited(
      _run(() async {
        await _store.load();
        _loaded = true;
        _album = _store.albums.keys.firstOrNull;
      }),
    );
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (error) {
      _error = error is FormatException ? error.message : '相册操作失败，请重试';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _name({String? previous}) => _run(() async {
    var value = previous ?? '';
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(previous == null ? '新建相册' : '重命名相册'),
        content: TextFormField(
          initialValue: value,
          maxLength: 48,
          decoration: const InputDecoration(labelText: '相册名称'),
          onChanged: (text) => value = text,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (!mounted || name == null) return;
    await _store.saveAlbum(name, previous: previous);
    _album = name;
  });

  Future<void> _remove(String album, {String? image}) => _run(() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(image == null ? '删除相册「$album」及其中的图片？' : '从相册中移除此图？'),
        content: const Text('已保存的书架封面不会改变。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (!mounted || ok != true) return;
    await _store.remove(album, image: image);
    if (image == null) _album = _store.albums.keys.firstOrNull;
  });

  @override
  Widget build(BuildContext context) {
    final album = _store.albums.containsKey(_album) ? _album : null;
    final images = _store.albums[album] ?? const <String>[];
    return Column(
      children: [
        if (_busy) const LinearProgressIndicator(),
        if (_error case final error?) Text(error),
        if (_loaded)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                Expanded(
                  child: DropdownButton<String>(
                    isExpanded: true,
                    value: album,
                    hint: const Text('选择相册'),
                    items: [
                      for (final name in _store.albums.keys)
                        DropdownMenuItem(
                          value: name,
                          child: Text(name, overflow: TextOverflow.ellipsis),
                        ),
                    ],
                    onChanged: _busy
                        ? null
                        : (name) => setState(() => _album = name),
                  ),
                ),
                IconButton(
                  tooltip: '新建相册',
                  onPressed: _busy ? null : _name,
                  icon: const Icon(Icons.create_new_folder_outlined),
                ),
                if (album != null) ...[
                  IconButton(
                    tooltip: '添加图片',
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                    onPressed: _busy
                        ? null
                        : () => _run(() async {
                            final image = await widget.picker
                                .pickNormalizedCover();
                            if (image != null && mounted) {
                              await _store.add(album, image);
                            }
                          }),
                  ),
                  PopupMenuButton<String>(
                    enabled: !_busy,
                    onSelected: (action) => action == 'rename'
                        ? _name(previous: album)
                        : _remove(album),
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'rename', child: Text('重命名相册')),
                      PopupMenuItem(value: 'delete', child: Text('删除相册')),
                    ],
                  ),
                ],
              ],
            ),
          ),
        if (_loaded)
          Expanded(
            child: images.isEmpty
                ? Center(
                    child: Text(
                      album == null ? '新建相册后可收藏本地封面' : '点击「添加图片」导入封面',
                    ),
                  )
                : _CoverGrid(
                    item: widget.item,
                    entries: [
                      for (final name in images)
                        (path: _store.file(name).path, label: ''),
                    ],
                    remove: (index) => _remove(album!, image: images[index]),
                    select: (index) => _run(() async {
                      final result = await _store.select(album!, images[index]);
                      if (context.mounted) Navigator.pop(context, result);
                    }),
                  ),
          ),
      ],
    );
  }
}

class _CoverGrid extends StatelessWidget {
  const _CoverGrid({
    required this.item,
    required this.entries,
    required this.select,
    this.remove,
  });
  final MediaItem item;
  final List<({String path, String label})> entries;
  final ValueChanged<int> select;
  final ValueChanged<int>? remove;

  @override
  Widget build(BuildContext context) => GridView.builder(
    padding: const EdgeInsets.all(16),
    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: 140,
      childAspectRatio: .58,
      crossAxisSpacing: 12,
      mainAxisSpacing: 8,
    ),
    itemCount: entries.length,
    itemBuilder: (context, index) {
      final entry = entries[index];
      return Column(
        children: [
          Expanded(
            child: Semantics(
              button: true,
              label: '选择${entry.label}封面 ${index + 1}',
              child: InkWell(
                key: ValueKey('legado-cover-choice-$index'),
                onTap: () => select(index),
                child: LayoutBuilder(
                  builder: (context, box) => ShelfCoverImage(
                    item: item.copyWith(cover: entry.path),
                    editingCover: true,
                    width: box.maxWidth,
                    height: box.maxHeight,
                    radius: 8,
                  ),
                ),
              ),
            ),
          ),
          if (remove != null)
            IconButton(
              tooltip: '移除图片',
              onPressed: () => remove!(index),
              icon: const Icon(Icons.delete_outline),
            )
          else
            Text(entry.label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ],
      );
    },
  );
}
