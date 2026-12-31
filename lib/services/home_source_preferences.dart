import 'package:shared_preferences/shared_preferences.dart';

import '../models/search_scope.dart';

/// Recent home sources stay independent from search scopes and combinations.
class HomeSourcePreferences {
  static const key = 'home_source_recent_v1';

  static Future<List<String>> recent() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(key) ?? const <String>[])
        .where(SearchScope.isSourceId)
        .toSet()
        .take(12)
        .toList(growable: false);
  }

  static Future<void> remember(String id) async {
    if (!SearchScope.isSourceId(id)) {
      throw const FormatException('来源标识无效');
    }
    final previous = await recent();
    final prefs = await SharedPreferences.getInstance();
    if (!await prefs.setStringList(
      key,
      [
        id,
        ...previous.where((value) => value != id),
      ].take(12).toList(growable: false),
    )) {
      throw StateError('最近使用的书源未能保存');
    }
  }
}
