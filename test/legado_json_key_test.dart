import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _base = 'https://example.test/';
const _source = LegadoBookSource(bookSourceUrl: _base, bookSourceName: '路径测试');

void main() {
  late LegadoBookService books;
  setUp(() {
    books = LegadoBookService();
    addTearDown(books.close);
  });

  List<String> values(String rule, String content) => books.ruleEngine
      .evalStringListSync(rule, content: content, baseUrl: _base);

  test('详情模板中的 JS 整数不带小数点，保留小数和字符串原值', () async {
    SharedPreferences.setMockInitialValues({});
    final ctx = LegadoJsContext(source: _source, baseUrl: _base);
    final text = await books.ruleEngine.evalString(
      "共{{[1,2,3].length}}个分类，{{-12/3}}，{{9/2}}，{{'3.0'}}",
      content: '{}',
      ctx: ctx,
    );
    expect(text, '共3个分类，-4，4.5，3.0');
  });

  test('JSON 的 tag、class 和 id 字段不按 HTML 简写解释', () {
    const json = '''
      {"tag":{"tab":"奇幻"},"finished":"完结",
       "class":{"name":"文学"},"id":{"value":"volume-3"}}
    ''';
    expect(values('tag.tab&&finished', json), ['奇幻', '完结']);
    expect(values('class.name', json), ['文学']);
    expect(values('id.value', json), ['volume-3']);
  });

  test('双 @ 强制按 HTML 简写解析，不读取 JSON 同名属性', () async {
    const json = '{"tag":{"tab":"误取"},"other":"误取第二项"}';
    expect(values('@@tag.tab', json), isEmpty);
    expect(values('@@', json), isEmpty);
    expect(values('@@tag.tab&&other', json), isEmpty);
    final ctx = LegadoJsContext(source: _source, baseUrl: _base);
    expect(
      await books.ruleEngine.evalString(
        '值{{@@tag.tab}}',
        content: json,
        ctx: ctx,
      ),
      '值',
    );
    expect(
      await books.ruleEngine.evalElements('@@tag.tab', content: json, ctx: ctx),
      isEmpty,
    );
    expect(
      await books.ruleEngine.evalElement('@@tag.tab', content: json, ctx: ctx),
      isEmpty,
    );
    expect(values('@@tag.tab@text', '<tab>内容</tab>'), ['内容']);
  });

  test('无前缀的递归 JSONPath 保留数组顺序并限制在指定分支内', () async {
    const json = '''
      {"name":"错误条目","authors":[{"name":"林遥"},{"profile":{"name":"许桐"}}],
       "other":{"name":"忽略"}}
    ''';
    expect(values('authors..name', json), ['林遥', '许桐']);
    expect(values('authors..name', json), values(r'$.authors..name', json));
    final one = await books.ruleEngine.evalElement(
      'authors..name',
      content: '{"authors":[{"name":"许桐"}]}',
      ctx: LegadoJsContext(source: _source, baseUrl: _base),
    );
    expect(one, ['许桐']);
  });

  test('以方括号开头的 HTML 仍按 tag、class 和 id 简写选取元素', () async {
    const html = '[正文]<span class="name" id="value">原文</span>';
    for (final selector in ['tag.span', 'class.name', 'id.value']) {
      expect(values('$selector@text', html), ['原文']);
      final elements = await books.ruleEngine.evalElements(
        selector,
        content: html,
        ctx: LegadoJsContext(source: _source, baseUrl: _base),
      );
      expect(elements.single, contains('原文'));
    }
  });
}
