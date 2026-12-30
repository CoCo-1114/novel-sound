import 'dart:convert';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:json_path/json_path.dart';
import 'package:xpath_selector_html_parser/xpath_selector_html_parser.dart';

import 'legado_http_client.dart';
import 'legado_js_engine.dart';

enum _RuleTarget { string, strings, element, elements }

enum _StringMode { list, text, url }

typedef _CssFilter =
    List<dom.Element> Function(
      dom.Element root,
      List<dom.Element> nodes,
      bool document,
    );
typedef _CssPart = ({String relation, String css, List<_CssFilter> filters});

class _RuleSegment {
  const _RuleSegment(this.text, {this.isJs = false, this.web = false});

  final String text;
  final bool isJs;
  final bool web;
}

/// Complete Legado rule engine supporting CSS, Legado shorthand
/// (`class.`/`tag.`/`id.`/`!idx`), XPath (`//` / `@XPath:`), JSONPath
/// (`$.` / `@Json:`), Regex (`##pat##rep` / `:regex`), combinators
/// (`&&` / `||` / `%%`), variables (`@put:` / `@get:` / `{{...}}`), and
/// full-capability chained JS (`@js:` / `<js>...</js>`).
class LegadoRuleEngine {
  LegadoRuleEngine({
    required LegadoJsEngine jsEngine,
    this.useLegadoOuterHtml = false,
  }) : _js = jsEngine {
    _js.attachRuleCallbacks(
      queryString: (rule, content, ctx, isUrl) => evalStringSync(
        rule,
        content: content,
        baseUrl: ctx.baseUrl,
        ctx: ctx,
        isUrl: isUrl,
      ),
      queryList: (rule, content, ctx, isUrl) => evalStringListSync(
        rule,
        content: content,
        baseUrl: ctx.baseUrl,
        ctx: ctx,
        isUrl: isUrl,
      ),
      queryData: _queryData,
      queryElements: (rule, content, baseUrl) =>
          _evalElementsNoJs(rule, content, baseUrl)
              .map(
                (item) => item is List<String> ? item.first : item.toString(),
              )
              .toList(growable: false),
      // Jsoup Element.html() returns children, even when @html requests
      // the outer markup of all matched elements.
      elementHtml: (content) =>
          _rootContentElements(_documentFor(content)).firstOrNull?.innerHtml ??
          '',
      elementAttribute: (content, name) => _rootContentElements(
        _documentFor(content),
      ).firstOrNull?.attributes[name.toLowerCase()],
      // Jsoup.parse creates a mutable document even when the same source is
      // parsed twice. Never hand a script a mutable reference to _documentFor.
      parseDocument: (content) => _nodeReader(html_parser.parse(content)),
    );
  }

  final LegadoJsEngine _js;

  /// Book sources use Jsoup's Elements.outerHtml for @html and @all. Keep
  /// the standalone engine's existing per-node inner HTML contract by default.
  final bool useLegadoOuterHtml;

  static final _templateBracePattern = RegExp(
    r'\{\{(\s*@get:\{[^}]*\}\s*|[\s\S]*?)\}\}',
  );
  static final _titleTemplate = RegExp(r'\{\{\s*(?:chapter\.)?title\s*\}\}');
  static final _replacementToken = RegExp(
    [r'\$(\d+)', _titleTemplate.pattern].join('|'),
  );
  static final _putRulePattern = RegExp(
    r'@put:\{((?:[^"}]|"(?:\\.|[^"\\])*")*)\}',
    caseSensitive: false,
  );
  static final _getRulePattern = RegExp(
    r'@get:\{([^{}]+)\}',
    caseSensitive: false,
  );

  static String _expandGets(String text, String Function(String) lookup) =>
      text.contains('@')
      ? text.replaceAllMapped(_getRulePattern, (m) => lookup(m[1]!.trim()))
      : text;

  static final _captureRef = RegExp(r'\$(\d{1,2})');
  static final _jsoupIndex = RegExp(
    r':(eq|lt|gt)\(\s*(\d+)\s*\)',
    caseSensitive: false,
  );
  static final _jsoupFilter = RegExp(
    r':(?:eq|lt|gt|has|contains(?:Own)?|matches(?:Own)?)\('
    '|${_edgeOfType.pattern}',
    caseSensitive: false,
  );
  static final _edgeOfType = RegExp(
    r':(first|last|only)-of-type(?![\w-])',
    caseSensitive: false,
  );
  static final _cssFunction = RegExp(
    r':(has|not|contains(?:Own)?|matches(?:Own)?)\(',
    caseSensitive: false,
  );
  static final _cssTag = RegExp(r'[\w-]+');
  static final _nthChild = RegExp(
    r':nth-(last-)?(child|of-type)\(\s*'
    r'(?:(odd|even)|([+-]?\d*)n(?:\s*([+-])\s*(\d+))?|([+-]?\d+))\s*\)',
    caseSensitive: false,
  );
  static final _notNthChild = RegExp(
    ':not\\(\\s*${_nthChild.pattern}\\s*\\)',
    caseSensitive: false,
  );
  static final _cssToken = RegExp(
    r'''\\.|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|'''
    r'[\[\]():]|\s*[>+~]\s*|\s+',
  );
  static final _attributeRegex = RegExp(
    r'''\[\s*([\w:-]+)\s*~=\s*(?![\s'"])((?:\\.|[^\[\]\\]|\[(?:\\.|[^\]\\])*\])+)\]''',
  );
  // Skip escapes and quoted strings, including values that resemble selectors.
  // Only plain equality with a bare colon-separated name needs CSS quoting.
  static final _colonAttribute = RegExp(
    r'''\\.|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|'''
    r'(\[\s*[\w-]+\s*=\s*)([\w-]+(?::[\w-]+)+)(\s*\])',
  );
  static final _multiWordAttribute = RegExp(
    r'''\[\s*([\w-]+)\s*=\s*(["']?)([\w:-]+(?:[ \t]+[\w:-]+)+)\2\s*\]''',
  );

  static bool _hasAttributeFilter(String selector) =>
      selector.contains('[') &&
      (_multiWordAttribute.hasMatch(selector) ||
          selector.contains('~=') && _attributeRegex.hasMatch(selector));
  static final _htmlBreak = RegExp(
    r'<(/?)(br|hr|p|div|article|dd|dl|h[1-6])(?=[\s/>])[^>]*>',
    caseSensitive: false,
  );
  static final _documentPath = RegExp(r'^/(html|head|body)(?=/|\[|$)');
  static final _mode = RegExp(r'^@(css|json|xpath):', caseSensitive: false);
  static final _flags = RegExp(r'^\(\?([ims]+)\)');
  static final _jsPrefix = RegExp('@(web)?js:', caseSensitive: false);
  static final _jsReplacementLine = RegExp(r'^[ \t]*##', multiLine: true);
  static final _jsTagPattern = RegExp(
    r'<js>([\s\S]*?)</js>',
    caseSensitive: false,
  );
  static final _simpleJsonPathPattern = RegExp(
    r'^\$\.([A-Za-z0-9_$]+(?:\.[A-Za-z0-9_$]+)*)$',
  );
  // Keep escapes, quoted strings and recursive descent intact when
  // identifying bracket separators, filters and references to the root.
  static final _jsonPathToken = RegExp(
    r'''\\.|"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\.+(?=\[)|\[\s*\?|\$''',
  );
  static final _implicitJsonField = RegExp(r'\](?=[\w$\u0080-\uffff])');
  static final _jsonPathSeparator = RegExp(
    '${_jsonPathToken.pattern}|${_implicitJsonField.pattern}',
  );
  static final _groupOperator = RegExp(r'\|\||&&|%%');
  static final _jsonKeyPattern = RegExp(
    r'^[a-zA-Z0-9_]+(?:\.{1,2}[a-zA-Z0-9_]+|\.?\[(?:\*|-?\d+)\][a-zA-Z0-9_]*)*$',
  );
  static final _jsonPlaceholder = RegExp(
    r'\{(\$\.{1,2}[a-zA-Z0-9_$]+(?:\.[a-zA-Z0-9_$]+|\.?\[(?:\*|-?\d+)\][a-zA-Z0-9_$]*)*)\}',
  );
  static final Map<String, JsonPath> _jsonPathCache = <String, JsonPath>{};

  static const _jsonCacheMaxLength = 8192;
  String? _lastJsonSource;
  Object? _lastJsonValue;

  // Several independent selectors usually read the same immutable response.
  // Limit retention to one small document. Selector chains never mutate it.
  String? _lastSource;
  dom.Document? _lastDocument;
  static final _tableFragment = RegExp(
    r'^\s*<(tr|td|th|thead|tbody|tfoot|caption|colgroup|col)(?:\s|>)',
    caseSensitive: false,
  );

  dom.Document _documentFor(String source) {
    if (source == _lastSource) return _lastDocument!;
    // Book/TOC rows are passed between rules as outer HTML. A document
    // parser outside a table silently drops tr/td tags and their attributes.
    final tag = _tableFragment.firstMatch(source)?[1]?.toLowerCase();
    final dom.Document document;
    if (tag == null) {
      document = html_parser.parse(source);
    } else {
      final container = switch (tag) {
        'td' || 'th' => 'tr',
        'tr' => 'tbody',
        'col' => 'colgroup',
        _ => 'table',
      };
      final fragment = html_parser.parseFragment(source, container: container);
      document = html_parser.parse('');
      document.body!.nodes.addAll(fragment.nodes.toList());
    }
    if (source.length <= 256 * 1024) {
      _lastSource = source;
      _lastDocument = document;
    }
    return document;
  }

