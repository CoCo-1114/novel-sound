import 'dart:convert';

import 'package:flutter/foundation.dart';

/// A speaker (tone ID) or emotion (tag) from a Legado HTTP TTS catalog.
@immutable
class HttpTtsOption {
  const HttpTtsOption(this.id, this.name, {this.group, this.tags = const []});

  final String id;
  final String name;
  final String? group;
  final List<String> tags;

  String get label => [?group, name, ...tags].join(' · ');

  Map<String, Object> toJson({required bool speaker}) => {
    (speaker ? 'toneID' : 'emotionTag'): id,
    (speaker ? 'speakerName' : 'emotionName'): name,
    'groupName': ?group,
    if (tags.isNotEmpty) 'tags': tags,
  };

  static List<HttpTtsOption> parse(Map raw, {required bool speaker}) {
    final keys = speaker
        ? const ['speakersJson', 'speakers', 'voices']
        : const ['emotionsJson', 'emotions'];
    Object? catalog;
    for (final key in keys) {
      final value = raw[key];
      if (value == null || value == '' || value == 'null') continue;
      catalog = value is String ? jsonDecode(value) : value;
      break;
    }
    if (catalog == null) return const [];
    final entries = catalog is List ? catalog : [catalog];
    final result = <String, HttpTtsOption>{};
    const invalid = FormatException('说话人和情绪目录需要提供有效的名称和标识');

    String? read(Map item, List<String> keys) {
      for (final key in keys) {
        final value = item[key];
        if (value is! String && value is! num) continue;
        final text = value.toString().trim();
        if (text.length > 256 || text.contains(RegExp(r'[\r\n]'))) {
          throw invalid;
        }
        if (text.isNotEmpty) return text;
      }
      return null;
    }

    for (final entry in entries) {
      if (entry is! Map) throw invalid;
      final items = entry['items'];
      if (items != null && items is! List) throw invalid;
      final group = items == null
          ? null
          : read(entry, const ['groupName', 'group', 'name']);
      for (final item in (items is List ? items : [entry])) {
        if (item is! Map) throw invalid;
        final id = read(
          item,
          speaker
              ? const [
                  'toneID',
                  'toneId',
                  'tone_id',
                  'speakerId',
                  'id',
                  'value',
                ]
              : const ['emotionTag', 'tag', 'value'],
        );
        final name = read(
          item,
          speaker
              ? const ['speakerName', 'name', 'displayName']
              : const ['emotionName', 'name'],
        );
        if (id == null || name == null) throw invalid;
        final tags = item['tags'];
        result.putIfAbsent(
          id,
          () => HttpTtsOption(
            id,
            name,
            group: group ?? read(item, const ['groupName', 'group']),
            tags: tags is List
                ? List.unmodifiable(tags.whereType<String>())
                : const [],
          ),
        );
      }
    }
    return List.unmodifiable(result.values);
  }
}
