import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _origin = 'https://row.example.test';
const _source = LegadoBookSource(
  bookSourceUrl: _origin,
  bookSourceName: '行内属性',
  searchUrl: '/books?q={{key}}',
  ruleSearch: LegadoSearchRule(
    bookList: '.v-list-item',
    name: '.v-title@text',
    bookUrl: r"@onclick@js:result.match(/\('(.*?)', '', ''\)/)[1]",
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });
  tearDown(LegadoSourceStore.instance.resetForTest);

  test('搜索结果从行根读取自定义属性，将原始字符串交给后续脚本', () async {
    final service = LegadoBookService(
      client: MockClient((request) async {
        return http.Response('''
        <section>
          <div class="v-list-item" onclick="open('/books/1', '', '')">
            <a class="v-title" onclick="open('/wrong', '', '')">One</a>
          </div>
          <div class="v-list-item" onclick="open('books/2', '', '')">
            <span class="v-title">Two</span>
          </div>
        </section>
      ''', 200);
      }),
    );
    addTearDown(service.close);
    final hits = await service.search(_source, 'books');
    expect(hits.map((b) => b.name), ['One', 'Two']);
    expect(hits.map((b) => b.bookUrl), [
      '$_origin/books/1',
      '$_origin/books/2',
    ]);
  });

  test('显式 CSS 标签优先于同名行属性', () async {
    final service = LegadoBookService();
    addTearDown(service.close);
    final ctx = LegadoJsContext(source: _source, baseUrl: _origin);
    const html = '<blockquote cite="/source"><cite>作者</cite></blockquote>';
    Future<String> value(String rule) =>
        service.ruleEngine.evalString(rule, content: html, ctx: ctx);
    expect(await value('@css:cite'), '作者');
    expect(await value('@css:cite@text'), '作者');
    expect(await value('@cite'), '/source');
    expect(await value('cite'), '/source');
  });

  test('显式属性缺失时不读取同名子标签，裸标签选择器仍可选择自定义元素', () async {
    final service = LegadoBookService();
    addTearDown(service.close);
    final ctx = LegadoJsContext(source: _source, baseUrl: _origin);
    const html = '''
      <div aria-label="Root" book-key="key">
        <aria-label>Child</aria-label><data-volume>Vol</data-volume>
        <span class="meta">Info</span>
      </div>
    ''';
    Future<String> value(String rule) =>
        service.ruleEngine.evalString(rule, content: html, ctx: ctx);
    expect(await value('@aria-label'), 'Root');
    expect(await value('ARIA-LABEL'), 'Root');
    expect(await value('book-key'), 'key');
    expect(await value('@data-volume'), isEmpty);
    expect(await value('data-volume'), 'Vol');
    expect(await value('@.meta@text'), 'Info');
    expect(await value('@css:span@text'), 'Info');
    expect(await value('text'), 'ChildVol Info');
  });
}