  /// Regular-expression rows retain their numbered captures as a list.
  /// Other rows are HTML or JSON strings. The book service retains original
  /// HTML nodes until [bindRow] prepares the individual field context.
  Future<List<Object>> evalElements(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    bool retainNodes = false,
  }) async {
    final current = await _evalElementRule(
      rawRule,
      content,
      ctx,
      single: false,
      retainNodes: retainNodes,
    );
    if (current is List) {
      return <Object>[
        for (final item in current)
          if (item is dom.Element || item is List<String>)
            item
          else if (item is Map || item is List)
            jsonEncode(item)
          else if (item != null && item.toString().isNotEmpty)
            item.toString(),
      ];
    }
    if (current == null) return const [];
    final s = current.toString();
    return s.isEmpty ? const [] : [s];
  }

  // A volume title is usually shared by hundreds of chapters. Retain one
  // small selector result per ancestor only for the lifetime of its DOM.
  final _ancestorSelections =
      Expando<({String selector, List<dom.Element> matches})>();

  List<dom.Element> _selectRowNodes(dom.Element root, String selector) {
    final cached = _ancestorSelections[root];
    if (cached != null && cached.selector == selector) return cached.matches;
    final matches = _queryAllIncludingSelf(root, selector);
    if (matches.length <= 64 && selector.length <= 256) {
      _ancestorSelections[root] = (selector: selector, matches: matches);
    }
    return matches;
  }

  /// A Jsoup row still belongs to its original document. Keep node handles
  /// local to the row so identical markup in two volumes has distinct parents.
  /// Ordinary field selectors and string scripts continue to use outer HTML.
  Object bindRow(Object item, LegadoJsContext ctx) {
    ctx.rowElement = null;
    if (item is! dom.Element) return item;
    final html = item.outerHtml;
    ctx.rowElement = (html: html, read: _nodeReader(item, rowHtml: html));
    return html;
  }

  LegadoNodeReader _nodeReader(dom.Node root, {String? rowHtml}) {
    late final nodes = <dom.Node>[root];
    late final ids = Map<dom.Node, int>.identity()..[root] = 0;
    int handle(dom.Node node) => ids.putIfAbsent(node, () {
      nodes.add(node);
      return nodes.length - 1;
    });

    return (int id, String method, String argument) {
      final node = nodes.elementAtOrNull(id);
      if (node is dom.Document) {
        final html = node.documentElement;
        return switch (method) {
          'body' => node.body == null ? null : handle(node.body!),
          'head' => node.head == null ? null : handle(node.head!),
          'html' || 'outerHtml' => node.outerHtml,
          'text' => html == null ? '' : _jsoupText(html),
          'select' =>
            html == null
                ? const <int>[]
                : _queryAllIncludingSelf(html, argument).map(handle).toList(),
          _ => null,
        };
      }
      if (node is! dom.Element) return null;
      if (method == 'parents') {
        return [for (var p = node.parent; p != null; p = p.parent) handle(p)];
      }
      if (method == 'remove' && root is dom.Document) {
        node.remove();
        return null;
      }
      return switch (method) {
        'parent' => node.parentNode == null ? null : handle(node.parentNode!),
        'select' =>
          (id == 0 || root is dom.Document
                  ? _queryAllIncludingSelf(node, argument)
                  : _selectRowNodes(node, argument))
              .map(handle)
              .toList(),
        'text' => _jsoupText(node),
        'html' => node.innerHtml,
        'outerHtml' => id == 0 && rowHtml != null ? rowHtml : node.outerHtml,
        'attr' => node.attributes[argument.toLowerCase()],
        _ => null,
      };
    };
  }

  /// BookInfo.init selects a new document. Keep JSON/JS objects, regex
  /// captures and the markup of all matching containers for the next rule.
  Future<Object> evalElement(
    String rawRule, {
    required Object content,
    required LegadoJsContext ctx,
  }) async {
    return await _evalElementRule(rawRule, content, ctx, single: true) ?? '';
  }

  Future<dynamic> _evalElementRule(
    String rawRule,
    dynamic content,
    LegadoJsContext ctx, {
    required bool single,
    bool retainNodes = false,
  }) async {
    final trimmed = rawRule.trim();
    if (trimmed.isEmpty) return single ? content : const [];

    final ruleBody = hasPutRules(trimmed)
        ? await applyPutRules(trimmed, content: content, ctx: ctx)
        : trimmed;
    if (ruleBody.isEmpty) return single ? content : const [];

    // Handle leading/chained `<js>...</js>` or `@js:`
    final segments = _splitJsSegments(ruleBody);
    dynamic current = content;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isJs) {
        ctx.result = current;
        current = await _evalRuleScript(
          seg.text,
          ctx,
          content,
          web: seg.web
              ? (single ? _RuleTarget.element : _RuleTarget.elements)
              : null,
        );
      } else if (single) {
        final raw = current is String ? current : jsonEncode(current);
        final data = _queryData(seg.text, raw, true);
        if (data != null) {
          current = data.value;
        } else {
          final nodes = _evalElementsNoJs(seg.text, current, ctx.baseUrl);
          current = nodes.join('\n');
        }
      } else {
        final isLast = i == segments.length - 1;
        final items = _evalElementsNoJs(
          seg.text,
          current,
          ctx.baseUrl,
          retainNodes: isLast && retainNodes,
        );
        current = isLast ? items : (items.length == 1 ? items.first : items);
      }
    }

    return current;
  }

  /// Evaluate a Legado rule returning a single resolved string (or URL if
  /// [isUrl] is true).
  Future<String> evalString(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    Object? ruleContent,
    bool isUrl = false,
  }) async {
    final value = await _stringValue(
      rawRule,
      content: content,
      ctx: ctx,
      ruleContent: ruleContent,
      isUrl: isUrl,
    );
    return isUrl ? _ruleUrl(ctx.baseUrl, value) : value;
  }

  /// Chapter metadata rules can inspect the original href, even for a
  /// volume heading whose link must never be fetched.
  Future<String> evalChapterUrl(
    String rule, {
    required dynamic content,
    required LegadoJsContext ctx,
  }) async {
    final raw = await _stringValue(
      rule,
      content: content,
      ctx: ctx,
      isUrl: true,
    );
    ctx.chapter['url'] = raw;
    return _ruleUrl(ctx.baseUrl, raw);
  }

  Future<String> _stringValue(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    Object? ruleContent,
    required bool isUrl,
  }) async {
    final trimmed = rawRule.trim();
    if (trimmed.isEmpty) return '';

    if (_simpleJsonPathPattern.hasMatch(trimmed)) {
      final rawJson = content is String ? content : jsonEncode(content);
      final values = _evalJsonPath(rawJson, trimmed, asElements: true);
      return _scalar(values, isUrl).trim();
    }

    final ruleBody = hasPutRules(trimmed)
        ? await applyPutRules(trimmed, content: content, ctx: ctx)
        : trimmed;
    if (ruleBody.isEmpty) return '';

    final segments = _splitJsSegments(ruleBody);
    dynamic current = content;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isJs) {
        ctx.result = current;
        var jsCode = seg.text;
        if (jsCode.contains('{{@@') && jsCode.contains('}}')) {
          jsCode = jsCode.replaceAllMapped(RegExp(r'\{\{@@([^}]+)\}\}'), (m) {
            final rule = '@@${(m.group(1) ?? '').trim()}';
            final val = evalStringSync(
              rule,
              content: current?.toString() ?? '',
              baseUrl: ctx.baseUrl,
              ctx: ctx,
            );
            return val.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
          });
        }
        current = await _evalRuleScript(
          jsCode,
          ctx,
          ruleContent ?? content,
          web: seg.web ? _RuleTarget.string : null,
        );
      } else {
        final nextIsJs = i + 1 < segments.length && segments[i + 1].isJs;
        final List<String> list;
        if (seg.text.contains('{{') && seg.text.contains('}}')) {
          final resolved = await _resolveTemplateBraces(
            seg.text,
            content: current,
            ctx: ctx,
            ruleContent: ruleContent ?? content,
            flattenJson: !nextIsJs,
            mode: isUrl ? _StringMode.url : _StringMode.text,
          );
          if (resolved is String) {
            current = resolved;
            continue;
          }
          list = resolved as List<String>;
        } else {
          list = _evalStringListNoJs(
            seg.text,
            current,
            ctx.variables,
            variable: ctx.getVariable,
            chapterTitle: ctx.chapterTitle,
            flattenJson: !nextIsJs,
            mode: isUrl ? _StringMode.url : _StringMode.text,
          );
        }
        // A single HTML URL uses Jsoup.getString0 even before a script.
        // Pagination uses evalStringList and still passes the entire list.
        final htmlLink =
            isUrl && current is String && current.trimLeft().startsWith('<');
        current =
            (nextIsJs &&
                !htmlLink &&
                (list.length > 1 || seg.text.contains('&&')))
            ? list
            : _scalar(list, isUrl);
      }
    }

    return current == null ? '' : current.toString().trim();
  }

  // Legado uses getString0 for a single link. A list page often links the
  // cover and title separately. A newline between them is not a usable URL.
  static String _scalar(List<String> values, bool isUrl) =>
      isUrl ? values.firstOrNull ?? '' : values.join('\n');

  // AnalyzeRule resolves links only after scripts and replacements. A raw
  // javascript: href can carry the arguments used to build a real address.
  static String _ruleUrl(String base, String value) {
    final link = value.trim();
    if (link.startsWith('javascript') &&
        Uri.tryParse(base.split(',').first)?.hasAuthority == true) {
      return '';
    }
    return LegadoHttpClient.resolveUrl(base, link);
  }

  static List<String> _ruleUrls(String base, List<String> values) => values
      .map((value) => _ruleUrl(base, value))
      .where((url) => url.isNotEmpty)
      .toSet()
      .toList(growable: false);

  /// Evaluate a Legado rule returning a list of strings (used for
  /// `nextTocUrl`, `nextContentUrl`, `java.getStringList`, etc.).
  Future<List<String>> evalStringList(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    bool isUrl = false,
  }) async {
    final trimmed = rawRule.trim();
    if (trimmed.isEmpty) return const [];

    final ruleBody = hasPutRules(trimmed)
        ? await applyPutRules(trimmed, content: content, ctx: ctx)
        : trimmed;
    if (ruleBody.isEmpty) return const [];

    final segments = _splitJsSegments(ruleBody);
    dynamic current = content;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isJs) {
        ctx.result = current;
        current = await _evalRuleScript(
          seg.text,
          ctx,
          content,
          web: seg.web ? _RuleTarget.strings : null,
        );
      } else if (seg.text.contains('{{') && seg.text.contains('}}')) {
        current = await _resolveTemplateBraces(
          seg.text,
          content: current,
          ctx: ctx,
          ruleContent: content,
        );
      } else {
        final list = _evalStringListNoJs(
          seg.text,
          current,
          ctx.variables,
          variable: ctx.getVariable,
          chapterTitle: ctx.chapterTitle,
        );
        current = list;
      }
    }

    List<String> out;
    if (current is List) {
      out = current
          .where((e) => e != null)
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
    } else if (current == null) {
      out = const [];
    } else {
      out = current
          .toString()
          .split('\n')
          .map((e) => e.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }

    return isUrl ? _ruleUrls(ctx.baseUrl, out) : out;
  }

  /// Synchronous rule evaluation used inside JS `java.getString(...)`.
  String evalStringSync(
    String rawRule, {
    required String content,
    required String baseUrl,
    Map<String, String> variables = const {},
    LegadoJsContext? ctx,
    bool isUrl = false,
  }) {
    final list = _evalStringListNoJs(
      rawRule.trim(),
      content,
      variables,
      variable: ctx?.getVariable,
      chapterTitle: ctx?.chapterTitle,
      mode: isUrl ? _StringMode.url : _StringMode.text,
    );
    final joined = _scalar(list, isUrl).trim();
    return isUrl && joined.isNotEmpty ? _ruleUrl(baseUrl, joined) : joined;
  }

  /// Synchronous list evaluation used inside JS `java.getStringList(...)`.
  List<String> evalStringListSync(
    String rawRule, {
    required String content,
    required String baseUrl,
    Map<String, String> variables = const {},
    LegadoJsContext? ctx,
    bool isUrl = false,
  }) {
    final values = _evalStringListNoJs(
      rawRule.trim(),
      content,
      variables,
      variable: ctx?.getVariable,
      chapterTitle: ctx?.chapterTitle,
    );
    return isUrl ? _ruleUrls(baseUrl, values) : values;
  }

  // ── Internal template / @put / JS splitting ───────────────────────────────

  Future<dynamic> _evalRuleScript(
    String code,
    LegadoJsContext ctx,
    Object? content, {
    _RuleTarget? web,
  }) async {
    Future<dynamic> execute(String script) async {
      script = LegadoJsEngine.bindFieldValues(
        script,
        content is List<String> && identical(ctx.result, content)
            ? content
            : null,
        (path) => _evalJsonPath(
          content is String ? content : jsonEncode(content),
          path,
          asElements: true,
        ).join('\n'),
      );
      if (web == null) return _js.eval(script, ctx, ruleContent: content);
      final value = await _js.evalWebRule(script, ctx, content);
      if (web == _RuleTarget.string) return value;
      Object? decoded;
      try {
        decoded = jsonDecode(value);
      } on FormatException {
        // getStringList also accepts plain newline-separated values.
      }
      return switch (web) {
        _RuleTarget.element => decoded is Map ? decoded : null,
        _RuleTarget.elements =>
          decoded is List && decoded.every((e) => e is Map) ? decoded : null,
        _ => decoded is List ? decoded : value,
      };
    }

    // Community rules use @js:##... or put the replacement on its own line.
    // Preserve inline ## inside JavaScript strings and nested selectors.
    final suffix = _jsReplacementLine.firstMatch(code);
    if (suffix == null) return execute(code);
    final script = code.substring(0, suffix.start).trimRight();
    final result = script.isEmpty ? ctx.result : await execute(script);
    final (_, op) = _splitRegexSuffix(
      code.substring(suffix.start),
      chapterTitle: ctx.chapterTitle,
    );
    if (op == null || result == null) return result;
    if (result is List) {
      return [
        for (final item in result)
          if (item != null) _applyRegexOp(item.toString(), op),
      ];
    }
    return _applyRegexOp(result.toString(), op);
  }

  Future<Object> _resolveTemplateBraces(
    String template, {
    required dynamic content,
    required LegadoJsContext ctx,
    Object? ruleContent,
    bool flattenJson = true,
    _StringMode mode = _StringMode.list,
  }) async {
    // AnalyzeRule switches to literal mode for a template in the selector,
    // but keeps the selector's original mode for a template after ##.
    if (!template.contains('##')) {
      return _interpolate(template, content, ctx, ruleContent);
    }
    final (main, op) = _splitRegexSuffix(
      template,
      chapterTitle: ctx.chapterTitle,
    );
    // Parse operators before interpolating. A stored book name may contain
    // ## or && and must never become a new rule or selector.
    final resolved = op == null
        ? null
        : _RegexOp(
            pattern: await _interpolate(op.pattern, content, ctx, ruleContent),
            replacement: await _interpolate(
              op.replacement,
              content,
              ctx,
              ruleContent,
              preserveTitle: true,
            ),
            firstOnly: op.firstOnly,
            chapterTitle: op.chapterTitle,
          );
    if (_templateBracePattern.hasMatch(main)) {
      final text = await _interpolate(main, content, ctx, ruleContent);
      return resolved == null ? text : _applyRegexOp(text, resolved);
    }
    if (main.isEmpty) {
      final text = content?.toString() ?? '';
      return resolved == null ? text : _applyRegexOp(text, resolved);
    }
    final values = _evalStringListNoJs(
      main,
      content,
      ctx.variables,
      variable: ctx.getVariable,
      chapterTitle: ctx.chapterTitle,
      flattenJson: flattenJson,
      mode: mode,
    );
    return resolved == null
        ? values
        : _replaceValues(values, main, resolved, mode);
  }

  Future<String> _interpolate(
    String template,
    dynamic content,
    LegadoJsContext ctx,
    Object? ruleContent, {
    bool preserveTitle = false,
  }) async {
    String variables(String text) => _expandGets(text, ctx.getVariable);
    final matches = _templateBracePattern
        .allMatches(template)
        .toList(growable: false);
    if (matches.isEmpty) return variables(template);
    final sb = StringBuffer();
    var last = 0;
    for (final m in matches) {
      sb.write(variables(template.substring(last, m.start)));
      final inner = (m.group(1) ?? '').trim();
      String replacement;
      if (preserveTitle && (inner == 'title' || inner == 'chapter.title')) {
        // Expand alongside $1 etc. once to keep backreferences in a chapter
        // title literal even when the rule itself contains capture groups.
        replacement = m[0]!;
      } else if (inner.startsWith('@get:')) {
        final key = inner
            .substring(5)
            .trim()
            .replaceAll('{', '')
            .replaceAll('}', '');
        replacement = ctx.getVariable(key);
      } else if (inner.startsWith('@@')) {
        replacement = await evalString(inner, content: content, ctx: ctx);
      } else if (inner.startsWith(r'$.') || inner.startsWith(r'$[')) {
        replacement = await evalString(
          inner,
          content: ruleContent ?? content,
          ctx: ctx,
        );
      } else if (inner.startsWith('@Json:') ||
          inner.startsWith('//') ||
          inner.startsWith('@XPath:') ||
          inner.startsWith('@css:')) {
        replacement = await evalString(inner, content: content, ctx: ctx);
      } else if (inner == 'key') {
        replacement = ctx.key;
      } else if (inner == 'page') {
        replacement = '${ctx.page}';
      } else if (inner == 'baseUrl') {
        replacement = ctx.baseUrl;
      } else if (ctx.variables.containsKey(inner)) {
        replacement = ctx.variables[inner]!;
      } else if (inner == 'title' || inner == 'chapter.title') {
        replacement = ctx.chapterTitle;
      } else {
        ctx.result = content;
        final val = await _js.eval(
          inner,
          ctx,
          ruleContent: ruleContent ?? content,
        );
        // AnalyzeRule.makeUpRule formats integral JS numbers just like
        // AnalyzeUrl. A string such as "3.0" must retain its spelling.
        replacement = val is double && val.isFinite && val % 1 == 0
            ? val.toStringAsFixed(0)
            : val?.toString() ?? '';
      }
      sb.write(replacement);
      last = m.end;
    }
    sb.write(variables(template.substring(last)));
    return sb.toString();
  }

  static bool hasPutRules(String rule) =>
      rule.contains('@') && rule.toLowerCase().contains('@put:');

  /// Apply assignments before evaluating the display value. A listing may
  /// omit the latter on a parse error, but cannot lose a URL dependency.
  Future<String> applyPutRules(
    String rule, {
    required dynamic content,
    required LegadoJsContext ctx,
  }) async {
    final puts = <String, String>{};
    final out = rule.replaceAllMapped(_putRulePattern, (m) {
      final body = m.group(1) ?? '';
      // AnalyzeRule first decodes a JSON object. Commas, colons, quotes and
      // braces inside a selector or a JS expression are part of that value.
      if (body.trimLeft().startsWith('"')) {
        try {
          final json = jsonDecode('{$body}') as Map<String, dynamic>;
          for (final entry in json.entries) {
            if (entry.key.isNotEmpty && entry.value is String) {
              puts[entry.key] = entry.value as String;
            }
          }
          return '';
        } on FormatException {
          // Older unquoted key/value pairs use the loose grammar below.
        }
      }
      for (final part in body.split(',')) {
        final idx = part.indexOf(':');
        if (idx > 0) {
          final k = part.substring(0, idx).trim().replaceAll('"', '');
          final v = part.substring(idx + 1).trim().replaceAll('"', '');
          if (k.isNotEmpty) puts[k] = v;
        }
      }
      return '';
    });
    for (final entry in puts.entries) {
      ctx.variables[entry.key] = await evalString(
        entry.value,
        content: content,
        ctx: ctx,
      );
    }
    return out.trim();
  }

  static List<_RuleSegment> _splitJsSegments(String rule) {
    final segments = <_RuleSegment>[];
    var rest = rule.trim();
    if (!_jsPrefix.hasMatch(rest) &&
        !(rest.contains('<') && rest.toLowerCase().contains('<js>'))) {
      return [_RuleSegment(rest)];
    }

    // First split any `<js>...</js>` blocks in order.
    if (_jsTagPattern.hasMatch(rest)) {
      var cursor = 0;
      for (final m in _jsTagPattern.allMatches(rest)) {
        final before = rest.substring(cursor, m.start).trim();
        if (before.isNotEmpty) {
          segments.addAll(_splitAtJs(before));
        }
        final jsBody = (m.group(1) ?? '').trim();
        if (jsBody.isNotEmpty) {
          segments.add(_RuleSegment(jsBody, isJs: true));
        }
        cursor = m.end;
      }
      final tail = rest.substring(cursor).trim();
      if (tail.isNotEmpty) {
        segments.addAll(_splitAtJs(tail));
      }
      return segments;
    }

    return _splitAtJs(rest);
  }

  static List<_RuleSegment> _splitAtJs(String rule) {
    final marker = _jsPrefix.firstMatch(rule);
    if (marker == null) return [_RuleSegment(rule)];
    final out = <_RuleSegment>[];
    final before = rule.substring(0, marker.start).trim();
    if (before.isNotEmpty) out.add(_RuleSegment(before));
    final jsCode = rule.substring(marker.end).trim();
    if (jsCode.isNotEmpty) {
      out.add(_RuleSegment(jsCode, isJs: true, web: marker[1] != null));
    }
    return out;
  }

  // ── Non-JS core rule evaluation (combinators, XPath, JSONPath, CSS, Regex) ─

  static String _normalizeMode(String rule) {
    if (rule.startsWith('@@')) return rule.substring(2).trimLeft();
    if (!rule.startsWith('@')) return rule;
    return rule.replaceFirstMapped(
      _mode,
      (m) => switch (m[1]!.toLowerCase()) {
        'css' => '@css:',
        'json' => '@Json:',
        _ => '@XPath:',
      },
    );
  }

  // AnalyzeByJSoup determines CSS mode before splitting alternatives.
  // Later branches may omit the prefix, but are still explicit selectors.
  static bool _cssGroup(String rule) =>
      rule.startsWith('@') &&
      _mode.firstMatch(rule)?[1]?.toLowerCase() == 'css';

  // Java Pattern's horizontal spaces include U+180E and exclude line breaks.
  // Dart otherwise accepts \h and \H as the literal letters h and H.
  static const _horizontal =
      r'\t \u00a0\u1680\u180e\u2000-\u200a\u202f\u205f\u3000';
  static const _nonHorizontal =
      r'\u0000-\u0008\u000a-\u001f\u0021-\u009f\u00a1-\u167f'
      r'\u1681-\u180d\u180f-\u1fff\u200b-\u202e\u2030-\u205e'
      r'\u2060-\u2fff\u3001-\uffff';
  static final _escapeOrBracket = RegExp(r'\\[\s\S]|[\[\]]');

  static String _javaSpaces(String pattern) {
    if (!pattern.contains(r'\h') && !pattern.contains(r'\H')) return pattern;
    var inClass = false;
    return pattern.replaceAllMapped(_escapeOrBracket, (match) {
      final token = match[0]!;
      if (token == '[') inClass = true;
      if (token == ']') inClass = false;
      return switch (token) {
        r'\h' => inClass ? _horizontal : '[$_horizontal]',
        r'\H' => inClass ? _nonHorizontal : '[^$_horizontal]',
        _ => token,
      };
    });
  }

  static RegExp _compile(String pattern, {bool multiLine = false}) {
    final flags = _flags.firstMatch(pattern);
    final modes = flags?[1] ?? '';
    return RegExp(
      _javaSpaces(flags == null ? pattern : pattern.substring(flags.end)),
      caseSensitive: !modes.contains('i'),
      multiLine: multiLine || modes.contains('m'),
      dotAll: modes.contains('s'),
    );
  }

  static List<List<String>> _regexRows(String pattern, dynamic content) {
    var input = content is String ? content : jsonEncode(content);
    // In an all-in-one regex, && narrows the input for the next expression.
    final stages = _splitTopLevel(
      pattern,
      '&&',
    ).where((s) => s.isNotEmpty).toList();
    for (var i = 0; i < stages.length; i++) {
      final matches = _compile(stages[i]).allMatches(input);
      if (i == stages.length - 1) {
        return [
          for (final match in matches)
            [
              for (var group = 0; group <= match.groupCount; group++)
                match[group] ?? '',
            ],
        ];
      }
      input = matches.map((match) => match[0]!).join();
      if (input.isEmpty) break;
    }
    return const [];
  }

  static List<T> _combine<T>(
    String expression,
    List<T> Function(String, bool hasFallback) evaluate, {
    bool Function(String)? keepEmptyGroup,
    bool hasFallback = false,
    bool acceptBlankItems = false,
  }) {
    // A replacement-only rule can itself contain a literal &&, || or %%.
    if (expression.startsWith('##')) return evaluate(expression, hasFallback);
    for (final op in const ['||', '&&', '%%']) {
      if (!expression.contains(op)) continue;
      final branches = _splitTopLevel(expression, op);
      if (branches.length < 2) continue;
      List<T> read(String branch, {bool more = false}) => _combine(
        branch,
        evaluate,
        keepEmptyGroup: keepEmptyGroup,
        hasFallback: more || hasFallback,
        acceptBlankItems: acceptBlankItems,
      );
      if (op == '||') {
        _InvalidElementIndex? invalid;
        for (final (i, branch) in branches.indexed) {
          try {
            final values = read(branch, more: i + 1 < branches.length);
            if (acceptBlankItems
                ? values.isNotEmpty
                : values.any((v) => v is! String || v.trim().isNotEmpty)) {
              return values;
            }
          } on _InvalidElementIndex catch (error) {
            invalid = error;
          }
        }
        if (invalid != null) throw invalid;
        return <T>[];
      }
      final groups = branches.map(read);
      if (op == '&&') return groups.expand((items) => items).toList();
      // Only Jsoup getElements keeps an empty first selector. All string
      // lists and the XPath/JSONPath engines skip empty groups before %%.
      final keepEmpty = keepEmptyGroup?.call(branches.first) ?? false;
      return _interleave(
        groups.where((g) => keepEmpty || g.isNotEmpty).toList(),
      );
    }
    return evaluate(expression, hasFallback);
  }

  List<Object> _evalElementsNoJs(
    String rule,
    dynamic content,
    String baseUrl, {
    bool retainNodes = false,
  }) {
    final r = rule.trim();
    if (r.isEmpty) return const [];
    final reverse = r.startsWith('-') && !r.startsWith('--');
    final body = (reverse ? r.substring(1).trim() : r).replaceFirst(
      RegExp(r'^\+'),
      '',
    );
    final cssGroup = _cssGroup(body);
    final result = body.startsWith(':')
        ? _regexRows(body.substring(1), content)
        : _combine<Object>(
            body,
            (part, hasFallback) => _evalElementsSingle(
              _normalizeMode(part),
              content,
              baseUrl,
              listFallback: hasFallback,
              retainNodes: retainNodes,
              cssGroup: cssGroup,
              forceDefault: body.startsWith('@@') || part.startsWith('@@'),
            ),
            keepEmptyGroup: (first) {
              if (body.startsWith('@@') || first.startsWith('@@')) return true;
              final mode = _normalizeMode(first);
              return !mode.startsWith('/') &&
                  !mode.startsWith('@XPath:') &&
                  !mode.startsWith('@Json:') &&
                  !mode.startsWith(r'$.') &&
                  !mode.startsWith(r'$[') &&
                  !_looksLikeJsonKey(
                    content is String ? content : jsonEncode(content),
                    mode,
                  );
            },
          );
    return reverse ? result.reversed.toList(growable: false) : result;
  }

  List<Object> _evalElementsSingle(
    String rule,
    dynamic content,
    String baseUrl, {
    bool listFallback = false,
    bool retainNodes = false,
    required bool cssGroup,
    required bool forceDefault,
  }) {
    final r = rule.trim();
    if (r.isEmpty) return const [];
    final rawStr = content is String ? content : jsonEncode(content);

    // 1. JSONPath (`$.` / `@Json:`)
    if (!forceDefault &&
        (r.startsWith(r'$.') ||
            r.startsWith(r'$[') ||
            r.startsWith('@Json:'))) {
      final expr = r.startsWith('@Json:') ? r.substring(6).trim() : r;
      final normalized = expr.startsWith(r'$') ? expr : '\$.$expr';
      return _evalJsonPath(
        rawStr,
        normalized,
        asElements: true,
        listFallback: listFallback,
      );
    }

    // On JSON input, Legado also accepts unprefixed collection paths,
    // including nested arrays such as volumes[*].chapters[*].
    if (!forceDefault && !cssGroup && _looksLikeJsonKey(rawStr, r)) {
      return _evalJsonPath(
        rawStr,
        '\$.$r',
        asElements: true,
        listFallback: listFallback,
      );
    }

    // 2. XPath (`//` / `@XPath:`)
    if (!forceDefault && (r.startsWith('/') || r.startsWith('@XPath:'))) {
      final expr = r.startsWith('@XPath:') ? r.substring(7).trim() : r;
      return _evalXPath(rawStr, expr, asElements: true);
    }

    // 3. CSS (`@css:`) or Legado default shorthand
    final explicitCss = r.startsWith('@css:');
    final cssRule = explicitCss ? r.substring(5).trim() : r;
    final (selPart, regexOp) = _splitRegexSuffix(cssRule);
    final doc = _documentFor(rawStr);
    final nodes = _selectNodesByLegadoChain(
      doc,
      selPart,
      explicitCss: explicitCss || cssGroup,
    );
    if (retainNodes && regexOp == null) return nodes;
    var out = nodes.map((n) => n.outerHtml).toList(growable: false);
    if (regexOp != null) {
      out = out
          .map((s) => _applyRegexOp(s, regexOp))
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    }
    return out;
  }

  List<String> _evalStringListNoJs(
    String rule,
    dynamic content,
    Map<String, String> variables, {
    String Function(String)? variable,
    String? chapterTitle,
    bool flattenJson = true,
    _StringMode mode = _StringMode.list,
  }) {
    final r = rule.trim();
    if (r.isEmpty) return const [];

    String lookup(String key) => variable?.call(key) ?? variables[key] ?? '';
    // AnalyzeRule separates the replacement before selecting and combining
    // values. A replacement cannot select a fallback or introduce a branch.
    final (main, op) = _splitRegexSuffix(
      r,
      chapterTitle: chapterTitle,
      lookup: lookup,
    );
    final cssGroup = _cssGroup(main);
    final values = _combine<String>(main, (part, _) {
      final normalized = _normalizeMode(part);
      if (normalized.isEmpty && main.isNotEmpty) return const [];
      return _evalStringListSingle(
        normalized,
        content,
        cssGroup: cssGroup,
        forceDefault: main.startsWith('@@') || part.startsWith('@@'),
        lookup: lookup,
        flattenJson: flattenJson,
        singleUrl: mode == _StringMode.url,
      );
    });
    return op == null ? values : _replaceValues(values, main, op, mode);
  }

  List<String> _evalStringListSingle(
    String rule,
    dynamic content, {
    required bool cssGroup,
    required bool forceDefault,
    required String Function(String) lookup,
    required bool flattenJson,
    required bool singleUrl,
  }) {
    final mainRule = rule.trim();
    final groups = content is List<String> ? content : null;
    final rawStr =
        groups?.firstOrNull ??
        (content is String ? content : jsonEncode(content));

    List<String> rawValues;
    if (mainRule.isEmpty) {
      rawValues = [rawStr];
    } else if (mainRule.contains('@') && _getRulePattern.hasMatch(mainRule)) {
      // AnalyzeRule treats a selector containing @get:{...} as a literal
      // template. Split operators before inserting the stored values.
      final value = _expandGets(mainRule, lookup);
      rawValues = value.isEmpty ? const [] : [value];
    } else if (mainRule.startsWith('@get:')) {
      final value = lookup(mainRule.substring(5).trim());
      rawValues = value.isEmpty ? const [] : [value];
    } else if (groups != null && _captureRef.hasMatch(mainRule)) {
      // Only expand the selector here. Backreferences in a ## replacement
      // belong to that replacement's own match.
      rawValues = [
        mainRule.replaceAllMapped(_captureRef, (match) {
          final index = int.parse(match[1]!);
          return index < groups.length ? groups[index] : '';
        }),
      ];
    } else if (!forceDefault &&
        mainRule.contains(r'{$.') &&
        _jsonPlaceholder.hasMatch(mainRule) &&
        (rawStr.trimLeft().startsWith('{') ||
            rawStr.trimLeft().startsWith('['))) {
      // JSONPath interpolation is scoped to this row. Preserve surrounding
      // URL options and never interpret the substituted value as a selector.
      final template = mainRule.startsWith('@Json:')
          ? mainRule.substring(6).trim()
          : mainRule;
      rawValues = [
        template.replaceAllMapped(
          _jsonPlaceholder,
          (match) =>
              _evalJsonPath(rawStr, match[1]!, asElements: false).join('\n'),
        ),
      ];
    } else if (!forceDefault &&
        (mainRule.startsWith(r'$.') ||
            mainRule.startsWith(r'$[') ||
            mainRule.startsWith('@Json:'))) {
      final expr = mainRule.startsWith('@Json:')
          ? mainRule.substring(6).trim()
          : mainRule;
      final normalized = expr.startsWith(r'$') ? expr : '\$.$expr';
      // Pagination rules can point at the array itself (`$.pages`) as well
      // as its elements (`$.pages[*]`). Resolve every URL independently.
      rawValues = _evalJsonPath(rawStr, normalized, asElements: flattenJson);
    } else if (!forceDefault &&
        (mainRule.startsWith('/') || mainRule.startsWith('@XPath:'))) {
      final expr = mainRule.startsWith('@XPath:')
          ? mainRule.substring(7).trim()
          : mainRule;
      rawValues = _evalXPath(rawStr, expr, asElements: false);
    } else if (!forceDefault &&
        !cssGroup &&
        _looksLikeJsonKey(rawStr, mainRule)) {
      rawValues = _evalJsonPath(
        rawStr,
        '\$.$mainRule',
        asElements: flattenJson,
      );
    } else {
      rawValues = _evalCssOrShorthandValue(
        rawStr,
        mainRule,
        cssGroup: cssGroup,
      );
      // getString0 chooses the first link before a replacement can erase it.
      if (singleUrl && rawValues.length > 1) rawValues = [rawValues.first];
    }

    return rawValues;
  }

  static List<String> _replaceValues(
    List<String> rawValues,
    String mainRule,
    _RegexOp regexOp,
    _StringMode mode,
  ) {
    // Jsoup pretty-prints block boundaries before applying ##. Keep a
    // line-scoped replacement from consuming the rest of a minified page.
    if (mainRule.toLowerCase().endsWith('@html')) {
      rawValues = [
        for (final html in rawValues)
          html.replaceAllMapped(_htmlBreak, (m) {
            if (m[1] == '/') return '${m[0]}\n';
            final tag = m[2]!.toLowerCase();
            if (tag == 'br' || tag == 'hr') return '\n${m[0]}\n';
            return '\n${m[0]}';
          }).trim(),
      ];
    }
    // getString joins the selection before replacement. getString0 chooses
    // the first URL even when replacing it will produce an empty string.
    if (mode != _StringMode.list && rawValues.length > 1) {
      rawValues = [_scalar(rawValues, mode == _StringMode.url)];
    }
    return rawValues
        .map((s) => _applyRegexOp(s, regexOp))
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }

  static bool _looksLikeJsonKey(String rawStr, String rule) {
    // AnalyzeRule uses isJson() before trying HTML shorthand. On a JSON
    // document tag, class and id are ordinary property names.
    final t = rawStr.trim();
    if (!(t.startsWith('{') && t.endsWith('}')) &&
        !(t.startsWith('[') && t.endsWith(']'))) {
      return false;
    }
    // Jayway prefixes unqualified paths with "$.", so a leading .[?()]
    // starts a recursive filter. Only route it here for JSON documents.
    return rule.startsWith('.[?') || _jsonKeyPattern.hasMatch(rule);
  }

  // ── JSONPath ─────────────────────────────────────────────────────────────

  // getElement preserves JSON object types, including the distinction
  // between a single row and a one-row wildcard result. Only HTML selections
  // should acquire Jsoup methods when crossing the script bridge.
  ({Object? value})? _queryData(String rule, String raw, bool single) {
    if (rule.startsWith('@@')) return null;
    if (rule.startsWith(':')) {
      final rows = _regexRows(rule.substring(1), raw);
      return (value: single ? rows.firstOrNull : rows);
    }
    final mode = _normalizeMode(rule);
    final first = single ? mode : mode.split(_groupOperator).first.trimRight();
    if (!mode.startsWith(r'$.') &&
        !mode.startsWith(r'$[') &&
        !mode.startsWith('@Json:') &&
        !_looksLikeJsonKey(raw, first)) {
      return null;
    }

    Object? read(String part) {
      final expr = part.startsWith('@Json:') ? part.substring(6).trim() : part;
      final path = expr.startsWith(r'$') ? expr : '\$.$expr';
      final values = _readJsonPath(raw, path);
      return values.length > 1 || _indefinitePath(path)
          ? values
          : values.firstOrNull;
    }

    if (single) return (value: read(mode));
    final rows = _combine<Object?>(mode, (part, _) {
      final value = read(part);
      return value is List ? value : const [];
    }, acceptBlankItems: true);
    return (value: rows);
  }

  dynamic _decodeJsonCached(String rawJson) {
    if (identical(rawJson, _lastJsonSource)) return _lastJsonValue;
    final decoded = jsonDecode(rawJson);
    if (rawJson.length <= _jsonCacheMaxLength) {
      _lastJsonSource = rawJson;
      _lastJsonValue = decoded;
    }
    return decoded;
  }

  List<String> _evalJsonPath(
    String rawJson,
    String expr, {
    required bool asElements,
    bool listFallback = false,
  }) {
    final values = _readJsonPath(rawJson, expr);
    if (values.isEmpty) return const [];
    if (values.length == 1) {
      // A definite object (e.g. $.data) is not a list. Let the next list
      // rule try its nested array. A wildcard with one row is still a list.
      if (listFallback && values.first is Map && !_indefinitePath(expr)) {
        return const [];
      }
      return _jsonValuesToStrings(values.first, asElements: asElements);
    }
    return [
      for (final value in values)
        ..._jsonValuesToStrings(value, asElements: asElements),
    ];
  }

  // Jayway returns arrays for indefinite paths, even for zero or one hit.
  static bool _indefinitePath(String path) {
    String? quote;
    for (var i = 0; i < path.length; i++) {
      final c = path[i];
      if (c == r'\') {
        i++;
      } else if (quote != null) {
        if (c == quote) quote = null;
      } else if (c == '"' || c == "'") {
        quote = c;
      } else if ('*?:,'.contains(c) || path.startsWith('..', i)) {
        return true;
      }
    }
    return false;
  }

  List<Object?> _readJsonPath(String rawJson, String expr) {
    dynamic decoded;
    try {
      decoded = _decodeJsonCached(rawJson);
    } catch (_) {
      return const [];
    }
    final simple = _simpleJsonPathPattern.firstMatch(expr);
    if (simple != null) {
      Object? value = decoded;
      for (final key in simple.group(1)!.split('.')) {
        if (value is! Map || !value.containsKey(key)) return const [];
        value = value[key];
      }
      return [value];
    }
    // Jayway accepts both page.[*].image and page[*]image. Quoted keys
    // and predicate values must keep their original spelling.
    if (expr.contains('.[') || _implicitJsonField.hasMatch(expr)) {
      expr = expr.replaceAllMapped(
        _jsonPathSeparator,
        (match) => switch (match[0]) {
          '.' => '',
          ']' => '].',
          _ => match[0]!,
        },
      );
    }
    try {
      if (expr.contains('?')) {
        final rows = _filterJsonObjects(decoded, expr);
        if (rows != null) return rows;
      }
      return _jsonPath(expr).readValues(decoded).toList();
    } catch (_) {
      return const [];
    }
  }

  static JsonPath _jsonPath(String expr) {
    final cached = _jsonPathCache[expr];
    if (cached != null) return cached;
    final path = JsonPath(expr);
    if (_jsonPathCache.length >= 256) _jsonPathCache.clear();
    return _jsonPathCache[expr] = path;
  }

  // Count brackets outside quoted names and strings. Nested predicates
  // belong to their surrounding filter, not to the outer path.
  static final _jsonFilterToken = RegExp('${_jsonPathToken.pattern}|\\[|\\]');
  static final _fieldPredicate = RegExp(
    r'''\s*\(\s*@\s*(?:\.[^.*\[(]|\[\s*['"])''',
  );

  // Jayway's scan visits matching objects in document order, including
  // the starting object. Filtering children first would reorder siblings.
  static void _collectJsonObjects(Object? value, List<Object?> rows) {
    if (value is Map) {
      rows.add(value);
      for (final child in value.values) {
        _collectJsonObjects(child, rows);
      }
    } else if (value is List) {
      for (final child in value) {
        _collectJsonObjects(child, rows);
      }
    }
  }

  // Jayway tests a map itself and each element of an array. json_path
  // tests the children of either, which would select unrelated nested rows.
  static List<Object?>? _filterJsonObjects(Object? document, String expr) {
    final filters = <({int start, int bracket})>[];
    var depth = 0;
    for (final token in _jsonFilterToken.allMatches(expr)) {
      if (expr[token.start] == '[') {
        if (depth == 0 && token[0]!.endsWith('?')) {
          final pos = token.start;
          final scan = pos >= 2 && expr.startsWith('..', pos - 2);
          if (!scan || _fieldPredicate.matchAsPrefix(expr, token.end) != null) {
            filters.add((start: scan ? pos - 2 : pos, bracket: pos));
          }
        }
        depth++;
      } else if (token[0] == ']') {
        depth--;
      }
    }
    if (filters.isEmpty) return null;
    var inputs = _jsonPath(
      expr.substring(0, filters.first.start),
    ).readValues(document).toList();
    for (final (i, filter) in filters.indexed) {
      final rows = <Object?>[];
      if (filter.start != filter.bracket) {
        _collectJsonObjects(inputs, rows);
      } else {
        if (filters.length == 1 && !inputs.any((item) => item is Map)) {
          return null;
        }
        for (final item in inputs) {
          if (item is Map) rows.add(item);
          if (item is List) rows.addAll(item);
        }
      }
      if (rows.isEmpty) return const [];
      // Evaluate up to the next filter, where the input can change from
      // array to object or vice versa. Absolute references always use the
      // original document, even after several such transitions.
      final end = filters.elementAtOrNull(i + 1)?.start ?? expr.length;
      final segment = expr
          .substring(filter.bracket, end)
          .replaceAllMapped(
            _jsonPathToken,
            (m) => m[0] == r'$' ? r'$.root' : m[0]!,
          );
      inputs = _jsonPath(
        r'$.rows' + segment,
      ).readValues({'rows': rows, 'root': document}).toList();
    }
    return inputs;
  }

  static List<String> _jsonValuesToStrings(
    Object? value, {
    required bool asElements,
  }) {
    if (value == null) return const [];
    if (asElements && value is List) {
      final out = <String>[];
      for (final item in value) {
        if (item == null) continue;
        out.add(item is Map || item is List ? jsonEncode(item) : '$item');
      }
      return out;
    }
    if (value is Map || value is List) return [jsonEncode(value)];
    return [value.toString()];
  }

  // ── XPath ────────────────────────────────────────────────────────────────

  List<String> _evalXPath(
    String rawHtml,
    String expr, {
    required bool asElements,
  }) {
    try {
      final doc = _documentFor(rawHtml);
      dom.Node root = doc.documentElement!;
      if (expr.startsWith('/') && !expr.startsWith('//')) {
        // Legado runs /child on the selected list row. Re-parsing its outer
        // HTML adds html/body parents which are not part of that row.
        final start = _documentPath.firstMatch(expr)?[1];
        if (start == 'html') {
          root = doc;
        } else if (start == null && doc.body?.children.length == 1) {
          root = doc.body!.children.first;
        }
      }
      final xp = HtmlXPath.node(root);
      // The Dart XPath adapter exposes element children only. Select the
      // parent first so /text() can return individual direct text nodes.
      const htmlSuffix = '/html()';
      const textSuffix = '/text()';
      if (expr.endsWith(textSuffix) && !expr.endsWith('//text()')) {
        final path = expr.substring(0, expr.length - textSuffix.length);
        final parents = path.isEmpty
            ? [root]
            : xp.query(path).nodes.map((n) => n.node);
        return parents
            .expand((node) => node.nodes.whereType<dom.Text>())
            .map((node) => node.data.trim())
            .where((text) => text.isNotEmpty)
            .toList(growable: false);
      }
      final innerHtml = !asElements && expr.endsWith(htmlSuffix);
      final query = xp.query(
        innerHtml ? expr.substring(0, expr.length - htmlSuffix.length) : expr,
      );
      if (innerHtml) {
        return query.nodes
            .map((n) => n.node)
            .whereType<dom.Element>()
            .map((node) => node.innerHtml.trim())
            .where((html) => html.isNotEmpty)
            .toList(growable: false);
      }
      if (asElements) {
        return query.nodes
            .map(
              (n) => n.node is dom.Element
                  ? (n.node as dom.Element).outerHtml
                  : (n.text ?? ''),
            )
            .where((s) => s.isNotEmpty)
            .toList(growable: false);
      }
      final attrs = query.attrs
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      if (attrs.isNotEmpty) return attrs;
      return query.nodes
          .map((n) => (n.text ?? '').trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  // ── CSS & Legado Shorthand (`class.foo.0@tag.a.0@text`) ──────────────────

  static final _attributeName = RegExp(r'^[a-zA-Z_][\w-]*$');
  static const _nodeExtractors = <String>{
    'text',
    'textnodes',
    'owntext',
    'html',
    'all',
  };
  static const _terminalExtractors = <String>{
    ..._nodeExtractors,
    'href',
    'src',
    'data-src',
    'data-original',
    'content',
    'title',
    'alt',
    'value',
  };

  List<String> _evalCssOrShorthandValue(
    String rawHtml,
    String expression, {
    required bool cssGroup,
  }) {
    final explicitCss = expression.startsWith('@css:');
    final rule = explicitCss ? expression.substring(5).trim() : expression;
    final doc = _documentFor(rawHtml);
    final parts = _splitTopLevel(
      rule,
      '@',
    ).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (parts.isEmpty) return const [];

    String extractor = 'text';
    List<String> selectorSteps;
    // A leading @ requests the selected row's own attribute, even when it
    // is absent. Bare names can also select tags if the row has no such key.
    final first = parts.first.toLowerCase();
    late final roots = _rootContentElements(doc);
    if (parts.length == 1 &&
        (_terminalExtractors.contains(first) ||
            !explicitCss &&
                _attributeName.hasMatch(first) &&
                (rule.trimLeft().startsWith('@') ||
                    roots.any((el) => el.attributes.containsKey(first))))) {
      extractor = parts[0];
      selectorSteps = const [];
    } else if (parts.length >= 2 &&
        (_terminalExtractors.contains(parts.last.toLowerCase()) ||
            !parts.last.contains('.') &&
                !parts.last.contains('#') &&
                !parts.last.contains(' ') &&
                !parts.last.contains('[') &&
                !parts.last.contains(':'))) {
      extractor = parts.last;
      selectorSteps = parts.sublist(0, parts.length - 1);
    } else {
      selectorSteps = parts;
    }

    final nodes = selectorSteps.isEmpty
        ? roots
        : _selectNodesByLegadoSteps(
            doc,
            selectorSteps,
            explicitCss: explicitCss || cssGroup,
          );

    final lower = extractor.toLowerCase();
    final values = nodes.map((el) => _extractFromElement(el, extractor));
    if (!_nodeExtractors.contains(lower)) {
      // Compare raw attributes before scripts see them. Jsoup drops blank
      // values but treats "x" and " x " as distinct.
      final attributes = values.where((s) => s.trim().isNotEmpty);
      return (nodes.length > 1 ? attributes.toSet() : attributes).toList(
        growable: false,
      );
    }
    final nonEmpty = values.where((s) => s.isNotEmpty);
    if (useLegadoOuterHtml && (lower == 'html' || lower == 'all')) {
      final markup = nonEmpty.join('\n');
      return markup.isEmpty ? const [] : [markup];
    }
    return nonEmpty.toList(growable: false);
  }

  List<dom.Element> _rootContentElements(dom.Document doc) {
    final body = doc.body;
    if (body == null) return const [];
    // Re-parsing a standalone meta/title row puts it into the synthetic head.
    if (body.nodes.isEmpty && doc.head?.children.length == 1) {
      return [doc.head!.children.first];
    }
    if (body.children.length == 1) return [body.children.first];
    return [body];
  }

  List<dom.Element> _selectNodesByLegadoChain(
    dom.Document doc,
    String chain, {
    required bool explicitCss,
  }) {
    final steps = _splitTopLevel(
      chain,
      '@',
    ).map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
    if (steps.isEmpty) return _rootContentElements(doc);
    return _selectNodesByLegadoSteps(doc, steps, explicitCss: explicitCss);
  }

  List<dom.Element> _selectNodesByLegadoSteps(
    dom.Document doc,
    List<String> steps, {
    required bool explicitCss,
  }) {
    // Explicit selectors on a page must see head and body. A serialized
    // search/TOC row still uses its own root for children and index rules.
    List<dom.Element> current = doc.head?.children.isNotEmpty == true
        ? [doc.documentElement!]
        : _rootContentElements(doc);
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (i == 0 &&
          (step == 'body' || step == 'tag.body' || step == 'tag.body.0')) {
        current = doc.body != null ? [doc.body!] : const [];
        continue;
      }
      if (i == 0 &&
          (step == 'html' || step == 'tag.html' || step == 'tag.html.0')) {
        current = doc.documentElement != null
            ? [doc.documentElement!]
            : const [];
        continue;
      }
      final next = <dom.Element>[];
      for (final root in current) {
        next.addAll(
          _selectStepFromRoot(
            root,
            step,
            explicitCss: explicitCss,
            document: i == 0,
          ),
        );
      }
      current = next;
      if (current.isEmpty) break;
    }
    return current;
  }

  static final _bracketIndices = RegExp(r'\[\s*(!?)\s*([-\d,: ]+)\]$');
  static final _legacyIndices = RegExp(r'\.(-?\d+(?::-?\d+)*)$');
  static final _excludedIndices = RegExp(r'!(-?\d+(?:[:,]-?\d+)*)$');
  static final _dottedShorthand = RegExp(
    r'^((?:class|tag|id)\.[a-zA-Z_][\w-]*)(?:\.[a-zA-Z_][\w-]*)+$',
  );

  // AnalyzeByJSoup indexes each parent separately. Ranges include both
  // endpoints, run in either direction and preserve the first occurrence
  // when a list names the same element more than once.
  static List<dom.Element> _selectIndices(
    List<dom.Element> items,
    String expression, {
    required bool exclude,
  }) {
    final count = items.length;
    if (count == 0) return const [];
    int offset(int value) => value < 0 ? count + value : value;
    final selected = <int>{};
    for (final entry in expression.split(',')) {
      final fields = entry.trim().split(':');
      if (fields.length == 1) {
        final value = int.tryParse(fields.first);
        if (value == null) return const [];
        final index = offset(value);
        if (index >= 0 && index < count) selected.add(index);
        continue;
      }
      if (fields.length > 3) return const [];
      final start = offset(int.tryParse(fields.first) ?? 0);
      final end = offset(int.tryParse(fields[1]) ?? -1);
      if ((start < 0 && end < 0) || (start >= count && end >= count)) continue;
      final first = start.clamp(0, count - 1);
      final last = end.clamp(0, count - 1);
      var step = fields.length == 3 ? int.tryParse(fields[2]) ?? 1 : 1;
      if (step <= 0) step = step <= -count ? 1 : count + step;
      final direction = first <= last ? 1 : -1;
      for (var i = 0; i <= (last - first).abs(); i += step) {
        selected.add(first + direction * i);
      }
    }
    return exclude
        ? [
            for (var i = 0; i < count; i++)
              if (!selected.contains(i)) items[i],
          ]
        : [for (final i in selected) items[i]];
  }

  List<dom.Element> _selectStepFromRoot(
    dom.Element root,
    String rawStep, {
    required bool explicitCss,
    bool document = false,
  }) {
    List<dom.Element> query(String selector) =>
        _queryAllIncludingSelf(root, selector, document: document);
    var step = rawStep.trim();
    final bracket = _bracketIndices.firstMatch(step);
    if (bracket != null) step = step.substring(0, bracket.start).trim();
    // Strip the index before dispatch so .0 and children.0 both select
    // the first direct child, just like children[0].
    final suffix =
        _legacyIndices.firstMatch(step) ?? _excludedIndices.firstMatch(step);
    if (suffix != null) step = step.substring(0, suffix.start).trim();
    // AnalyzeByJSoup reads the first shorthand argument, so tag.p.!-1
    // excludes the last paragraph just like tag.p!-1. Leave CSS alone.
    if (!explicitCss &&
        suffix != null &&
        suffix[0]!.startsWith('!') &&
        step.endsWith('.') &&
        step.indexOf('.') < step.length - 1 &&
        (step.startsWith('tag.') ||
            step.startsWith('class.') ||
            step.startsWith('id.'))) {
      step = step.substring(0, step.length - 1);
    }

    // Legado shorthand prefixes: `class.foo.0`, `tag.div.0`, `id.main`, `children`, `text.xxx`
    List<dom.Element> matched;
    if (step == 'children' || step.isEmpty) {
      matched = root.children.toList(growable: false);
    } else if (step.startsWith('class.')) {
      final clsSelector = step
          .substring(6)
          .trim()
          .split(RegExp(r'\s+'))
          .where((c) => c.isNotEmpty)
          .map((c) => '.$c')
          .join();
      matched = query(clsSelector);
    } else if (step.startsWith('tag.')) {
      final tag = step.substring(4).trim();
      // Jsoup getElementsByTag counts the context element before any
      // matching descendants. Keep the original node for later steps.
      matched = root.localName == tag.toLowerCase()
          ? [root, ...root.querySelectorAll(root.localName!)]
          : query(tag);
    } else if (step.startsWith('id.')) {
      matched = query('#${step.substring(3).trim()}');
    } else if (step.startsWith('text.')) {
      // Legado uses Jsoup getElementsContainingOwnText. The root itself
      // can be the only link in a fragment, and a child's text must not
      // make a wrapping link or container look like a match.
      final needle = step.substring(5).trim().toLowerCase();
      matched = [
        for (final element in [root, ...root.querySelectorAll('*')])
          if (_jsoupText(element, own: true).toLowerCase().contains(needle))
            element,
      ];
    } else {
      // An unescaped top-level ! is an index exclusion. The numeric form
      // was consumed above. Don't report a malformed rule as an empty page.
      if (step.contains('!') && _splitTopLevel(step, '!').length > 1) {
        throw const _InvalidElementIndex();
      }
      try {
        matched = query(step);
      } catch (_) {
        matched = const [];
      }
    }

    // AnalyzeByJSoup takes only the first argument of class, tag and id.
    // Keep exact compound matches, then try the single argument before
    // indexing (e.g. class.odd.tag.a.1 selects the second odd cell).
    if (matched.isEmpty && !explicitCss) {
      final shorthand = _dottedShorthand.firstMatch(step);
      if (shorthand != null) {
        matched = _selectStepFromRoot(root, shorthand[1]!, explicitCss: false);
      }
    }
    if (suffix != null) {
      matched = _selectIndices(
        matched,
        suffix[1]!.replaceAll(':', ','),
        exclude: suffix[0]!.startsWith('!'),
      );
    }
    if (bracket != null) {
      matched = _selectIndices(
        matched,
        bracket[2]!,
        exclude: bracket[1] == '!',
      );
    }

    return matched;
  }

  List<dom.Element> _queryAllIncludingSelf(
    dom.Element root,
    String selector, {
    bool document = false,
  }) {
    final s = selector.trim();
    if (s.isEmpty) return const [];
    // A trailing pseudo-class belongs only to its selector, not the entire
    // comma-separated group. Jsoup returns each node once in document order.
    if (s.contains(',') && (s.contains(':') || s.contains('='))) {
      final branches = _splitTopLevel(s, ',');
      if (branches.length > 1) {
        final matches = <dom.Element>{
          for (final branch in branches)
            ..._queryAllIncludingSelf(root, branch, document: document),
        };
        return [
          if (matches.contains(root)) root,
          ...root.querySelectorAll('*').where(matches.contains),
        ];
      }
    }
    if (_jsoupFilter.hasMatch(s) ||
        _nthChild.hasMatch(s) ||
        _hasAttributeFilter(s)) {
      final parts = _cssParts(s);
      if (parts.isEmpty) return const [];
      // Quoted literals can look like filters. Only recurse after removing one.
      if (parts.any((part) => part.filters.isNotEmpty)) {
        return _matchParts(root, parts, document: document);
      }
    }
    final edge = _edgeChild.firstMatch(s);
    if (edge != null) {
      final byParent = <dom.Element, dom.Element?>{};
      final position = edge[1]!.toLowerCase();
      final prefix = s.substring(0, edge.start);
      final css = prefix.isEmpty || RegExp(r'[\s>+~]$').hasMatch(prefix)
          ? '$prefix*'
          : prefix;
      return _queryAllIncludingSelf(root, css)
          .where((node) {
            final parent = node.parent;
            if (parent == null) return false;
            return byParent.putIfAbsent(parent, () {
                  final siblings = parent.children;
                  return switch (position) {
                    'first' => siblings.firstOrNull,
                    'last' => siblings.lastOrNull,
                    _ => siblings.singleOrNull,
                  };
                }) ==
                node;
          })
          .toList(growable: false);
    }
    // Jsoup accepts [property=og:description]. package:html requires quotes.
    // Wait until after :contains and ~= so their arguments remain untouched.
    final css = s.contains(':') && s.contains('[')
        ? s.replaceAllMapped(
            _colonAttribute,
            (m) => m[1] == null ? m[0]! : '${m[1]}"${m[2]}"${m[3]}',
          )
        : s;
    final found = root.querySelectorAll(css);
    // Jsoup visits the root first. Avoid cloning the subtree for simple selectors.
    if (s == '*' ||
        root.localName == s.toLowerCase() ||
        (s.startsWith('.') && root.classes.contains(s.substring(1))) ||
        (s.startsWith('#') && root.id == s.substring(1))) {
      return [root, ...found];
    }
    if (_simpleSelector.hasMatch(s)) return found;
    final copy = root.clone(s.contains(':empty'));
    final wrapper = dom.Element.tag('div')..append(copy);
    return wrapper.querySelector(css) == copy ? [root, ...found] : found;
  }

  /// Keep quoted values, escapes and nested selectors intact. Relative
  /// selectors in :has need every combinator, including a leading '>'.
  List<_CssPart> _cssParts(String selector, {bool relative = false}) {
    final parts = <_CssPart>[];
    final css = StringBuffer();
    var filters = <_CssFilter>[];
    var relation = '';
    var start = 0;
    var depth = 0;
    void endFilter(int end) {
      // A tag after a pseudo-class is an additional constraint. Joining
      // the surrounding text would incorrectly turn li:lt(2)nk into link.
      final tag = _cssTag.matchAsPrefix(selector, end);
      if (tag != null) {
        final name = tag[0]!.toLowerCase();
        filters.add(
          (_, nodes, _) => nodes.where((e) => e.localName == name).toList(),
        );
      }
      start = tag?.end ?? end;
    }

    void finishPart(int end) {
      css.write(selector.substring(start, end));
      final compound = css.toString();
      parts.add((
        relation: relation,
        css: compound.isEmpty || RegExp(r'[\s>+~]$').hasMatch(compound)
            ? '$compound*'
            : compound,
        filters: filters,
      ));
      css.clear();
      filters = [];
    }

    for (final token in _cssToken.allMatches(selector)) {
      if (token.start < start) continue;
      final text = token[0]!;
      if (depth == 0 && text == '[') {
        // Jsoup applies an unquoted ~= regex to the element carrying the
        // attribute, also inside :not and :has. Quoted CSS word matches
        // stay in the native selector.
        final regex = _attributeRegex.matchAsPrefix(selector, token.start);
        if (regex != null) {
          final name = regex[1]!.toLowerCase();
          final pattern = _compile(regex[2]!.trim());
          css.write(selector.substring(start, token.start));
          css.write('[$name]');
          filters.add(
            (_, nodes, _) => nodes
                .where((node) {
                  final value = node.attributes[name];
                  return value != null && pattern.hasMatch(value);
                })
                .toList(growable: false),
          );
          start = regex.end;
          continue;
        }
        final attr = _multiWordAttribute.matchAsPrefix(selector, token.start);
        if (attr != null) {
          final name = attr[1]!.toLowerCase();
          final value = attr[3]!.toLowerCase();
          css.write(selector.substring(start, token.start));
          css.write('[$name]');
          filters.add(
            (_, nodes, _) => nodes
                .where((e) => e.attributes[name]?.trim().toLowerCase() == value)
                .toList(growable: false),
          );
          start = attr.end;
          continue;
        }
      }
      if (text == '[' || text == '(') {
        depth++;
      } else if (text == ']' || text == ')') {
        depth--;
      } else if (depth == 0 && text == ':') {
        final nth =
            _nthChild.matchAsPrefix(selector, token.start) ??
            _notNthChild.matchAsPrefix(selector, token.start) ??
            _jsoupIndex.matchAsPrefix(selector, token.start);
        if (nth != null) {
          css.write(selector.substring(start, token.start));
          filters.add((root, nodes, document) {
            final matches = _filterNth(nodes, nth);
            // Only :lt excludes the actual Element.select root. A page's
            // single body child may be our synthetic root on the first step.
            if (!document &&
                nth.pattern == _jsoupIndex &&
                nth[1]!.toLowerCase() == 'lt') {
              return matches.where((e) => e != root).toList();
            }
            return matches;
          });
          endFilter(nth.end);
          continue;
        }
        final edge = _edgeOfType.matchAsPrefix(selector, token.start);
        if (edge != null) {
          css.write(selector.substring(start, token.start));
          // Count all siblings with the same tag, including those that
          // did not match this compound's class or attribute constraints.
          final position = edge[1]!.toLowerCase();
          for (final formula in [
            if (position != 'last') ':nth-of-type(1)',
            if (position != 'first') ':nth-last-of-type(1)',
          ]) {
            final index = _nthChild.firstMatch(formula)!;
            filters.add((_, nodes, _) => _filterNth(nodes, index));
          }
          endFilter(edge.end);
          continue;
        }
        final fn = _cssFunction.matchAsPrefix(selector, token.start);
        if (fn == null) continue;
        final end = _functionEnd(selector, fn.end);
        final name = fn[1]!.toLowerCase();
        final arg = selector.substring(fn.end, end);
        if (name == 'not' &&
            !relative &&
            !_jsoupFilter.hasMatch(arg) &&
            !_hasAttributeFilter(arg)) {
          continue;
        }
        if (arg.trim().isEmpty) throw const FormatException('空 CSS 参数');
        css.write(selector.substring(start, token.start));
        if (name == 'contains' || name == 'containsown') {
          // Filter this compound before following a combinator such as > a.
          // Collapse whitespace in the query without trimming its edges.
          final own = name == 'containsown';
          final needle = arg
              .replaceAllMapped(RegExp(r'\\(.)'), (m) => m[1]!)
              .replaceAll(_invisible, '')
              .replaceAll(_textSpace, ' ')
              .toLowerCase();
          filters.add(
            (_, nodes, _) => nodes
                .where(
                  (node) => _jsoupText(
                    node,
                    own: own,
                    forMatch: true,
                  ).toLowerCase().contains(needle),
                )
                .toList(growable: false),
          );
          endFilter(end + 1);
          continue;
        }
        if (name == 'matches' || name == 'matchesown') {
          final pattern = _compile(arg);
          final own = name == 'matchesown';
          filters.add(
            (_, nodes, _) => nodes
                .where(
                  (node) => pattern.hasMatch(
                    _jsoupText(node, own: own, forMatch: true),
                  ),
                )
                .toList(growable: false),
          );
          endFilter(end + 1);
          continue;
        }
        final has = name == 'has';
        final branches = _splitTopLevel(
          arg,
          ',',
        ).map((s) => _cssParts(s.trim(), relative: true)).toList();
        if (branches.any((parts) => parts.isEmpty)) {
          throw const FormatException('无效的嵌套 CSS 选择器');
        }
        filters.add((root, nodes, document) {
          final selected = <dom.Element>{
            for (final parts in branches)
              if (has)
                ..._hasSubjects(root, nodes, parts)
              else
                ..._matchParts(root, parts, document: document),
          };
          return nodes.where((e) => selected.contains(e) == has).toList();
        });
        endFilter(end + 1);
      } else if (depth == 0 &&
          const {'', '>', '+', '~'}.contains(text.trim())) {
        // Keep the original CSS prefix together. A narrowed row root may
        // still have ancestors (e.g. body > ul) that constrain its children.
        if (parts.isEmpty && filters.isEmpty) {
          if (!relative) continue;
          if (token.start == 0) {
            relation = text.trim();
            start = token.end;
            continue;
          }
        }
        if (token.start == start && filters.isEmpty) return const [];
        finishPart(token.start);
        relation = text.trim();
        start = token.end;
      }
    }
    if (depth != 0 || start == selector.length && filters.isEmpty) {
      return const [];
    }
    finishPart(selector.length);
    return parts;
  }

  static int _functionEnd(String selector, int start) {
    var depth = 1;
    for (final token in _cssToken.allMatches(selector, start)) {
      if (token[0] == '(') depth++;
      if (token[0] == ')' && --depth == 0) return token.start;
    }
    throw const FormatException('CSS 参数未闭合');
  }

  Iterable<dom.Element> _hasSubjects(
    dom.Element root,
    List<dom.Element> nodes,
    List<_CssPart> parts,
  ) {
    final first = parts.first;
    // Jsoup searches only descendants of the subject.
    if (first.relation == '+' || first.relation == '~') return const [];
    if (parts.length > 1 || first.filters.isNotEmpty) {
      // Match nested :not and :lt against each subject's own scope.
      return nodes.where(
        (e) => _matchParts(e, parts).any((child) => child != e),
      );
    }

    // For common :has(.class) and :has(> tag) selectors, walk upwards only
    // once per ancestor instead of re-querying every candidate subtree.
    final subjects = <dom.Element>{};
    for (final match in _queryAllIncludingSelf(root, first.css)) {
      if (match == root) continue;
      for (var p = match.parent; p != null; p = p.parent) {
        if (!subjects.add(p) || p == root || first.relation == '>') break;
      }
    }
    return subjects;
  }

  List<dom.Element> _matchParts(
    dom.Element root,
    List<_CssPart> parts, {
    bool document = false,
  }) {
    // Match each compound once on the original DOM. A node can have several
    // matching ancestors or siblings, but appears only once in document order.
    late final ordered = root.querySelectorAll('*');
    List<dom.Element>? matches;
    for (final part in parts) {
      var current = _queryAllIncludingSelf(root, part.css);
      final previous = matches?.toSet();
      if (previous == null && part.relation == '>') {
        current = current.where((e) => e.parent == root).toList();
      } else if (previous != null) {
        if (part.relation == '>') {
          current = current.where((e) => previous.contains(e.parent)).toList();
        } else {
          final eligible = <dom.Element>{};
          if (part.relation.isEmpty) {
            for (final node in ordered) {
              if (previous.contains(node.parent) ||
                  eligible.contains(node.parent)) {
                eligible.add(node);
              }
            }
          } else {
            // previousElementSibling performs a linear indexOf. Instead,
            // scan the element siblings of each relevant parent just once.
            final parents = previous
                .map((e) => e.parent)
                .whereType<dom.Element>()
                .toSet();
            for (final parent in parents) {
              var after = false;
              for (final child in parent.children) {
                if (after) eligible.add(child);
                after =
                    (after && part.relation == '~') || previous.contains(child);
              }
            }
          }
          current = current.where(eligible.contains).toList(growable: false);
        }
      }
      for (final filter in part.filters) {
        current = filter(root, current, document);
      }
      if (current.isEmpty) return const [];
      matches = current;
    }
    return matches ?? const [];
  }

  static List<dom.Element> _filterNth(List<dom.Element> candidates, Match nth) {
    if (nth.pattern == _jsoupIndex) {
      // Jsoup uses zero-based indices over all element siblings.
      final n = int.tryParse(nth[2]!);
      if (n == null || n > 0x7fffffff) {
        throw const FormatException('无效的元素序号');
      }
      final bound = switch (nth[1]!.toLowerCase()) {
        'lt' => '-n+$n',
        'gt' => 'n+${n + 2}',
        _ => '${n + 1}',
      };
      nth = _nthChild.firstMatch(':nth-child($bound)')!;
    }
    final negate = nth.pattern == _notNthChild;
    final fromEnd = nth[1] != null;
    final byType = nth[2]!.toLowerCase() == 'of-type';
    final parity = nth[3]?.toLowerCase();
    final step = switch (nth[4]) {
      null => parity == null ? 0 : 2,
      '' || '+' => 1,
      '-' => -1,
      final digits => int.tryParse(digits),
    };
    final offset = parity == 'odd' ? 1 : int.tryParse(nth[7] ?? nth[6] ?? '0');
    if (step == null || offset == null) return const [];
    final start = nth[5] == '-' ? -offset : offset;
    if (step == 1 && start <= 1) return negate ? const [] : candidates;
    final positions = <dom.Element, int>{};
    return candidates
        .where((node) {
          final parent = node.parent;
          if (parent == null) return false;
          if (!positions.containsKey(node)) {
            // Index all tags in one pass per parent, before class filtering.
            final counts = byType ? <(String?, String?), int>{} : null;
            final siblings = parent.children;
            var i = 0;
            for (final child in fromEnd ? siblings.reversed : siblings) {
              positions[child] =
                  counts?.update(
                    (child.namespaceUri, child.localName),
                    (count) => count + 1,
                    ifAbsent: () => 1,
                  ) ??
                  ++i;
            }
          }
          final delta = positions[node]! - start;
          final hits = step == 0
              ? delta == 0
              : delta % step == 0 && delta ~/ step >= 0;
          return hits != negate;
        })
        .toList(growable: false);
  }

  static final _simpleSelector = RegExp(r'^[.#]?[a-zA-Z_][\w-]*$');
  static final _edgeChild = RegExp(
    r':(first|last|only)-child$',
    caseSensitive: false,
  );

  static final _textSpace = RegExp(r'[ \t\r\n\f\u00a0]+');
  static final _textBlock = RegExp(
    r'^(?:address|article|aside|blockquote|div|dl|dt|dd|fieldset|figcaption|'
    r'figure|footer|form|h[1-6]|header|hr|li|main|nav|ol|p|pre|section|table|'
    r'td|th|tr|ul)$',
  );

  static final _invisible = RegExp(r'[\u00ad\u200b]');

  // Jsoup joins text within each matched element. Separate block boundaries
  // without inserting spaces between adjacent inline runs. The caller still
  // joins separate matches with newlines.
  static String _jsoupText(
    dom.Element root, {
    bool own = false,
    bool forMatch = false,
  }) {
    // Jsoup script and style children are DataNodes. Regular expressions
    // match normalized text, without altering the raw chapter data.
    if (forMatch && (root.localName == 'script' || root.localName == 'style')) {
      return '';
    }
    final out = StringBuffer();
    var space = false;
    void visit(dom.Element element, bool preformatted) {
      for (final node in element.nodes) {
        if (node is dom.Text) {
          final data = forMatch && !preformatted
              ? node.data.replaceAll(_invisible, '')
              : node.data;
          final text = preformatted ? data : data.replaceAll(_textSpace, ' ');
          if (text.isEmpty) continue;
          final leading = !preformatted && text.startsWith(' ');
          if (leading) space = true;
          if (!preformatted && text == ' ') continue;
          if (space && out.isNotEmpty) out.write(' ');
          space = !preformatted && text.endsWith(' ');
          out.write(
            text.substring(leading ? 1 : 0, text.length - (space ? 1 : 0)),
          );
        } else if (node is dom.Element) {
          final tag = node.localName ?? '';
          if (tag == 'br') space = true;
          if (own || tag == 'script' || tag == 'style') continue;
          final block = _textBlock.hasMatch(tag);
          if (block) space = true;
          visit(node, preformatted || tag == 'pre' || tag == 'textarea');
          if (block) space = true;
        }
      }
    }

    visit(root, root.localName == 'pre' || root.localName == 'textarea');
    final result = out.toString();
    if (!forMatch) return result.trim();
    // Java String.trim() only strips code units through U+0020.
    var start = 0;
    var end = result.length;
    while (start < end && result.codeUnitAt(start) <= 32) {
      start++;
    }
    while (start < end && result.codeUnitAt(end - 1) <= 32) {
      end--;
    }
    return result.substring(start, end);
  }

  static final _inlineTag = RegExp(
    r'^(?:a|abbr|b|bdi|bdo|cite|code|del|em|font|i|ins|label|mark|q|ruby|'
    r's|small|span|strong|sub|sup|time|u|var)$',
  );
  static final _indent = RegExp(r'^[ \t\r\n\f]+$');

  // Jsoup serializes indentation between inline siblings as one space.
  // Leaving a newline here would create a paragraph when stripping the tags.
  static void _collapseInlineIndent(dom.Element root) {
    if (root.localName == 'pre' || root.localName == 'textarea') return;
    bool inline(dom.Node n) =>
        n is dom.Element && _inlineTag.hasMatch(n.localName ?? '');
    final nodes = root.nodes;
    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      if (node is dom.Element) {
        _collapseInlineIndent(node);
      } else if (node is dom.Text &&
          i > 0 &&
          i + 1 < nodes.length &&
          node.data.contains('\n') &&
          _indent.hasMatch(node.data) &&
          inline(nodes[i - 1]) &&
          inline(nodes[i + 1])) {
        node.data = ' ';
      }
    }
  }

  String _extractFromElement(dom.Element el, String extractor) {
    final lower = extractor.toLowerCase();
    switch (lower) {
      case 'text':
        return _jsoupText(el);
      case 'owntext':
        return _jsoupText(el, own: true);
      case 'textnodes':
        return el.nodes
            .whereType<dom.Text>()
            .map((n) => n.data.replaceAll(_textSpace, ' ').trim())
            .where((s) => s.isNotEmpty)
            .join('\n');
      case 'html':
        // The document is cached and subsequent rules may still need scripts.
        String serialize(dom.Element node) =>
            (useLegadoOuterHtml ? node.outerHtml : node.innerHtml).trim();
        if (el.querySelector('script,style') == null) {
          final html = serialize(el);
          if (!html.contains('\n')) return html;
        }
        final copy = el.clone(true);
        for (final node in copy.querySelectorAll('script,style')) {
          node.remove();
        }
        _collapseInlineIndent(copy);
        return serialize(copy);
      case 'all':
        return el.outerHtml.trim();
      default:
        return el.attributes[extractor] ?? el.attributes[lower] ?? '';
    }
  }

  // ── Regex post-processing (`##pattern##replacement[###]`) ─────────────────

  static (String mainRule, _RegexOp? op) _splitRegexSuffix(
    String rule, {
    String? chapterTitle,
    String Function(String)? lookup,
  }) {
    // Keep ## inside a template literal and inside a resolved field intact.
    int separatorAfter(int start) {
      var candidate = rule.indexOf('##', start);
      if (candidate < 0 || !rule.contains('{{')) return candidate;
      for (final match in _templateBracePattern.allMatches(rule, start)) {
        if (candidate < match.start) break;
        if (candidate < match.end) candidate = rule.indexOf('##', match.end);
      }
      return candidate;
    }

    final idx = separatorAfter(0);
    if (idx < 0) return (rule, null);
    final main = rule.substring(0, idx).trim();
    final separator = separatorAfter(idx + 2);
    final end = separator < 0 ? -1 : separatorAfter(separator + 2);
    final replaceFirst = end >= 0 || rule.substring(idx + 2).endsWith('###');
    final stop = end >= 0
        ? end
        : replaceFirst
        ? rule.length - 3
        : rule.length;
    final split = separator >= 0 && separator + 2 <= stop;
    var pattern = rule.substring(idx + 2, split ? separator : stop);
    var replacement = split ? rule.substring(separator + 2, stop) : '';
    if (lookup != null) {
      pattern = _expandGets(pattern, lookup);
      replacement = _expandGets(replacement, lookup);
    }
    if (chapterTitle != null && _titleTemplate.hasMatch(pattern)) {
      // An absent title must not turn a rule such as ^.*{{title}} into ^.*.
      if (chapterTitle.trim().isEmpty) return (main, null);
      final extractor = main.split('@').last.toLowerCase();
      final literal = extractor == 'html' || extractor == 'all'
          ? const HtmlEscape(HtmlEscapeMode.element).convert(chapterTitle)
          : chapterTitle;
      pattern = pattern.replaceAll(_titleTemplate, RegExp.escape(literal));
    }
    return (
      main,
      _RegexOp(
        pattern: pattern,
        replacement: replacement,
        firstOnly: replaceFirst,
        chapterTitle: chapterTitle,
      ),
    );
  }

  static String _applyRegexOp(String input, _RegexOp op) {
    if (op.pattern.isEmpty) return input;
    try {
      final re = _compile(op.pattern, multiLine: true);
      if (op.firstOnly) {
        final m = re.firstMatch(input);
        if (m == null) return '';
        return _expandBackrefs(op, m);
      }
      return input.replaceAllMapped(re, (m) => _expandBackrefs(op, m));
    } catch (_) {
      return input;
    }
  }

  static String _expandBackrefs(_RegexOp op, Match m) {
    // Substitute once so that e.g. "$1" in the title remains literal.
    return op.replacement.replaceAllMapped(_replacementToken, (ref) {
      if (ref.group(1) == null) return op.chapterTitle ?? ref.group(0)!;
      final idx = int.tryParse(ref.group(1) ?? '') ?? 0;
      if (idx <= m.groupCount) {
        return m.group(idx) ?? '';
      }
      return '';
    });
  }

  // ── Top-level combinator splitting (ignores inside quotes/braces) ─────────

  static List<String> _splitTopLevel(String s, String op) {
    final out = <String>[];
    var depthBrace = 0;
    var depthBracket = 0;
    var depthParen = 0;
    var start = 0;
    String? quote;
    for (var i = 0; i <= s.length - op.length; i++) {
      final ch = s[i];
      if (ch == r'\') {
        i++;
        continue;
      }
      if (quote != null) {
        if (ch == quote) quote = null;
        continue;
      }
      if ((depthBracket > 0 || depthBrace > 0 || depthParen > 0) &&
          (ch == '"' || ch == "'")) {
        quote = ch;
        continue;
      }
      if (ch == '{') depthBrace++;
      if (ch == '}' && depthBrace > 0) depthBrace--;
      if (ch == '[') depthBracket++;
      if (ch == ']' && depthBracket > 0) depthBracket--;
      if (ch == '(') depthParen++;
      if (ch == ')' && depthParen > 0) depthParen--;
      if (depthBrace == 0 &&
          depthBracket == 0 &&
          depthParen == 0 &&
          s.substring(i, i + op.length) == op) {
        out.add(s.substring(start, i).trim());
        start = i + op.length;
        i += op.length - 1;
      }
    }
    out.add(s.substring(start).trim());
    return out;
  }

  static List<T> _interleave<T>(List<List<T>> lists) {
    final rounds = lists.firstOrNull?.length ?? 0;
    final out = <T>[];
    for (var i = 0; i < rounds; i++) {
      for (final l in lists) {
        if (i < l.length && l[i] != null) out.add(l[i]);
      }
    }
    return out;
  }
}

/// Distinguish a malformed rule index from a host or script format error.
bool isLegadoElementIndexError(Object error) => error is _InvalidElementIndex;

class _InvalidElementIndex extends FormatException {
  const _InvalidElementIndex() : super('选择器的 ! 后应为排除的数字索引，例如 !0:2');
}

class _RegexOp {
  const _RegexOp({
    required this.pattern,
    required this.replacement,
    required this.firstOnly,
    this.chapterTitle,
  });

  final String pattern;
  final String replacement;
  final bool firstOnly;
  final String? chapterTitle;
}
