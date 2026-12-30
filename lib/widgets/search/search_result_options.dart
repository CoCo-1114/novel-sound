import 'package:material_ui/material_ui.dart';

enum SearchMatch {
  any('不限匹配'),
  exact('精确书名'),
  author('按作者搜索');

  const SearchMatch(this.label);
  final String label;
}

enum SearchOrder {
  defaultOrder('默认排序'),
  title('按书名排序'),
  score('评分从高到低');

  const SearchOrder(this.label);
  final String label;
}

class SearchResultOptions extends StatelessWidget {
  const SearchResultOptions({
    super.key,
    required this.match,
    required this.order,
    required this.onChanged,
    this.withScore = false,
  });
  final SearchMatch match;
  final SearchOrder order;
  final bool withScore;
  final void Function(SearchMatch match, SearchOrder order) onChanged;

  @override
  Widget build(BuildContext context) => PopupMenuButton<Object>(
    key: const Key('search-result-options'),
    tooltip: '匹配与排序',
    icon: Icon(match != SearchMatch.any ? Icons.manage_search : Icons.sort),
    onSelected: (value) => onChanged(
      value is SearchMatch ? value : match,
      value is SearchOrder ? value : order,
    ),
    itemBuilder: (_) => [
      for (final mode in SearchMatch.values)
        CheckedPopupMenuItem(
          value: mode,
          checked: match == mode,
          child: Text(mode.label),
        ),
      const PopupMenuDivider(),
      for (final option in SearchOrder.values)
        if (withScore || option != SearchOrder.score)
          CheckedPopupMenuItem(
            value: option,
            checked: order == option,
            child: Text(option.label),
          ),
    ],
  );
}
