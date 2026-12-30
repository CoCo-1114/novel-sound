import 'dart:convert';

import 'package:charset/charset.dart' show Charset;
import 'package:chinese_codec/chinese_codec.dart'
    show big5, gb18030, gbk, unrepresentableRunes;

/// Synchronous for both request templates and JavaScript host methods.
/// The generic charset package aliases GB18030 to GBK and lacks Big5.
abstract final class LegadoCharset {
  static String bytesToHex(List<int> bytes) {
    const digits = '0123456789abcdef';
    final result = StringBuffer();
    for (final byte in bytes) {
      result
        ..write(digits[byte >> 4])
        ..write(digits[byte & 15]);
    }
    return result.toString();
  }

  static Encoding? chinese(String? name) =>
      switch (name?.trim().toLowerCase()) {
        'gbk' || 'gb2312' || 'gb_2312-80' || 'cp936' => gbk,
        'gb18030' || 'gb-18030' || 'csgb18030' => gb18030,
        'big5' || 'big-5' || 'cp950' || 'windows-950' => big5,
        _ => null,
      };

  static Encoding? byName(String name) =>
      chinese(name) ?? Charset.getByName(name.trim());

  static List<int> encode(String text, Encoding codec) {
    try {
      return codec.encode(text);
    } on FormatException {
      if (codec != big5 && codec != gbk) rethrow;
      // Java's String.getBytes replaces an unmappable character with one
      // question mark, even for a surrogate pair. Keep valid neighbours.
      final missing = unrepresentableRunes(text, codec).toSet();
      return codec.encode(
        String.fromCharCodes(
          text.runes.map((rune) => missing.contains(rune) ? 0x3f : rune),
        ),
      );
    }
  }
}
