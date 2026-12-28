import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../models/media_item.dart';
import '../services/drama_feature_preferences.dart';
import '../services/home_continue_preferences.dart';
import '../services/library_store.dart';
import '../services/shell_layout.dart';
import '../widgets/desktop_app_frame.dart';
import '../widgets/home/home_reading_row.dart';
import '../widgets/windows_hongguo_home.dart';
import 'cached_book_reader.dart';
import 'category_page.dart';
import 'home_provider.dart';
import 'detail_page.dart';
import 'plugin_source_pages.dart';
import 'rank_page.dart';
import 'search_page.dart';

class WindowsImmersivePage extends ConsumerStatefulWidget {
  const WindowsImmersivePage({super.key});

  @override
  ConsumerState<WindowsImmersivePage> createState() =>
      _WindowsImmersivePageState();
}

class _WindowsImmersivePageState extends ConsumerState<WindowsImmersivePage> {
  @override
  void initState() {
    super.initState();
    unawaited(HomeContinuePreferences.instance.load());
  }

  Future<void> _resume(MediaItem item) async {
    if (await openRecentBook(context, item) || !mounted) return;
    await openBookDetail(context, item, resume: true);
  }

  void _push(Widget page) {
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));
  }

  @override
  Widget build(BuildContext context) {
    final store = LibraryStore.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([
        ShellLayoutStore.instance,
        DramaFeaturePreferences.visibility,
        HomeContinuePreferences.instance.dismissedId,
        if (store.isInitialized) store.historyListenable,
      ]),
      builder: (context, _) {
        final layout = ShellLayoutStore.instance.value;
        final tabs = layout.visibleIds(DramaFeaturePreferences.visible);
        final drama = tabs.contains(ShellTab.drama.id);
        final home = tabs.contains(ShellTab.home.id);
        final categories = [
          SearchCategory.book,
          SearchCategory.audio,
          if (drama) ...[SearchCategory.video, SearchCategory.manju],
          SearchCategory.manga,
        ];
        final history = store.isInitialized
            ? store.historySnapshot()
            : const <Map<String, dynamic>>[];
        final reading = latestReadingNow();
        final video = drama
            ? history
                  .where((e) => isVideoKind(e['kind'].toString()))
                  .firstOrNull
            : null;
        final recent = <(String, MediaItem)>[
          if (layout.continueReading &&
              reading != null &&
              !HomeContinuePreferences.instance.isDismissed(reading.item))
            (reading.verb, reading.item),
          if (layout.continueReading && video != null)
            ('继续观看', ReadingNow.fromHistory(video).item),
        ];
        return WindowsHongguoHome(
          key: ValueKey(drama),
          showDrama: drama,
          history: history,
          channels: [for (final c in categories) c.title],
          onChannel: (i) {
            final category = categories[i];
            if (category == SearchCategory.video) {
              desktopTab.value = ShellTab.drama.id;
            } else if (home && usingDefaultBookSource) {
              final index = HomeNotifier.tabs.indexOf(category.title);
              ref.read(homeProvider.notifier).selectTab(index);
              desktopTab.value = ShellTab.home.id;
            } else if (!usingDefaultBookSource) {
              unawaited(openBookSourceSearch(context));
            } else {
              _push(SearchPage(initialCategory: category));
            }
          },
          onSearch: () => openBookSourceSearch(context),
          onRank: () => _push(const RankPage()),
          onCategory: () => _push(const CategoryPage()),
          onOpen: (item) => openBookDetail(context, item),
          browseLabel: home ? '浏览综合首页' : '打开书架',
          onBrowseAll: () =>
              desktopTab.value = home ? ShellTab.home.id : ShellTab.shelf.id,
          recent: recent,
          onResume: _resume,
        );
      },
    );
  }
}
