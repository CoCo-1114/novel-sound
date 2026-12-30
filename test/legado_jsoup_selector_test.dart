import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

const _base = 'https://selectors.example.test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LegadoBookService service;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    service = LegadoBookService(
      client: MockClient((_) async => fail('选择器不应发起请求')),
    );
  });
  tearDown(() {
    service.close();
    LegadoSourceStore.instance.resetForTest();
  });

  List<String> select(String markup, String selector) => service.ruleEngine
      .evalStringListSync('@css:$selector@id', content: markup, baseUrl: _base);

  const links =
      '<nav id="menu"><a id="js" href="javascript:void(0)">下一页</a>'
      '<a id="hash" href="#top">下一页</a></nav>'
      '<nav id="story"><a id="page" href="/book_2.html" class="go" '
      'data-label="a book">下一页<i></i></a>'
      '<a id="other" href="/book" data-label="books">章节</a></nav>'
      '<nav id="empty"><a id="missing">占位</a></nav>';

  test('属性正则可与类名、多个属性及后代选择组合，带引号的词匹配保持 CSS 语义', () {
    expect(select(links, r'a[href~=^javascript:|^#]'), ['js', 'hash']);
    expect(select(links, r'a[href~=[_-]\d+(/|\.[a-z]+)?$].go'), ['page']);
    expect(select(links, r'a[href~=book][id~=^p]'), ['page']);
    expect(select(links, r'nav[id~=^st] > a.go'), ['page']);
    expect(select(links, 'a[data-label~="book"]'), ['page']);
  });

  test('正文分页排除脚本和锚点，缺少目标属性时仍可通过否定条件', () {
    expect(select(links, r'a:not([href~=^javascript:|^#])'), [
      'page',
      'other',
      'missing',
    ]);
    expect(
      select(
        links,
        r'a:matches(第二[頁页]|下[一\s]*[頁页]):not([href~=^javascript:|^#])',
      ),
      ['page'],
    );
  });

  test('包含和否定嵌套属性正则时保留父级与子级作用域', () {
    expect(select(links, r'nav:has(> a[href~=_\d+\.html$])'), ['story']);
    expect(select(links, r'nav:has(a[href]:not([href~=^javascript:|^#]))'), [
      'story',
    ]);
    expect(select(links, r'nav:not(:has(a[href~=^#]))'), ['story', 'empty']);
  });

  // Jsoup 1.16.2 Element.select counts all sibling elements before filtering.
  final rows = [
    for (var i = 0; i < 8; i++)
      '<tr id="r$i"><td class="${i == 1 || i == 4 ? 'other' : 'odd'}"><a href="/book/$i">Book $i</a></td></tr>',
  ].join();
  final table = '<table>$rows</table>';

  test('含 odd 单元格的搜索结果只取前六行中的命中项', () async {
    const source = LegadoBookSource(
      bookSourceName: 'Local',
      bookSourceUrl: _base,
      searchUrl: '/search?q={{key}}',
      ruleSearch: LegadoSearchRule(
        bookList: 'tr:has(.odd):lt(6)',
        name: 'tag.td.0@text',
        bookUrl: 'tag.td.0@a@href',
      ),
    );
    final api = LegadoBookService(
      client: MockClient((request) async {
        expect(request.url.path, '/search');
        return http.Response(table, 200);
      }),
    );
    addTearDown(api.close);
    final hits = await api.search(source, 'Book');
    expect(hits.map((e) => e.name), ['Book 0', 'Book 2', 'Book 3', 'Book 5']);
    expect(hits.map((e) => e.bookUrl), [
      for (final i in [0, 2, 3, 5]) '$_base/book/$i',
    ]);
    expect(select(table, 'tr:has(.odd):gt(4)'), ['r5', 'r6', 'r7']);
    expect(select(table, 'tr:has(> td.odd):eq(2)'), ['r2']);
    expect(select(table, 'tr:lt(0)'), isEmpty);
  });

  const list =
      '<ul id="one"><i></i>gap<li id="a"><b>A</b></li>'
      '<li id="b"><span><b>B</b></span><a id="link">More</a></li>'
      '<li id="c"><a id="last">End</a></li></ul>'
      '<ul id="two"><li id="d"><i></i></li><li id="e">Text</li></ul>';

  test('相对选择器、后续子选择器和嵌套 :has 保留作用域', () {
    expect(select(list, 'li:has(b)'), ['a', 'b']);
    expect(select(list, 'li:has(> b)'), ['a']);
    expect(select(list, 'li:has(>span>b)'), ['b']);
    expect(select(list, 'li:has(li > b)'), ['a']);
    expect(select(list, 'li:has(ul b)'), isEmpty);
    expect(select(list, 'li:has(+li)'), isEmpty);
    expect(select(list, 'ul:has(>li:has(> span > b)) > li:eq(2) a'), ['link']);
    expect(select(list, 'li:has(span + a)'), ['b']);
    expect(select(list, 'li:has(>b, >i)'), ['a', 'd']);
    expect(select(list, 'ul:has(>li:has(>i))'), ['two']);
    expect(select(list, 'li:has(li)'), isEmpty);
  });

  test('链式索引、组合并集和排除条件按原 DOM 处理', () {
    expect(select(list, 'li:GT( 0 ):lt(3)'), ['a', 'b', 'e']);
    expect(select(list, 'li:not(:eq(1))'), ['b', 'c', 'd']);
    expect(select(list, 'li:not(:has(a))'), ['a', 'd', 'e']);
    expect(select(list, 'li:has(b) ~ li:lt(4) > a'), ['link', 'last']);
    expect(select(list, 'li:has(b) + li:eq(2) > a'), ['link']);
    expect(select(list, 'ul:eq(0) li:nth-child(odd):has(a)'), ['b']);
    expect(select(list, 'li:has(i), li:lt(3), li:has(b)'), [
      'a',
      'b',
      'd',
      'e',
    ]);
    expect(select(list, 'li:gt(3)'), isEmpty);
  });

  test('仅 :lt 排除实际查询根，整页的唯一子元素仍能命中', () {
    const row = '<li id="a">A</li>';
    expect(select(row, 'li:lt(2)'), ['a']);
    expect(select(row, 'li@li:lt(2)'), isEmpty);
    expect(select(row, 'li@li:not(:lt(2))'), ['a']);
    const markup =
        '<ul id="u"><li id="a"><b></b></li><li id="c"><b></b></li></ul>';
    expect(select(markup, 'li@li:eq(0)'), ['a']);
    expect(select(markup, 'li@li:gt(0)'), ['c']);
    expect(select(markup, 'li@li:nth-child(1)'), ['a']);
    expect(select(markup, 'li:has(li:lt(2) > b)'), isEmpty);
    expect(select(markup, 'li:has(li:not(:lt(2)) > b)'), ['a', 'c']);
    expect(select(markup, 'li:has(li:eq(0) > b)'), ['a']);
    expect(select(markup, 'li:has(li:gt(0) > b)'), ['c']);
    expect(select(markup, 'ul:has(li:lt(1) > b)'), ['u']);
  });

  test('嵌套 :not 不越过 :has 的根，伪类两侧标签不拼接', () {
    const markup =
        '<ul><li id="a"><b></b></li><li id="c"><b></b><a>go</a></li></ul>'
        '<lib id="q"><a>go</a></lib><link id="k">';
    expect(select(markup, 'li:has(>b:not(ul:has(a) b))'), ['a', 'c']);
    expect(select(markup, 'li:has(>b:not(li:has(a) b))'), ['a']);
    expect(select(markup, 'li:lt(2)nk'), isEmpty);
    expect(select(markup, 'li:has(a)b'), isEmpty);
    expect(select(markup, 'li:has(a)li'), ['c']);
  });

  test('嵌套属性正则、带引号的标点和冒号不能拆开', () {
    const markup =
        '<section id="first" data-label=":has(a):lt(6)">'
        '<h3><a href="/bookDir/42"><em>one</em></a></h3></section>'
        '<section id="second"><h3><a href="/other"><em>two</em></a></h3>'
        '<span data-key="a, b) > c"></span></section>';
    expect(select(markup, 'section:has(>h3>a[href~=/bookDir/]:has(>em))'), [
      'first',
    ]);
    expect(select(markup, 'section:has(span[data-key="a, b) > c"])'), [
      'second',
    ]);
    expect(select(markup, 'section[data-label=":has(a):lt(6)"]'), ['first']);
    expect(select(markup, 'section:has()'), isEmpty);
    expect(select(markup, 'section:has(h3'), isEmpty);
    expect(select(markup, 'section:lt(-1)'), isEmpty);
    expect(select(markup, 'section:has(em)'), ['first', 'second']);
  });

  test('搜索结果用后代文本正则排除广告，区分节点自身和子标签文字', () {
    const results =
        '<div class="results">'
        '<div class="vrResult" id="book"><h3><a>藏书</a></h3></div>'
        '<div class="vrResult" id="ad"><h3><a>新书</a></h3><i>广告</i></div>'
        '<div class="vrResult" id="note">推荐<br>佳作<b>续</b></div>'
        '</div>';
    expect(
      select(
        results,
        r'.results>.vrResult:has(h3 a):not(:has(:matches(^(广告|推广|手游)$)))',
      ),
      ['book'],
    );
    expect(select(results, r'.vrResult:matches(藏书)'), ['book']);
    expect(select(results, r'.vrResult:matchesOwn(藏书)'), isEmpty);
    expect(select(results, r'.vrResult:matchesOwn(^推荐 佳作$)'), ['note']);
    expect(select(results, r'.vrResult:matchesOwn(\S):not(:has(a))'), ['note']);
    expect(select(results, r'.vrResult:matches(新书):has(i)'), ['ad']);
  });

  test('未加引号的多词属性值按整体匹配，后续位置过滤保留同级顺序', () {
    const markup =
        '<div class="nav clearfix"><span id="one"></span><i></i><span id="two"></span></div>'
        '<div class="nav"><span id="other"></span></div>';
    expect(select(markup, '[class=nav clearfix] span:lt(2)'), ['one']);
    expect(select(markup, '[class="nav clearfix"] span'), ['one', 'two']);
    const variants =
        '<p class=" NAV Clearfix " id="upper"></p>'
        '<p class="nav  clearfix" id="double"></p>'
        '<p class="clearfix nav" id="reversed"></p>';
    expect(select(variants, 'p[class=nav clearfix]'), ['upper']);
    expect(select(variants, 'p[class="nav clearfix"]'), ['upper']);
    expect(select(variants, "p[class='nav clearfix']"), ['upper']);
    expect(select(variants, 'p:not([class=nav clearfix])'), [
      'double',
      'reversed',
    ]);
  });

  test('并集的属性正则仅约束所在分支，按原顺序去重', () {
    const markup =
        '<table><tr id="z" bgcolor="#eefaee"></tr></table>'
        '<table class="cytable"><tr id="c" bgcolor="eefaee"></tr><tr id="a"></tr></table>';
    expect(select(markup, '.cytable tr,tr[bgcolor~=eefaee]'), ['z', 'c', 'a']);
  });

  test('目录按同标签的首尾项筛选，不因相邻其他标签或类名回退到错误列表', () {
    const markup =
        '<div>下一页<h2 id="h">目录</h2>'
        '<ul class="cf"><li><a id="first">上一组</a></li></ul>'
        '<ul class="cf"><li><a id="last">下一组</a></li></ul><p>尾注</p></div>'
        '<div><ul class="cf"><li><a id="skip">干扰</a></li></ul><ul></ul></div>';
    expect(select(markup, 'ul.cf:last-of-type li a'), ['last']);
    expect(select(markup, 'div:matches(一页|下页) ul:last-of-type a'), ['last']);
    expect(select(markup, 'ul:first-of-type li a'), ['first', 'skip']);
    expect(select(markup, 'h2:only-of-type'), ['h']);
    expect(select(markup, 'ul:only-of-type a'), isEmpty);
    expect(select(markup, 'ul:not(:last-of-type) a'), ['first', 'skip']);
    expect(select(markup, 'div:has(ul.cf:last-of-type) h2'), ['h']);
    expect(
      select(
        '<p id="x" title=":last-of-type"></p><p></p>',
        'p[title=":last-of-type"]',
      ),
      ['x'],
    );
  });

  test('文本正则按 Jsoup 处理不可见字符和脚本节点', () {
    const markup =
        '<div id="clean"><script>Ad</script><style>Ad</style></div>'
        '<div id="zw"><span>Ad&#x200B;</span></div>'
        '<div id="shy"><span>Ad&#xAD;</span></div>'
        '<div id="nbsp"><span>Ad&nbsp;</span></div>'
        '<div id="wide"><span>Ad&#x3000;</span></div>'
        '<div id="bom"><span>Ad&#xFEFF;</span></div>';
    expect(select(markup, r'div:has(:matches(^Ad$))'), ['zw', 'shy', 'nbsp']);
    expect(select(markup, r'div:has(:matchesOwn(^Ad$))'), [
      'zw',
      'shy',
      'nbsp',
    ]);
    expect(select(markup, r'div:has(script:matches(^$))'), ['clean']);
    expect(
      select(
        '<div>章节列表：<br><a id="one">正文</a></div>',
        'div:matchesOwn(章节列表：):has(br)>a',
      ),
      ['one'],
    );
  });
}
