import 'package:flutter/foundation.dart';

enum SearchScopeKind { fanqie, shuqi, all, selection }

/// Search-only selection. It never changes the home page's active source.
@immutable
class SearchScope {
  const SearchScope.fanqie()
    : kind = SearchScopeKind.fanqie,
      ids = const {'fanqie'},
      label = '番茄';

  const SearchScope.shuqi()
    : kind = SearchScopeKind.shuqi,
      ids = const {'shuqi'},
      label = '书旗';

  const SearchScope.all()
    : kind = SearchScopeKind.all,
      ids = const {},
      label = '聚合搜索';

  const SearchScope.selection({required this.ids, required this.label})
    : kind = SearchScopeKind.selection;

  final SearchScopeKind kind;
  final Set<String> ids;
  final String label;

  bool includes(String id) => kind == SearchScopeKind.all || ids.contains(id);

  Map<String, Object> toJson() => {
    'kind': kind.name,
    'ids': ids.toList()..sort(),
    'label': label,
  };

  static SearchScope fromJson(Map<String, dynamic> json) {
    switch (json['kind']) {
      case 'fanqie':
        return const SearchScope.fanqie();
      case 'shuqi':
        return const SearchScope.shuqi();
      case 'all':
        return const SearchScope.all();
      case 'selection':
        // A missing or damaged ID list remains an empty selection. Never
        // reinterpret it as permission to send a query to every source.
        final raw = json['ids'];
        final ids = raw is List
            ? raw.whereType<String>().where(isSourceId).toSet()
            : <String>{};
        final label = json['label'];
        return SearchScope.selection(
          ids: Set.unmodifiable(ids),
          label: label is String && label.trim().isNotEmpty
              ? label.trim()
              : '自选来源',
        );
      default:
        throw const FormatException('搜索范围格式无效');
    }
  }

  static bool isSourceId(String id) =>
      id == 'fanqie' ||
      id == 'shuqi' ||
      id.startsWith('legado:') && id.length > 7 ||
      id.startsWith('plugin:') && id.length > 7;

  @override
  bool operator ==(Object other) =>
      other is SearchScope && kind == other.kind && setEquals(ids, other.ids);

  @override
  int get hashCode => Object.hash(kind, Object.hashAllUnordered(ids));
}

/// A catalog snapshot used by the search picker, including injectable catalogs
/// for previews and tests. IDs share the provider's namespace.
@immutable
class SearchScopeSource {
  const SearchScopeSource({
    required this.id,
    required this.name,
    this.domain = '',
    this.groups = const [],
    this.description = '',
  });

  final String id;
  final String name;
  final String domain;
  final List<String> groups;
  final String description;

  bool matches(String query) {
    final text = query.trim().toLowerCase();
    return text.isEmpty ||
        name.toLowerCase().contains(text) ||
        domain.toLowerCase().contains(text) ||
        groups.any((group) => group.toLowerCase().contains(text));
  }
}
