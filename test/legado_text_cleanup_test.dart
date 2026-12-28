import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_text_cleanup.dart';

void main() {
  test('飘然文学简介保留段落并解码实体，不显示标签、脚本或重复空行', () {
    expect(
      cleanLegadoIntro(
        '<p> 机会！<br><br>　第二次<b>机会</b>&nbsp;&amp; 希望。'
        '<p>下一段&#x3002;<script>广告</script><style>p {}</style>',
      ),
      '机会！\n第二次机会 & 希望。\n下一段。',
    );
    expect(cleanLegadoIntro('<p>　<br>&nbsp;</p>'), isEmpty);
    expect(cleanLegadoIntro('<blockquote>简介。</blockquote>'), '简介。');
  });

  test('纯文本简介保留作者原文、字面尖括号与网址', () {
    const intro = '作者的话：<NPC> 也有自己的故事。  1 < 2。\nhttps://example.org/a?q=1&b=2';
    expect(cleanLegadoIntro('　$intro\r\n'), intro);
  });

  test('独占整行的书站水印支持混合空白、全角字符与零宽空格', () {
    expect(
      cleanLegadoParagraphs(
        '　第一段。\r\n笔%趣%阁www.bi q u ge.info\r\n'
        '　笔％趣％阁　ｗｗｗ．ｂｉ　ｑ　ｕ　ｇｅ．ｉｎｆｏ　\u2028'
        '笔　趣　阁：HTTPS://WWW.BI\u200bQUGE.INFO/\n'
        '　第二段。　',
      ),
      ['第一段。', '第二段。'],
    );
  });

  test('飘然文学将混排水印直接拼在句末，保留整句和相邻段落', () {
    expect(
      cleanLegadoParagraphs(
        '第一段。\n第二段。笔％趣％阁www.biｑｕge.info\n'
        '下一句！　笔%趣%阁www.bi q u ge.info\n最后一句。',
      ),
      ['第一段。', '第二段。', '下一句！', '最后一句。'],
    );
  });

  test('明确的书站推广只在同一行内匹配，水印不能充当有效正文', () {
    expect(
      cleanLegadoParagraphs(
        '请记住本书首发域名：www.example.org。手机版阅读网址：m.example.org\n'
        '请收藏本站：https://example.org/\n'
        '本站最新网址：www.example.org',
      ),
      isEmpty,
    );
    expect(cleanLegadoIntro('<p>飘然文学 www.example.org</p><p>简介。</p>'), '简介。');
  });

  test('保留网址、作者说明、站名对白和字面 HTML，不跨段猜测广告', () {
    const lines = [
      '笔趣阁',
      'www.biquge.info',
      'https://www.example.org/',
      '作者：笔趣阁',
      '作者主页：www.example.org',
      '请记住本站域名',
      'www.example.org',
      '作者有话说：请收藏本站：https://example.org/',
      '“笔%趣%阁www.bi q u ge.info”是他留下的唯一线索。',
      '他说。笔％趣％阁www.biｑｕge.info 是他留下的线索。',
      '见作者主页。笔趣阁www.biquge.info',
      '末尾没有地址。笔％趣％阁',
      '测试笔％趣％阁www.biｑｕge.info',
      '笔趣阁www.biquge.info 上的文章是我写的。',
      '笔趣阁 https://example.org/author/123',
      '他在　书里写了 <p> 和 &lt;br&gt;。',
    ];
    expect(cleanLegadoParagraphs(lines.join('\n')), lines);
  });
}
