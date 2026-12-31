import 'package:material_ui/material_ui.dart';

import '../../models/media_id.dart';
import '../../models/search_scope.dart';

/// History stays compact without hiding any entry permanently. Filtering a
/// draft always shows every match, even when history was previously collapsed.
class SearchHistoryWrap extends StatefulWidget {
  const SearchHistoryWrap({
    super.key,
    required this.entries,
    required this.builder,
    this.runSpacing = 6,
    this.filtering = false,
  });
  final List<String> entries;
  final Widget Function(String) builder;
  final double runSpacing;
  final bool filtering;
  @override
  State<SearchHistoryWrap> createState() => _SearchHistoryWrapState();
}

class _SearchHistoryWrapState extends State<SearchHistoryWrap> {
  bool expanded = false;
  static const limit = 6;
  @override
  Widget build(BuildContext context) {
    final canFold = !widget.filtering && widget.entries.length > limit;
    return Wrap(
      spacing: 8,
      runSpacing: widget.runSpacing,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final q
            in canFold && !expanded
                ? widget.entries.take(limit)
                : widget.entries)
          widget.builder(q),
        if (canFold)
          IconButton(
            tooltip: expanded ? '收起搜索历史' : '展开搜索历史',
            onPressed: () => setState(() => expanded = !expanded),
            icon: Icon(expanded ? Icons.expand_less : Icons.expand_more),
          ),
      ],
    );
  }
}

/// Only explicit actions submit a draft to a different provider.
class SearchDraftActions extends StatelessWidget {
  const SearchDraftActions({
    super.key,
    required this.query,
    required this.onId,
    this.onAuthor,
    this.onAll,
    this.suggestions,
  });
  final String query;
  final ValueChanged<String> onId;
  final VoidCallback? onAuthor, onAll;
  final Widget? suggestions;

  @override
  Widget build(BuildContext context) {
    final id = fanqieWorkIdFromLink(query) ?? mediaIdFromSearch(query);
    final byId = id != null && isValidMediaId(id);
    final color = Theme.of(context).colorScheme.primary;
    Widget action(String label, IconData icon, VoidCallback tap) => ListTile(
      dense: true,
      titleTextStyle: Theme.of(context).textTheme.bodyMedium,
      minLeadingWidth: 20,
      leading: Icon(icon, size: 19, color: color),
      title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
      onTap: tap,
    );
    return Material(
      color: Colors.transparent,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (byId)
            action(
              '查看 ${SearchScope.fanqieLabel} 作品 · $id',
              Icons.open_in_new,
              () => onId(id),
            ),
          ?suggestions,
          if (!byId && onAuthor != null)
            action('搜索作者「$query」', Icons.person_outline, onAuthor!),
          if (!byId && onAll != null)
            action('在全部来源中搜索「$query」', Icons.manage_search, onAll!),
        ],
      ),
    );
  }
}
