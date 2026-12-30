import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;

const pluginMediaChannels = {
  'audio': 'audio',
  'video': 'drama',
  'manju': 'motion_comic',
  'manga': 'comic',
};

final _searchMotionComic = RegExp(
  r'漫剧|动态漫|motion[_ -]?comic|comic[_ -]?drama',
  caseSensitive: false,
);
final _searchVideo = RegExp(r'短剧|短片|剧集|video|drama', caseSensitive: false);
final _searchComic = RegExp(r'漫画|轻漫|条漫|comic|manga', caseSensitive: false);
final _searchAudio = RegExp(r'有声|听书|音频|朗读|audio|novelfm', caseSensitive: false);

/// Search results have no explicit kind. Use structured media labels only so
/// mentioning an adaptation in a novel synopsis cannot change its route.
String pluginMediaKindFromMetadata(String category, Iterable<String> tags) {
  final labels = '$category ${tags.join(" ")}';
  if (_searchMotionComic.hasMatch(labels)) return 'manju';
  if (_searchVideo.hasMatch(labels)) return 'video';
  if (_searchComic.hasMatch(labels)) return 'manga';
  if (_searchAudio.hasMatch(labels)) return 'audio';
  return 'book';
}

/// Identical on live playback and restore. Include publisher and channel even
/// when two providers use the same opaque book and chapter identifiers.
String pluginMediaBookKey(String namespace, String channel, String book) =>
    'plugin:${sha256.convert(utf8.encode(jsonEncode([namespace, channel, book])))}';

String pluginMediaChapterKey(String bookKey, String chapter) =>
    'plugin:${sha256.convert(utf8.encode(jsonEncode([bookKey, chapter])))}';
