import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_chapter_images.dart';

const _page = 'https://reader.example.org:8443/chapter/a?part=2&view=1#top';
const _image = 'https://images.example.org/1.webp';
const _origin = 'https://reader.example.org:8443/';

Future<ChapterContent> _parse(String html, {String page = _page}) async {
  final images = LegadoChapterImages();
  await images.add(0, html, page, '');
  return images.attach([], [])!;
}

void main() {
  for (final stringHeaders in [true, false]) {
    test(
      '双引号嵌套的图片选项仅保留本页来源，headers 为 ${stringHeaders ? "字符串" : "对象"}',
      () async {
        const privateMarker = 'not-for-image-cache';
        const headers = {
          'rEfErEr': _page,
          'Cookie': privateMarker,
          'Authorization': privateMarker,
        };
        final options = jsonEncode({
          'headers': stringHeaders ? jsonEncode(headers) : headers,
          'js': 'throw new Error("must not run")',
        });
        final chapter = await _parse(
          '<img src="$_image,$options" alt="图" width="24" height="36">'
          '<img src="$_image">',
        );
        final images = chapter.images.toList();
        expect(images.map((image) => image.url), [_image, _image]);
        expect(images.map((image) => image.referer), [_origin, null]);
        expect(images.first.alt, '图');
        expect(images.first.width, 24);
        expect(images.first.height, 36);
        final text = chapter.toCacheText();
        expect(text, isNot(contains(privateMarker)));
        expect(text, isNot(contains('must not run')));
        expect(text, isNot(contains('chapter/a')));
        expect(text, isNot(contains('part=2')));
        final saved = ChapterContent.fromCacheText(text).images.toList();
        expect(saved.map((image) => image.referer), [_origin, null]);
      },
    );
  }

  test('嵌套 JSON 中已转义的查询分隔符仍匹配当前页', () async {
    final options = jsonEncode({
      'headers': {'Referer': _page.replaceAll('&', '&amp;')},
    });
    final chapter = await _parse('<img src="$_image,$options">');
    expect(chapter.images.single.referer, _origin);
  });

  test('单引号、HTML 实体和相对路径不会改变原始签名或混入其他图片的来源', () async {
    final options = jsonEncode({
      'headers': {'Referer': _page},
    });
    const signed = '$_image?x=a%2fb,b&code=A+B';
    final chapter = await _parse(
      '<img src="$signed">'
      "<img data-src='../2.webp,$options'>"
      '<img src="$signed,${htmlEscape.convert(options)}">',
    );
    expect(chapter.images.map((image) => image.url), [
      signed,
      '${_origin}2.webp',
      signed,
    ]);
    expect(chapter.images.map((image) => image.referer), [
      null,
      _origin,
      _origin,
    ]);
  });

  test('不接受外来来源、降级、非公开网址或嵌套地址中的用户信息', () async {
    for (final (page, ref, url) in [
      (_page, 'https://another.example.org/somewhere', _image),
      (_page, 'https://reader.example.org:8443/other', _image),
      (_page, _page, 'http://images.example.org/1.webp'),
      (_page, _page, 'https://localhost/1.webp'),
      (_page, _page, 'https://192.168.1.3/1.webp'),
      ('https://localhost/ch', 'https://localhost/ch', _image),
      ('https://10.0.0.1/ch', 'https://10.0.0.1/ch', _image),
      ('https://user@example.org/ch', 'https://user@example.org/ch', _image),
    ]) {
      final options = jsonEncode({
        'headers': {'Referer': ref},
      });
      final body = await _parse('<img src="$url,$options">', page: page);
      expect(body.images.single.url, url);
      expect(body.images.single.referer, isNull);
    }
  });

  test('非请求头选项和无法解码的请求头不污染链接', () async {
    final body = await _parse(
      '''<img src='$_image,{"js":"invalid()"}'>'''
      '''<img src='$_image,{"headers":"broken"}'>''',
    );
    expect(body.images.map((image) => image.url), [_image, _image]);
    expect(body.images.every((image) => image.referer == null), isTrue);
  });

  test('同一张图在正文不同分页仅可引用各自页面，重复来源头拒绝转发', () async {
    const second = 'https://second.example.org/next';
    final images = LegadoChapterImages();
    final options = jsonEncode({
      'headers': {'Referer': _page},
    });
    final ambiguous = jsonEncode({
      'headers': {'Referer': second, 'referer': _page},
    });
    await images.add(0, '<img src="$_image,$options">', _page, '');
    await images.add(
      0,
      '<img src="$_image,$options"><img src="$_image,$ambiguous">',
      second,
      '',
    );
    final chapter = images.attach([], [])!;
    expect(chapter.images.map((image) => image.referer), [_origin, null, null]);
  });
}
