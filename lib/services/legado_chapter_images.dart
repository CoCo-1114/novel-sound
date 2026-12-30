import 'dart:convert';

import 'package:flutter/foundation.dart' show compute;

import 'chapter_text_formatter.dart';
import 'legado_text_cleanup.dart';

typedef _Picture = ({int after, ChapterImage image});

/// Record pictures separately from the plain text passed to replacement
/// scripts, access checks, fingerprints, speech and export. A picture inside
/// a sentence follows that paragraph without splitting the original sentence.
class LegadoChapterImages {
  static final _tag = RegExp(r'<img(?=[\s/>])', caseSensitive: false);
  static final _space = RegExp(r'\s+');
  static final _optionStart = RegExp(r''',\s*(?=\{\s*(?:["'}]|$))''');
  static final _nestedQuotes = RegExp(
    r'\s(?:data-src|data-original|src|href|xlink:href)\s*=\s*"[^"<>]*?,\s*\{(?=\s*")',
    caseSensitive: false,
  );
  static const _maxAttribute = 8192;
  final _pages = <int, List<_Picture>>{};

  static bool hasPictures(String html) => _tag.hasMatch(html);

  // Some rules concatenate JSON.stringify(options) directly inside a
  // double-quoted src. Escape the JSON before HTML tokenization, otherwise
  // the attribute ends at its first key and the URL keeps a trailing ",{".
  static String _escapeOptions(String html) {
    if (!html.contains(',')) return html;
    final output = StringBuffer();
    var cursor = 0;
    for (final match in _nestedQuotes.allMatches(html)) {
      if (match.start < cursor) continue;
      final start = match.end - 1;
      var depth = 1;
      var quoted = false;
      final limit = (start + _maxAttribute).clamp(0, html.length);
      for (var i = start + 1; i < limit; i++) {
        final char = html[i];
        if (quoted && char == r'\') {
          i++;
        } else if (char == '"') {
          quoted = !quoted;
        } else if (!quoted && char == '{') {
          depth++;
        } else if (!quoted && char == '}') {
          if (--depth > 0) continue;
          var end = i + 1;
          while (end < limit && html.codeUnitAt(end) <= 32) {
            end++;
          }
          if (end < html.length && html[end] == '"') {
            output.write(html.substring(cursor, start));
            output.write(htmlEscape.convert(html.substring(start, i + 1)));
            cursor = i + 1;
          }
          break;
        }
      }
    }
    if (cursor == 0) return html;
    output.write(html.substring(cursor));
    return output.toString();
  }

  // Image options are untrusted data. Only an explicit reference to the
  // current page can opt into sending its public origin. Never evaluate JS
  // or retain the request body, raw headers, or the original page address.
  static bool _refersToPage(String options, String page) {
    try {
      final data = jsonDecode(options);
      if (data is! Map) return false;
      final raw = data['headers'];
      final headers = raw is String ? jsonDecode(raw) : raw;
      if (headers is! Map) return false;
      final keys = headers.keys.where(
        (k) => k.toString().toLowerCase() == 'referer',
      );
      if (keys.length != 1) return false;
      final ref = headers[keys.single];
      return ref == page ||
          (ref is String && ref.replaceAll('&amp;', '&') == page);
    } on FormatException {
      return false;
    }
  }

  Future<void> add(int part, String html, String url, String text) async {
    final input = (html: html, url: url, text: text);
    final pictures = html.length < 64 * 1024
        ? _extract(input)
        : await compute(_extract, input);
    if (pictures.isNotEmpty) {
      (_pages[part] ??= []).addAll(pictures);
    }
  }

  static List<_Picture> _extract(
    ({String html, String url, String text}) page,
  ) {
    final base = Uri.tryParse(page.url);
    if (base == null) return const [];
    // Two occurrences of the same URL can have different options. The
    // parser builds its image blocks before computing the legacy text.
    final referers = <int, (String, String)>{};
    var accepted = 0;
    final content = parseChapterContent(
      _escapeOptions(page.html),
      imageUrlResolver: (attribute) {
        if (attribute.length > _maxAttribute) return 'invalid:';
        final split = _optionStart.firstMatch(attribute);
        final raw = split == null
            ? attribute
            : attribute.substring(0, split.start).trimRight();
        // Web chapters use RFC-relative paths, including root-relative links.
        // Local imports and backend-relative resources use different bases.
        final value = Uri.tryParse(raw);
        if (raw.isEmpty || value == null || raw.contains(r'\')) {
          return 'invalid:';
        }
        final uri = base.resolveUri(value);
        if (!const {'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty ||
            uri.port < 1 ||
            uri.port > 65535) {
          return 'invalid:';
        }
        final url = value.hasScheme ? raw : uri.toString();
        if (split != null &&
            _refersToPage(attribute.substring(split.end), page.url)) {
          final origin = ChapterImage.safeReferer(url, page.url);
          if (origin != null) referers[accepted] = (url, origin);
        }
        accepted++;
        return url;
      },
    );
    if (!content.hasImages) return const [];
    final paragraphs = cleanLegadoParagraphs(page.text);
    final result = <_Picture>[];
    var chars = 0;
    var covered = 0;
    var after = 0;
    var index = 0;
    for (final block in content.blocks) {
      if (block is ChapterImage) {
        while (covered < chars && after < paragraphs.length) {
          covered += paragraphs[after++].replaceAll(_space, '').length;
        }
        final ref = referers[index++];
        final image = ref == null || ref.$1 != block.url
            ? block
            : ChapterImage(
                url: block.url,
                referer: ref.$2,
                ideaIndex: block.ideaIndex,
                alt: block.alt,
                width: block.width,
                height: block.height,
              );
        result.add((after: after, image: image));
      } else if (block is! ChapterParagraph || !block.isImageCaption) {
        chars += block.readerText.replaceAll(_space, '').length;
      }
    }
    return result;
  }

  ChapterContent? attach(List<String> parts, List<String> paragraphs) {
    if (_pages.isEmpty) return null;
    final before = <String>[];
    final pictures = <_Picture>[];
    for (var part = 0; part <= parts.length; part++) {
      for (final picture in _pages[part] ?? const <_Picture>[]) {
        pictures.add((
          after: before.length + picture.after,
          image: picture.image,
        ));
      }
      if (part < parts.length) {
        before.addAll(cleanLegadoParagraphs(parts[part]));
      }
    }
    // A source replacement may have removed whole paragraphs. Locate a unique
    // surviving neighbour where possible, preserving the order of pictures.
    final positions = <String, int>{};
    if (before.length != paragraphs.length) {
      for (final (i, text) in paragraphs.indexed) {
        positions.update(text, (_) => -1, ifAbsent: () => i);
      }
    }
    final blocks = <ChapterBlock>[];
    var at = 0;
    for (final picture in pictures) {
      final index = picture.after;
      final next = index < before.length ? positions[before[index]] : null;
      final prev = index > 0 ? positions[before[index - 1]] : null;
      final slot = next != null && next >= 0
          ? next
          : prev != null && prev >= 0
          ? prev + 1
          : index;
      while (at < slot && at < paragraphs.length) {
        blocks.add(ChapterParagraph(paragraphs[at++]));
      }
      blocks.add(picture.image);
    }
    blocks.addAll(paragraphs.skip(at).map(ChapterParagraph.new));
    return ChapterContent(blocks: blocks, imageMarkupChecked: true);
  }
}
