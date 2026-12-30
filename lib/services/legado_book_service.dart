import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show Float32List;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:html/parser.dart' show parseFragment;
import 'package:http/http.dart' as http;
import 'package:js_interpreter/js_interpreter.dart'
    show JSError, JSException, JSObject;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/book_comment.dart';
import '../models/chapter_ideas.dart';
import '../models/comment_image.dart';
import '../models/comment_reply.dart';
import '../models/legado_book_source.dart';
import 'app_log.dart';
import 'backend_transport.dart' show BackendRequestAborted;
import 'chapter_text_formatter.dart';
import 'legado_chapter_images.dart';
import 'legado_check_error.dart';
import 'legado_http_client.dart';
import 'legado_js_engine.dart';
import 'legado_rule_engine.dart';
import 'legado_source_store.dart';
import 'legado_text_cleanup.dart';
import 'legado_webview_client.dart' show LegadoBackgroundProbe;
import 'request_gate.dart';

/// Explore channel parsed from `LegadoBookSource.exploreUrl`.
class LegadoExploreChannel {
  const LegadoExploreChannel({
    required this.title,
    required this.url,
    this.controls = const [],
  });

  final String title;
  final String url;
  final List<LegadoExploreControl> controls;

  // Static channels should never resubmit a fixed form on "next page".
  bool get canPage =>
      LegadoHttpClient.hasPageChoices(url) ||
      RegExp(
        r'\bsearchPage\b|\{\{[^{}]*\bpage\b|(?:@js:|<js>)[\s\S]*\bpage\b',
        caseSensitive: false,
      ).hasMatch(url);
}

enum LegadoExploreControlType { text, select, toggle, button }

class LegadoExploreControl {
  const LegadoExploreControl({
    required this.type,
    required this.title,
    required this.label,
    required this.options,
    required this.initial,
    required this.action,
  });

  final LegadoExploreControlType type;
  final String title;
  final String label;
  final List<String> options;
  final String initial;
  final String action;

  static LegadoExploreControl? parse(Map item) {
    final type = LegadoExploreControlType.values
        .where((type) => type.name == item['type'])
        .firstOrNull;
    final title = (item['title'] ?? '').toString().trim();
    if (title.isEmpty || type == null) return null;
    final chars = item['chars'];
    final options = chars is List
        ? chars.whereType<String>().toSet().toList(growable: false)
        : const <String>[];
    final choice =
        type == LegadoExploreControlType.select ||
        type == LegadoExploreControlType.toggle;
    if (choice && options.isEmpty) return null;
    final initial = item['default']?.toString() ?? '';
    final name = item['viewName']?.toString().trim() ?? '';
    return LegadoExploreControl(
      type: type,
      title: title,
      label: name.length > 2 && name.startsWith("'") && name.endsWith("'")
          ? name.substring(1, name.length - 1)
          : title,
      options: options,
      initial: choice && !options.contains(initial) ? options.first : initial,
      action: item['action']?.toString().trim() ?? '',
    );
  }
}

/// Formats supported by the local book importer. Never inspect query values
/// as file names, e.g. a search result with a .txt suffix in the keyword.
String? legadoBookFileExtension(String raw) {
  if (raw.isEmpty || !raw.contains('.')) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null || !uri.path.contains('.')) return null;
  final extension = uri.path
      .substring(uri.path.lastIndexOf('.') + 1)
      .toLowerCase();
  return const {'txt', 'epub', 'pdf', 'mobi', 'azw3'}.contains(extension)
      ? extension
      : null;
}

final _integerWordCount = RegExp(r'^-?[0-9]+$');

// Legado StringUtils.wordCountFormat is applied before the following rule
// can read book.wordCount. Preserve the original field for existing displays.
String _scriptWordCount(String raw) {
  if (raw.isEmpty || !_integerWordCount.hasMatch(raw)) return raw;
  final count = int.tryParse(raw);
  if (count == null || count <= 0 || count > 0x7fffffff) return '';
  if (count <= 10000) return '$count字';
  // Kotlin converts Int to Float before the Double division. DecimalFormat
  // rounds ties to even. Only a .25 tie rounds down instead of up.
  final words = count <= 1 << 24
      ? count
      : (Float32List(1)..[0] = count.toDouble())[0];
  final units = words / 10000;
  final value = units % 1 == 0.25
      ? '${units.truncate()}.2'
      : units.toStringAsFixed(1);
  return '${value.endsWith('.0') ? value.substring(0, value.length - 2) : value}万字';
}

/// Book metadata parsed from Legado search / explore / bookInfo rules.
class LegadoBookItem {
  const LegadoBookItem({
    required this.sourceUrl,
    required this.sourceName,
    required this.bookUrl,
    required this.name,
    this.author = '',
    this.intro = '',
    this.kind = '',
    this.lastChapter = '',
    this.coverUrl = '',
    this.wordCount = '',
    this.wordCountLiteral = false,
    this.reverseToc = false,
    this.tocUrl = '',
    this.downloadUrls = const [],
    this.loginVersion,
    this.ruleVariables = const {},
    this.bookVariable,
    this.listOrigin = '',
    String? requestUrl,
  }) : requestUrl = requestUrl ?? bookUrl;

  final String sourceUrl;
  final String sourceName;
  final String bookUrl;

  /// A precise re-search can relocate a book without changing the edition
  /// identity used by the shelf, bookmarks and chapter cache.
  final String requestUrl;
  final String name;
  final String author;
  final String intro;
  final String kind;
  final String lastChapter;
  final String coverUrl;
  final String wordCount;
  // Only a field rule's return value goes through wordCountFormat. A later
  // script can set the book property to an arbitrary string, including "0".
  final bool wordCountLiteral;
  final bool reverseToc;
  String get _scriptWords =>
      wordCountLiteral ? wordCount : _scriptWordCount(wordCount);
  final String tocUrl;
  // File links can expire. Re-parse details rather than saving them to disk.
  final List<String> downloadUrls;

  // Shelf entries store metadata only. A live detail page may also contain
  // an account-specific directory URL, even after its response was consumed.
  final int? loginVersion;

  bool downloadOnly(LegadoBookSource source) =>
      source.isFileSource ||
      legadoBookFileExtension(requestUrl) != null ||
      legadoBookFileExtension(tocUrl) != null ||
      ((downloadUrls.isNotEmpty ||
              source.ruleBookInfo?.downloadUrls.trim().isNotEmpty == true) &&
          (source.ruleToc?.chapterList.trim().isNotEmpty != true ||
              source.ruleContent?.content.trim().isNotEmpty != true));

  /// In-memory variables set by list and detail rules, never shelf metadata.
  final Map<String, String> ruleVariables;
  final LegadoBookVariable? bookVariable;

  /// Replay only the listing that populated this book's variables. Never
  /// serialize variables, request headers, response bodies or channel URLs.
  final String listOrigin;

  // Some rows only carry an identity digest for reGetBook, with no
  // variables, keyword or channel to replay.
  bool get needsListingReplay =>
      listOrigin.isNotEmpty && !listOrigin.startsWith('row=');

  /// Deterministic scoped book ID (`legado:<sourceHash12>:<bookUrlHash16>`)
  /// used to wire Legado books into `ShelfStore`, `LibraryStore`,
  /// `ChapterCacheStore`, and `ReaderPage` without colliding with Fanqie/Shuqi
  /// or WASM plugin books.
  String get scopedBookId {
    final sHash = sha256
        .convert(utf8.encode(sourceUrl.trim()))
        .toString()
        .substring(0, 12);
    final bHash = sha256
        .convert(utf8.encode(bookUrl.trim()))
        .toString()
        .substring(0, 16);
    return 'legado:$sHash:$bHash';
  }

  // One fresh map per context. A preUpdateJs reload updates it in place
  // so later expressions in the same script can read the new details.
  Map<String, dynamic> _scriptBook({String? directory}) => {
    'name': name,
    'author': author,
    'kind': kind,
    'wordCount': _scriptWords,
    'reverseToc': reverseToc,
    'latestChapterTitle': lastChapter,
    'intro': intro,
    'coverUrl': coverUrl,
    'bookUrl': requestUrl,
    'tocUrl': directory ?? tocUrl,
  };

  LegadoBookItem copyWith({
    String? name,
    String? author,
    String? intro,
    String? kind,
    String? lastChapter,
    String? coverUrl,
    bool allowEmptyMetadata = false,
    String? wordCount,
    bool? wordCountLiteral,
    bool? reverseToc,
    String? tocUrl,
    List<String>? downloadUrls,
    int? loginVersion,
    Map<String, String>? ruleVariables,
    LegadoBookVariable? bookVariable,
    bool resetVariables = false,
    String? requestUrl,
    String? listOrigin,
  }) {
    // Merging listings treats blanks as missing. An evaluated detail context
    // already includes fallback values, so an explicit JS clear must survive.
    String metadata(String? value, String fallback) =>
        value != null && (allowEmptyMetadata || value.isNotEmpty)
        ? value
        : fallback;
    final copy = LegadoBookItem(
      sourceUrl: sourceUrl,
      sourceName: sourceName,
      bookUrl: bookUrl,
      name: (name != null && name.isNotEmpty) ? name : this.name,
      author: (author != null && author.isNotEmpty) ? author : this.author,
      intro: metadata(intro, this.intro),
      kind: metadata(kind, this.kind),
      lastChapter: metadata(lastChapter, this.lastChapter),
      coverUrl: metadata(coverUrl, this.coverUrl),
      wordCount: metadata(wordCount, this.wordCount),
      reverseToc: reverseToc ?? this.reverseToc,
      wordCountLiteral:
          wordCount == null || (!allowEmptyMetadata && wordCount.isEmpty)
          ? this.wordCountLiteral
          : wordCountLiteral ?? false,
      tocUrl: (tocUrl != null && tocUrl.isNotEmpty) ? tocUrl : this.tocUrl,
      downloadUrls: downloadUrls ?? this.downloadUrls,
      loginVersion: resetVariables ? null : loginVersion ?? this.loginVersion,
      ruleVariables: resetVariables
          ? const {}
          : ruleVariables ?? this.ruleVariables,
      bookVariable: resetVariables ? null : bookVariable ?? this.bookVariable,
      listOrigin: listOrigin ?? this.listOrigin,
      requestUrl: requestUrl ?? this.requestUrl,
    );
    // Copies share consumption state; retaining an older copy cannot replay it.
    _directPages[copy] = _directPages[this];
    return copy;
  }
}

/// Merge repeated listings without combining separate source variants.
/// A later row can fill missing metadata but cannot rename the first result.
List<LegadoBookItem> mergeLegadoSearchBooks(Iterable<LegadoBookItem> books) {
  final merged = <(String, String), LegadoBookItem>{};
  for (final book in books) {
    final key = (book.sourceUrl.trim(), book.bookUrl.trim());
    final first = merged[key];
    if (first == null) {
      merged[key] = book;
      continue;
    }
    merged[key] = first.copyWith(
      name: first.name.trim().isEmpty ? book.name : null,
      author: first.author.trim().isEmpty ? book.author : null,
      intro: first.intro.trim().isEmpty ? book.intro : null,
      kind: first.kind.trim().isEmpty ? book.kind : null,
      lastChapter: first.lastChapter.trim().isEmpty ? book.lastChapter : null,
      coverUrl: first.coverUrl.trim().isEmpty ? book.coverUrl : null,
      wordCount: first.wordCount.trim().isEmpty ? book.wordCount : null,
      wordCountLiteral: book.wordCountLiteral,
      tocUrl: first.tocUrl.trim().isEmpty ? book.tocUrl : null,
    );
  }
  return merged.values.toList(growable: false);
}

/// Chapter entry parsed from `ruleToc`.
class LegadoChapterItem {
  const LegadoChapterItem({
    required this.index,
    required this.title,
    required this.url,
    this.totalChapterNum = 0,
    this.isVolume = false,
    this.isVip = false,
    bool? isPay,
    this.vipKnown = false,
    this.updateTime = '',
    this.nextChapterUrl = '',
    this.wraparoundUrl = '',
    this.sharedUrlOccurrence = 0,
    this.loginVersion,
    this.directoryBook,
    this.directoryEdits = const {},
    this.bookVariable,
    this.bookVariables = const {},
    this.ruleVariables = const {},
  }) : isPay = isPay ?? false,
       payKnown = isPay != null;

  final int index;
  // BookChapterList counts the same merged rows used for chapter.index,
  // including volume headings. A standalone chapter has no known directory.
  final int totalChapterNum;
  final String title;
  final String url;
  final bool isVolume;
  final bool isVip;
  final bool isPay;
  // Chapter scripts expect a boolean. Keep a missing payment flag separate
  // so a source that only marks VIP can still return its authorized preview.
  final bool payKnown;
  final bool vipKnown;
  final String updateTime;

  // Only meaningful in this process. The persistent TOC key uses tocSession.
  final int? loginVersion;

  bool get requiresPurchase => !isVolume && isVip && payKnown && !isPay;
  String get tag => [
    if (!isVolume)
      if (isPay)
        '已购'
      else if (isVip)
        payKnown ? 'VIP 未购' : 'VIP · 购买状态未知'
      else if (vipKnown)
        '免费',
    if (updateTime.isNotEmpty) updateTime,
  ].join(' · ');

  /// Never execute a purchase script. Only offer a browser link after the
  /// user sees the destination and explicitly chooses to leave the app.
  Uri? accessPage(LegadoBookSource source) {
    final action = source.ruleContent?.payAction.trim() ?? '';
    for (final raw in [action, url, source.bookSourceUrl]) {
      if (raw.isEmpty || RegExp(r'''[\s{}<>"'`]''').hasMatch(raw)) continue;
      final uri = Uri.tryParse(raw);
      if (uri != null &&
          (uri.scheme == 'https' || uri.scheme == 'http') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty) {
        return uri;
      }
    }
    return null;
  }

  /// Runtime-only request context when the directory refreshed the book.
  final LegadoBookItem? directoryBook;
  // Per-directory script writes take precedence when a chapter has to
  // initialize the book again. Do not replace newly fetched detail fields.
  final Map<String, dynamic> directoryEdits;

  /// Shared by the chapters of one live directory, never written to disk.
  final LegadoBookVariable? bookVariable;

  /// Keep page defaults separate from the variables of this particular row.
  final Map<String, String> bookVariables;
  final Map<String, String> ruleVariables;

  /// Boundary for rules whose "next page" link points at the next chapter
  /// after the last page. Empty on the final chapter and standalone entries.
  final String nextChapterUrl;

  /// Some sites link the last chapter back to the first readable chapter.
  /// Keep this pagination boundary separate from the actual next chapter.
  final String wraparoundUrl;

  /// Non-zero only when several chapters share the same request URL. Keep
  /// ordinary URL-derived IDs byte-for-byte compatible with existing history.
  final int sharedUrlOccurrence;

  String get chapterId {
    final key = sharedUrlOccurrence == 0
        ? url.trim()
        : jsonEncode([url.trim(), title, sharedUrlOccurrence]);
    return sha256.convert(utf8.encode(key)).toString().substring(0, 20);
  }
}

typedef _TocRow = ({
  String title,
  String url,
  bool isVolume,
  bool isVip,
  bool? isPay,
  bool vipKnown,
  String updateTime,
  Map<String, String> variables,
});

Map<String, String> _snapshot(Map<String, String> vars) =>
    vars.isEmpty ? const {} : Map.unmodifiable(vars);

/// A broad chapter selector can also match links in the page's action bar.
/// Fragments are valid chapter identities, so require evidence from the
/// selected HTML link and its destination on this particular page.
class _TocControls {
  _TocControls(String pageUrl, this.body) : _page = pageUrl.split('#').first;

  final String _page;
  final String body;
  late final _isHtml = body.trimLeft().startsWith('<');
  late final _landmarks = parseFragment(body)
      .querySelectorAll(
        'header[id], footer[id], nav[id], [role="navigation"][id], '
        '[role="banner"][id], [role="contentinfo"][id], div#header, div#footer',
      )
      .map((node) => '#${node.id}')
      .toSet();

  static final _noOp = RegExp(
    r'^javascript:\s*(?:void\(0\))?;?\s*$',
    caseSensitive: false,
  );

  bool matches(Object element, String url) {
    if (!_isHtml || element is! String || !element.trimLeft().startsWith('<')) {
      return false;
    }
    final samePage = url.startsWith('$_page#');
    if (!samePage && !_noOp.hasMatch(url)) return false;
    final target = samePage ? url.substring(_page.length) : url;
    final button = !samePage || target == '#';
    if (!button && !_landmarks.contains(target)) return false;
    return parseFragment(element).querySelectorAll('a[href]').any((link) {
      final href = link.attributes['href']!.trim();
      return (href == target || href == url) &&
          (!button || link.attributes.containsKey('onclick'));
    });
  }
}

/// Preserve rule order for both page-by-page links and lists of page links.
/// Do not return a partial directory or chapter as a successful result.
class _PageQueue {
  _PageQueue(String initial, this.label, {this.boundary = ''}) {
    _pending.add(initial);
    _seen.add(initial);
  }

  final String label;
  final String boundary;
  final _pending = <String>[];
  final _seen = <String>{};
  final _accepted = <String>{};
  int _position = 0;

  bool get hasNext => _position < _pending.length;
  bool get firstPage => _position == 1;
  String get stage => '$label第 $_position 页';
  int get page => _position;
  // A first page that enumerates all remaining pages is a flat list. Its
  // children often contain unrelated navigation links.
  bool _explicitPages = false;
  bool get discoverNext => !_explicitPages;

  String take() => _pending[_position++];

  void addAll(Iterable<String> urls) {
    // Only the initial response can enumerate the whole set. In a linked
    // sequence Legado follows the first next URL on every subsequent page.
    for (final url in firstPage ? urls : urls.take(1)) {
      if (url.isEmpty || url == boundary || !_seen.add(url)) continue;
      if (_pending.length >= LegadoBookService.maxPaginationPages) {
        throw StateError(
          '$label超过 ${LegadoBookService.maxPaginationPages} 页，'
          '未能完整加载，请检查书源分页规则',
        );
      }
      _pending.add(url);
    }
    if (firstPage && _pending.length > 2) _explicitPages = true;
  }

  bool accept(LegadoHttpResponse response) {
    // Preserve the original request options for sources with multiple POSTs
    // to one endpoint. A redirect alias must not duplicate an earlier page.
    if (!response.redirected) return _accepted.add(_pending[_position - 1]);
    _seen.add(response.url);
    // An explicit list may contain both a short link and its final target.
    // Remove only the exact remaining target. Another POST to the same path
    // with different options still represents a distinct page.
    final duplicate = _pending.indexOf(response.url, _position);
    if (duplicate >= 0) _pending.removeAt(duplicate);
    return response.url != boundary && _accepted.add(response.url);
  }
}

/// Decoded chapter content returned by `ruleContent` (including pagination).
class LegadoChapterContent {
  const LegadoChapterContent({
    required this.title,
    required this.paragraphs,
    required this.rawText,
    this.illustrated,
  });

  final String title;
  final List<String> paragraphs;
  final String rawText;
  final ChapterContent? illustrated;

  bool get isEmpty => rawText.trim().isEmpty && illustrated == null;

  /// The reader can try to load a picture. A text probe cannot tell whether
  /// its URL returns a usable image or an error page.
  static const unverifiedPictures = '仅提取到插图地址，图片内容尚未验证，请打开原书查看';

  bool onlyPictureLinks(String chapterTitle) =>
      illustrated != null &&
      (rawText.trim().isEmpty ||
          paragraphs.every(
            (p) =>
                chapterTitlesMatch(p, chapterTitle) ||
                chapterTitlesMatch(p, title),
          ));

  String readerText({bool forCache = false}) {
    if (illustrated case final content?) return content.toCacheText();
    // Preserve a literal cache prefix supplied by a source as ordinary prose.
    if (!forCache && !ChapterContent.isStructuredCache(rawText)) return rawText;
    return ChapterContent.fromPlainText(
      rawText,
      illustrationsChecked: true,
      imageMarkupChecked: true,
    ).toCacheText();
  }
}

final _directPages = Expando<_DirectPage>();

// A short-lived handoff, not a URL cache. It follows the book across services
// and copyWith, and releases the document on first use or invalidation.
class _DirectPage {
  _DirectPage({
    required LegadoBookSource source,
    required this.store,
    required this.sessionVersion,
    required this.response,
    required this.tocOnly,
  }) : sourceJson = jsonEncode(source.toJson()) {
    _expiry = Timer(const Duration(minutes: 1), discard);
  }

  final LegadoSourceStore store;
  final int sessionVersion;
  final String sourceJson;
  final bool tocOnly;
  final DateTime createdAt = DateTime.now();
  LegadoHttpResponse? response;
  Timer? _expiry;

  void discard() {
    _expiry?.cancel();
    _expiry = null;
    response = null;
  }

  LegadoHttpResponse? take(
    LegadoBookSource source,
    LegadoSourceStore currentStore, {
    required bool forToc,
    required String expectedUrl,
    required String bookUrl,
  }) {
    final saved = response;
    discard();
    if (!identical(store, currentStore) ||
        sessionVersion != currentStore.sessionVersion(source.sourceKey) ||
        sourceJson != jsonEncode(source.toJson()) ||
        DateTime.now().difference(createdAt) >= const Duration(minutes: 1) ||
        (tocOnly && !forToc) ||
        (forToc && expectedUrl != bookUrl && expectedUrl != saved?.url)) {
      return null;
    }
    return saved;
  }
}

/// Full-chain Legado book source execution service:
/// explore, search, book info, paginated TOC, paginated chapter content,
/// and real end-to-end invalid-source validation.
class LegadoBookService {
  LegadoBookService({
    http.Client? client,
    LegadoSourceStore? store,
    this.tocCacheDirectoryProvider,
  }) : _store = store ?? LegadoSourceStore.instance,
       _http = LegadoHttpClient(client: client, store: store) {
    _js = LegadoJsEngine(httpClient: _http, store: store);
    _rules = LegadoRuleEngine(jsEngine: _js, useLegadoOuterHtml: true);
  }

  static final LegadoBookService instance = LegadoBookService();

  // Detail scripts can install variables shared by all books on this source.
  // Stateless sources keep the downloader's normal per-book parallelism.
  static final _sessions = Expando<RequestGate>();
  // An exact search performed by preUpdateJs may itself return a detail
  // page. Its nested detail parser must not queue behind its own session.
  static final _activeSession = Object();

  static RequestGate? sessionGate(LegadoBookSource source) {
    if (!source.needsBookInitialization) return null;
    final live =
        LegadoSourceStore.instance.findByUrl(source.sourceId) ?? source;
    return _sessions[live] ??= RequestGate(maxConcurrent: 1);
  }

  /// Hold the source through the entire dependent operation, including the
  /// directory request that consumes variables set on the details page.
  static Future<T> withSession<T>(
    LegadoBookSource source,
    Future<T> Function() action,
  ) async {
    final request = LegadoHttpCancellation.current;
    final gate = sessionGate(source);
    final nested =
        Zone.current[_activeSession] as (RequestGate, Completer<void>)?;
    if (gate == null ||
        (nested != null &&
            identical(gate, nested.$1) &&
            !nested.$2.isCompleted)) {
      request?.check();
      return action();
    }
    try {
      return await gate.run(
        source.sourceId,
        share: false,
        request: request,
        send: () async {
          // A grant and cancellation can arrive in the same event-loop turn.
          request?.check();
          final lease = Completer<void>();
          try {
            return await runZoned(
              action,
              zoneValues: {_activeSession: (gate, lease)},
            );
          } finally {
            lease.complete();
          }
        },
      );
    } on BackendRequestAborted {
      request?.check();
      rethrow;
    }
  }

  static const int maxPaginationPages = 100;

  // Catalogues of 7000+ chapters cost seconds of JS parsing per fetch; keep a
  // few recent directories in memory so re-opening a book from Shelf/History
  // is immediate. Keyed by lastChapter so a refreshed book bypasses the cache.
  static const _tocCacheTtl = Duration(minutes: 5);
  static const _tocCacheMaxEntries = 6;
  static const _tocDiskCacheTtl = Duration(hours: 2);
  static const _tocDiskCacheVersion = 4;
  static const _tocDiskCacheMaxFiles = 12;
  final Map<String, ({List<LegadoChapterItem> chapters, DateTime cachedAt})>
  _tocCache = {};
  Future<Directory?>? _tocCacheDirFuture;
  // Detail scripts share a source-level JS session. A directory remains useful
  // offline, but cannot by itself authorize reuse of another book's session.
  final _initializedBooks =
      <
        String,
        ({
          String url,
          int login,
          Map<String, String> variables,
          LegadoBookVariable? raw,
        })
      >{};

  bool _hasInitialization(LegadoBookSource source, LegadoBookItem book) {
    final state = _initializedBooks[source.sourceKey];
    return state != null &&
        state.url == book.requestUrl &&
        state.login == _store.loginVersion(source.sourceKey);
  }

  LegadoBookVariable? _bookVariable(
    LegadoBookSource source,
    LegadoBookItem book,
  ) {
    final state = _initializedBooks[source.sourceKey];
    return _hasInitialization(source, book) ? state!.raw : book.bookVariable;
  }

  Map<String, String> _bookVariables(
    LegadoBookSource source,
    LegadoBookItem book,
  ) {
    final state = _initializedBooks[source.sourceKey];
    return _hasInitialization(source, book)
        ? state!.variables
        : book.ruleVariables;
  }

  // Persist only the search inputs. Resolve the current source's request
  // (including any dynamic headers and form fields) again on a cold start.
  static const _directPost = 'legado-search://post?';
  final _freshDetails = Expando<({LegadoBookSource source, int login})>();
  static final _variableGates = Expando<RequestGate>();
  static final _dependentContent = Expando<bool>();
  static final _variableAccess = RegExp(
    r'\bbook\s*\.\s*(?:variable\b|(?:set|put)Variable\s*\(|getVariable\s*\(\s*\))',
  );

  static bool _usesBookVariable(LegadoBookSource source) =>
      _dependentContent[source] ??=
          _variableAccess.hasMatch(source.jsLib) ||
          source.ruleContent?.toJson().values.whereType<String>().any(
                _variableAccess.hasMatch,
              ) ==
              true;

  _DirectPage _directPage(
    LegadoBookSource source,
    LegadoHttpResponse response, {
    required int sessionVersion,
    bool tocOnly = false,
  }) => _DirectPage(
    source: source,
    store: _store,
    sessionVersion: sessionVersion,
    response: response,
    tocOnly: tocOnly,
  );

  LegadoHttpResponse? _takeDirectPage(
    LegadoBookSource source,
    LegadoBookItem book, {
    bool forToc = false,
  }) => _directPages[book]?.take(
    source,
    _store,
    forToc: forToc,
    expectedUrl: book.tocUrl.isEmpty ? book.requestUrl : book.tocUrl,
    bookUrl: book.requestUrl,
  );

  final Future<Directory?> Function()? tocCacheDirectoryProvider;
  final LegadoSourceStore _store;
  final LegadoHttpClient _http;
  late final LegadoJsEngine _js;
  late final LegadoRuleEngine _rules;

  LegadoRuleEngine get ruleEngine => _rules;
  LegadoJsEngine get jsEngine => _js;

  void close() {
    _tocCache.clear();
    _initializedBooks.clear();
    _tocCacheDirFuture = null;
    _http.close();
  }

  int? directoryLogin(LegadoBookSource source) =>
      source.loginUrl.trim().isNotEmpty ||
          source.loginUi.trim().isNotEmpty ||
          source.loginCheckJs.trim().isNotEmpty
      ? _store.loginVersion(source.sourceKey)
      : null;

  bool hasLoginDirectory(LegadoBookSource source) =>
      directoryLogin(source) != null &&
      source.ruleBookInfo?.tocUrl.trim().isNotEmpty == true;

  // A script can assign book to an alias before reading its fields. Require
  // a script marker in mixed rules so static /book URLs keep their disk keys.
  static final _bookReference = RegExp(r'\bbook\b');
  static final _embeddedScript = RegExp(
    r'''@(?:web)?js:|<js>|\{\{|\b(?:body)?js["']?\s*:''',
    caseSensitive: false,
  );

  static bool _scriptUsesBook(String value) =>
      _bookReference.hasMatch(value) && _embeddedScript.hasMatch(value);

  Future<String?> _tocCacheKey(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    // TOC rules can read book metadata even when several books use one URL.
    // Include all extraction/pagination rules as well as the shared JS context.
    final variable = await _store.getSourceVariable(source.sourceKey);
    final bookVariables = _bookVariables(source, book);
    final raw = _bookVariable(source, book);
    final version = _store.sessionVersion(source.sourceKey);
    final toc = source.ruleToc?.toJson();
    final usesLogin = directoryLogin(source) != null;
    final login = usesLogin ? await _store.tocSession(source.sourceKey) : null;
    if (usesLogin && login == null) return null;
    // Editing a source keeps its shelf identity. A directory script can
    // still build different links from the source's name, group or comment,
    // including through aliases or a shared library.
    bool readsSource(String value) =>
        value.contains('source') && _embeddedScript.hasMatch(value);
    final usesSource =
        source.jsLib.isNotEmpty ||
        source.loginCheckJs.contains('source') ||
        (source.ruleToc?.preUpdateJs.contains('source') ?? false) ||
        readsSource(source.header) ||
        readsSource(book.tocUrl) ||
        readsSource(book.requestUrl) ||
        (book.requestUrl.startsWith(_directPost) &&
            readsSource(source.searchUrl)) ||
        toc?.values.whereType<String>().any(readsSource) == true;
    final inputs = [
      source.sourceKey,
      if (usesSource)
        {
          'name': source.bookSourceName,
          'group': source.bookSourceGroup,
          'comment': source.bookSourceComment,
          'type': source.bookSourceType,
        },
      book.scopedBookId,
      book.name,
      book.author,
      book.tocUrl.isNotEmpty ? book.tocUrl : book.requestUrl,
      if (book.requestUrl != book.bookUrl) book.requestUrl,
      book.lastChapter,
      if (book.reverseToc) 'reverseToc',
      // Only scripts can consume these values. Preserve existing cache keys
      // for static catalogues, including offline shelves.
      if (source.jsLib.isNotEmpty ||
          _bookReference.hasMatch(source.loginCheckJs) ||
          _bookReference.hasMatch(source.ruleToc?.preUpdateJs ?? '') ||
          _scriptUsesBook(source.header) ||
          _scriptUsesBook(book.tocUrl) ||
          _scriptUsesBook(book.requestUrl) ||
          toc?.values.whereType<String>().any(_scriptUsesBook) == true)
        {
          'kind': book.kind,
          'intro': book.intro,
          'coverUrl': book.coverUrl,
          'wordCount': book._scriptWords,
        },
      toc,
      if (variable.isNotEmpty) variable,
      if (bookVariables.isNotEmpty) bookVariables,
      if (raw != null) {'book.variable': raw.read(source.sourceKey, version)},
      if (login != null) {'login': login},
      // Pre-support disk entries lack the runtime value set by these rules.
      if (toc?.values.whereType<String>().any(_variableAccess.hasMatch) == true)
        'book.variable',
      source.jsLib,
      source.header,
      if (source.loginCheckJs.isNotEmpty) source.loginCheckJs,
    ];
    return sha256.convert(utf8.encode(jsonEncode(inputs))).toString();
  }

  void _rememberToc(String cacheKey, List<LegadoChapterItem> chapters) {
    _tocCache.remove(cacheKey);
    _tocCache[cacheKey] = (
      chapters: List<LegadoChapterItem>.unmodifiable(chapters),
      cachedAt: DateTime.now(),
    );
    while (_tocCache.length > _tocCacheMaxEntries) {
      _tocCache.remove(_tocCache.keys.first);
    }
  }

  /// Memory/disk hit without any network request. Used by Shelf/History to
  /// open a cached directory straight into the reader.
  Future<List<LegadoChapterItem>?> cachedToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    if (source.ruleToc?.chapterList.trim().isNotEmpty != true) return null;
    if (_staleBook(source, book)) return null;
    final version = _store.sessionVersion(source.sourceKey);
    final key = await _tocCacheKey(source, book);
    if (key == null) return null;
    final chapters = await _readCachedToc(key, directoryLogin(source));
    if (version != _store.sessionVersion(source.sourceKey)) return null;
    final raw = chapters?.firstOrNull?.bookVariable;
    if (raw != null &&
        raw.assigned &&
        !raw.current(
          source.sourceKey,
          _store.sessionVersion(source.sourceKey),
        )) {
      return null;
    }
    return chapters;
  }

  Future<List<LegadoChapterItem>?> _readCachedToc(
    String cacheKey,
    int? login,
  ) async {
    final cached = _tocCache[cacheKey];
    if (cached != null &&
        DateTime.now().difference(cached.cachedAt) < _tocCacheTtl) {
      return cached.chapters;
    }
    final disk = await _readDiskToc(cacheKey, login);
    if (disk != null) {
      _rememberToc(cacheKey, disk);
      return List<LegadoChapterItem>.unmodifiable(disk);
    }
    return null;
  }

  Future<Directory?> _resolveTocCacheDirectory() {
    return _tocCacheDirFuture ??= () async {
      try {
        final base =
            await (tocCacheDirectoryProvider?.call() ??
                getApplicationSupportDirectory());
        if (base == null) return null;
        final dir = Directory(p.join(base.path, 'legado_toc_cache'));
        if (!await dir.exists()) await dir.create(recursive: true);
        return dir;
      } catch (_) {
        return null;
      }
    }();
  }

  Future<List<LegadoChapterItem>?> _readDiskToc(
    String cacheKey,
    int? login,
  ) async {
    try {
      final dir = await _resolveTocCacheDirectory();
      if (dir == null) return null;
      final file = File(p.join(dir.path, '$cacheKey.json'));
      if (!await file.exists()) return null;
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return null;
      if (decoded['v'] != _tocDiskCacheVersion || decoded['key'] != cacheKey) {
        return null;
      }
      final savedAt = decoded['savedAt'];
      if (savedAt is! int ||
          DateTime.now().millisecondsSinceEpoch - savedAt >
              _tocDiskCacheTtl.inMilliseconds) {
        return null;
      }
      final rows = decoded['chapters'];
      if (rows is! List || rows.isEmpty) return null;
      final out = <_TocRow>[];
      for (final row in rows) {
        if (row is! List || row.length < 5) return null;
        final title = row[0];
        final url = row[1];
        if (title is! String || url is! String || url.isEmpty) return null;
        out.add((
          title: title,
          url: url,
          isVolume: row[2] == true,
          isVip: row[3] == true,
          isPay: row[4] as bool?,
          updateTime: row.length > 5 && row[5] is String
              ? row[5] as String
              : '',
          vipKnown: row.length > 6 && row[6] == true,
          variables: const <String, String>{},
        ));
      }
      return out.isEmpty ? null : _orderedChapters(out, login: login);
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeDiskToc(
    String cacheKey,
    List<LegadoChapterItem> chapters,
  ) async {
    if (chapters.isEmpty) return;
    try {
      final dir = await _resolveTocCacheDirectory();
      if (dir == null) return;
      final file = File(p.join(dir.path, '$cacheKey.json'));
      // A disk hit must never return chapter URLs without their runtime
      // variables. Re-evaluate these catalogues after a cold start instead.
      if (chapters.any(
        (c) =>
            c.ruleVariables.isNotEmpty ||
            c.bookVariables.isNotEmpty ||
            c.bookVariable?.assigned == true ||
            c.directoryBook != null,
      )) {
        if (await file.exists()) await file.delete();
        return;
      }
      final payload = jsonEncode({
        'v': _tocDiskCacheVersion,
        'key': cacheKey,
        'savedAt': DateTime.now().millisecondsSinceEpoch,
        'chapters': [
          for (final c in chapters)
            [
              c.title,
              c.url,
              c.isVolume,
              c.isVip,
              c.payKnown ? c.isPay : null,
              c.updateTime,
              c.vipKnown,
            ],
        ],
      });
      final tmp = File(
        p.join(
          dir.path,
          '$cacheKey.${DateTime.now().microsecondsSinceEpoch}.tmp',
        ),
      );
      await tmp.writeAsString(payload, flush: false);
      await tmp.rename(file.path);
      await _pruneDiskTocCache(dir);
    } catch (_) {
      // Disk cache is an optimization; never fail a directory load for it.
    }
  }

  Future<void> _pruneDiskTocCache(Directory dir) async {
    try {
      final entries = <({File file, DateTime modified})>[];
      await for (final entity in dir.list()) {
        if (entity is File && entity.path.endsWith('.json')) {
          entries.add((file: entity, modified: await entity.lastModified()));
        }
      }
      if (entries.length <= _tocDiskCacheMaxFiles) return;
      entries.sort((a, b) => a.modified.compareTo(b.modified));
      for (final old in entries.take(entries.length - _tocDiskCacheMaxFiles)) {
        await old.file.delete();
      }
    } catch (_) {}
  }

  /// Parse `source.exploreUrl` supporting plain `Name::URL` lines, JSON array
  /// `[{"title":"...","url":"..."}]`, and dynamic `@js:` / `<js>` scripts.
  Future<List<LegadoExploreChannel>> parseExploreChannels(
    LegadoBookSource source, {
    Map<String, String>? infoMap,
    List<String> actions = const [],
  }) async {
    var raw = source.exploreUrl.trim();
    if (raw.isEmpty) return const [];

    final values = infoMap ?? <String, String>{};
    LegadoJsContext context() => LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      exploreInfoMap: values,
    );
    for (final action in actions) {
      if (action.isNotEmpty) await _js.eval(action, context());
    }
    final prefix = raw.length >= 4 ? raw.substring(0, 4).toLowerCase() : '';
    if (prefix == '@js:' || prefix == '<js>') {
      final ctx = context();
      final jsCode = prefix == '@js:'
          ? raw.substring(4)
          : raw.replaceAll(RegExp(r'^<js>|</js>$', caseSensitive: false), '');
      final evaluated = await _js.eval(jsCode, ctx);
      raw = evaluated is Map || evaluated is List
          ? jsonEncode(evaluated)
          : evaluated?.toString().trim() ?? '';
    }
    if (raw.isEmpty) return const [];

    final out = <LegadoExploreChannel>[];
    if (raw.startsWith('[') && raw.endsWith(']')) {
      Object? list;
      try {
        list = jsonDecode(raw);
      } on FormatException {
        // Legacy lists may end with a comma. Skip quoted spans entirely so
        // URL options, templates and titles retain their original punctuation.
        final normalized = raw.replaceAllMapped(
          RegExp(r'"(?:[^"\\]|\\.)*"|,\s*(?=[}\]])'),
          (m) => m[0]!.startsWith(',') ? '' : m[0]!,
        );
        try {
          list = jsonDecode(normalized);
        } on FormatException {
          throw const FormatException('发现频道列表 JSON 格式错误');
        }
      }
      if (list is! List) return const [];
      final controls = <LegadoExploreControl>[];
      final names = <String>{};
      for (final item in list.whereType<Map>()) {
        final control = LegadoExploreControl.parse(item);
        if (control == null || !names.add(control.title)) continue;
        controls.add(control);
        if (control.type == LegadoExploreControlType.button) continue;
        if (!values.containsKey(control.title) ||
            control.options.isNotEmpty &&
                !control.options.contains(values[control.title])) {
          values[control.title] = control.initial;
        }
      }
      final fields = List<LegadoExploreControl>.unmodifiable(controls);
      for (final item in list.whereType<Map>()) {
        if ((item['type'] ?? 'url') != 'url') continue;
        final title = (item['title'] ?? '').toString().trim();
        final url = (item['url'] ?? '').toString().trim();
        if (title.isNotEmpty && url.isNotEmpty) {
          out.add(
            LegadoExploreChannel(title: title, url: url, controls: fields),
          );
        }
      }
      return out;
    }

    for (final line in raw.split(RegExp(r'[\r\n]+|&&'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final sep = trimmed.indexOf('::');
      if (sep <= 0) continue;
      final title = trimmed.substring(0, sep).trim();
      final url = trimmed.substring(sep + 2).trim();
      if (title.isNotEmpty && url.isNotEmpty) {
        out.add(LegadoExploreChannel(title: title, url: url));
      }
    }
    return out;
  }

  Future<LegadoRequestSpec> _prepareRequestSpec(
    String rawTemplate,
    LegadoJsContext ctx,
  ) async {
    if (rawTemplate.startsWith(_directPost)) {
      final params = Uri.parse(rawTemplate).queryParameters;
      if (!params.containsKey('key') || ctx.source.searchUrl.trim().isEmpty) {
        throw StateError('无法恢复书籍搜索请求，请重新搜索');
      }
      ctx.baseUrl = ctx.source.bookSourceUrl;
      ctx.key = params['key']!;
      ctx.page = int.tryParse(params['page'] ?? '') ?? 1;
      rawTemplate = ctx.source.searchUrl;
    }
    final srcHeaders = await _js.resolveSourceHeaders(ctx);
    var template = rawTemplate.trim();
    // Keep quoted URL options (including webJs/bodyJs) outside the template
    // interpreter. Script segments can reference the previous segment via
    // result, and a following literal can substitute it with @result.
    final (path, _) = LegadoHttpClient.splitUrlAndOptions(
      template,
      page: ctx.page,
      key: ctx.key,
    );
    final scripts = RegExp(
      r'<js>([\s\S]*?)</js>|@js:([\s\S]*)',
      caseSensitive: false,
    ).allMatches(path);
    if (scripts.isNotEmpty) {
      var current = path;
      var cursor = 0;
      void literal(String text) {
        if (text.trim().isNotEmpty) {
          current = text.trim().replaceAll('@result', current);
        }
      }

      for (final m in scripts) {
        literal(path.substring(cursor, m.start));
        ctx.result = current;
        final value = await _js.eval(m[1] ?? m[2] ?? '', ctx);
        current = value?.toString().trim() ?? '';
        cursor = m.end;
      }
      literal(path.substring(cursor));
      template = current + template.substring(path.length);
    }
    final bindings = <String, String>{};
    if (template.contains('{{') && template.contains('}}')) {
      final expression = RegExp(r'\{\{(@get:\{[^}]*\}|[\s\S]*?)\}\}');
      var prefix = '__requestValue';
      while (template.contains(prefix)) {
        prefix = '_$prefix';
      }

      Future<String> expand(String text, {bool bind = false}) async {
        final sb = StringBuffer();
        var last = 0;
        for (final m in expression.allMatches(text)) {
          final inner = m[1]!.trim();
          // The builder handles charset encoding and numeric page values.
          if (inner == 'key' || inner == 'page' || inner == 'baseUrl') continue;
          sb.write(text.substring(last, m.start));
          final String value;
          if (inner.startsWith('@get:')) {
            final k = inner
                .substring(5)
                .trim()
                .replaceAll('{', '')
                .replaceAll('}', '');
            value = ctx.getVariable(k);
          } else if (inner.startsWith('@@')) {
            value = await _rules.evalString(
              inner.substring(2),
              content: ctx.content,
              ctx: ctx,
            );
          } else {
            final result = await _js.eval(inner, ctx);
            // AnalyzeUrl writes integral JS numbers without a decimal part.
            value = result is double && result.isFinite && result % 1 == 0
                ? result.toStringAsFixed(0)
                : result?.toString() ?? '';
          }
          if (bind) {
            // Bind only after splitting form fields or parsing JSON. For
            // example java.s2t(key) can return quotes, '&' or more '{{...}}'.
            final token = '{{$prefix${bindings.length}}}';
            bindings[token] = value;
            sb.write(token);
          } else {
            sb.write(value);
          }
          last = m.end;
        }
        sb.write(text.substring(last));
        return sb.toString();
      }

      Future<Object?> expandOption(Object? item, bool bind) async {
        if (item is String) return expand(item, bind: bind);
        if (item is List) {
          return [for (final v in item) await expandOption(v, bind)];
        }
        if (item is Map) {
          return {
            for (final e in item.entries)
              e.key: await expandOption(e.value, bind),
          };
        }
        return item;
      }

      final (url, options) = LegadoHttpClient.splitUrlAndOptions(
        template,
        page: ctx.page,
        key: ctx.key,
      );
      template = await expand(url);
      if (options.isNotEmpty) {
        final resolved = {
          for (final e in options.entries)
            e.key: await expandOption(
              e.value,
              e.key == 'body' || e.key == 'headers',
            ),
        };
        template = '$template,${jsonEncode(resolved)}';
      }
    }

    final spec = LegadoHttpClient.buildRequestSpec(
      template,
      baseUrl: ctx.baseUrl,
      key: ctx.key,
      page: ctx.page,
      variables: ctx.variables,
      expressionValues: bindings,
      sourceHeaders: srcHeaders,
    );
    return _js.applyUrlScript(spec, ctx);
  }

  void _checkSession(LegadoBookSource source, int version) {
    LegadoHttpCancellation.current?.check();
    LegadoBackgroundProbe.current?.check();
    if (version != _store.sessionVersion(source.sourceKey)) {
      throw StateError('书源「${source.bookSourceName}」登录状态已清除，请重新请求');
    }
  }

  Future<LegadoHttpResponse> _fetchPage(
    LegadoRequestSpec spec,
    LegadoJsContext ctx,
    String stage,
  ) async {
    final checkLogin = ctx.source.loginCheckJs.trim().isNotEmpty;
    final version = _store.sessionVersion(ctx.source.sourceKey);
    final raw = await _http.send(
      spec,
      source: ctx.source,
      bookStage: stage,
      deferStatusCheck: checkLogin,
    );
    // Body and login scripts start a new execution context. Do not hand a
    // response from before a session clear to a new script.
    _checkSession(ctx.source, version);
    ctx.baseUrl = raw.url;
    ctx.content = raw.body;
    final LegadoHttpResponse checked;
    try {
      final transformed = await _js.applyBodyScript(spec, raw, ctx);
      ctx.content = transformed.body;
      checked = await _js.checkLogin(transformed, ctx, stage);
    } catch (error) {
      // A login script can recover an HTTP failure. A script that cannot
      // parse that error page is not evidence of a broken extraction rule.
      LegadoHttpCancellation.current?.check();
      LegadoBackgroundProbe.current?.check();
      if (checkLogin &&
          classifyLegadoCheckError(error) == LegadoCheckIssue.rule) {
        LegadoHttpClient.checkStatus(raw, stage, webView: spec.useWebView);
      }
      rethrow;
    }
    if (checkLogin) {
      LegadoHttpClient.checkStatus(checked, stage, webView: spec.useWebView);
    }
    LegadoBackgroundProbe.current?.check();
    ctx.baseUrl = checked.url;
    ctx.content = checked.body;
    return checked;
  }

  /// Search books on a single Legado [source].
  Future<List<LegadoBookItem>> search(
    LegadoBookSource source,
    String keyword, {
    int page = 1,
  }) => _search(source, keyword, page: page);

  Future<List<LegadoBookItem>> _search(
    LegadoBookSource source,
    String keyword, {
    int page = 1,
    bool legacyListing = false,
  }) async {
    final rule = source.ruleSearch;
    if (!source.supportsSearch) {
      throw StateError('书源「${source.bookSourceName}」未配置搜索规则');
    }
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      key: keyword,
      page: page,
    );
    final spec = await _prepareRequestSpec(source.searchUrl, ctx);
    final sessionVersion = _store.sessionVersion(source.sourceKey);
    final resp = await _fetchPage(spec, ctx, '搜索');
    final directUrl = spec.method == 'POST' && !resp.redirected
        ? '$_directPost${Uri(queryParameters: {'key': keyword, 'page': '$page'}).query}'
        : resp.url;

    Future<List<LegadoBookItem>> detailBooks({bool fallback = false}) {
      return _searchDetail(
        source,
        resp,
        directUrl,
        ctx,
        sessionVersion,
        fallbackKeyword: fallback ? keyword : null,
      );
    }

    final pattern = source.bookUrlPattern.trim();
    var matchesDetail = false;
    var hasDetailPattern = false;
    if (pattern.isNotEmpty) {
      try {
        // Kotlin String.matches checks the entire address. A matching prefix
        // of a search URL (before ?searchid=...) is not a detail page.
        final matcher = RegExp('^(?:$pattern)\$');
        hasDetailPattern = true;
        // Keep existing path-only patterns, including query and fragment.
        final relative = pattern.startsWith('/') || pattern.startsWith('^/');
        final target = relative
            ? resp.url.replaceFirst(RegExp(r'^https?://[^/?#]+'), '')
            : resp.url;
        matchesDetail = matcher.hasMatch(target);
      } on FormatException {
        // An invalid optional pattern must not break normal list searches.
      }
    }
    if (rule == null || rule.bookList.trim().isEmpty) {
      return detailBooks();
    }
    if (matchesDetail) {
      final detail = await detailBooks();
      if (detail.isNotEmpty) return detail;
    }
    return _bookRows(
      rule,
      ctx,
      resp,
      sessionVersion,
      directUrl: directUrl,
      legacyListing: legacyListing,
      onEmpty: hasDetailPattern
          ? null
          : () => detailBooks(fallback: !resp.redirected),
    );
  }

  Future<List<LegadoBookItem>> _bookRows(
    LegadoSearchRule rule,
    LegadoJsContext page,
    LegadoHttpResponse response,
    int sessionVersion, {
    String? directUrl,
    String? channelUrl,
    bool legacyListing = false,
    List<String> choices = const [],
    Future<List<LegadoBookItem>> Function()? onEmpty,
  }) async {
    // BookList deduplicates before reversing, so the first matching edition
    // stays authoritative even on channels presented in reverse order.
    final list = rule.bookList.trim();
    final reverse = list.startsWith('-') && !list.startsWith('--');
    final selector = reverse ? list.substring(1).trim() : list;
    final elements = await _rules.evalElements(
      selector.replaceFirst(RegExp(r'^\+'), '').trimLeft(),
      content: page.content,
      ctx: page,
      retainNodes: true,
    );
    // Legado's BookList falls back on an empty selector, even without a
    // redirect. Rows with missing names still belong to a list page.
    if (elements.isEmpty && onEmpty != null) return onEmpty();
    final items = <LegadoBookItem>[];
    // Keep the original row identity used by older shelf records even when
    // the display fields and the values exposed to scripts lose a byline.
    final originalRows = <String, (String, String)>{};
    // A discovery channel can contain dynamic headers or an encoded POST.
    // Keep a fingerprint and resolve it again from the installed source.
    late final origin = Uri(
      queryParameters: {
        if (channelUrl == null)
          'key': page.key
        else
          'channel': sha256.convert(utf8.encode(channelUrl)).toString(),
        if (choices.isNotEmpty) 'choices': choices.join(','),
        'page': '${page.page}',
      },
    ).query;
    // Omit the query for static readers. A result URL may itself supply
    // request options that use variables, independently of the source rules.
    late final needsRow = _mayReadListVariables(page.source);
    _DirectPage? directPage;
    final reported = <String>{};
    for (final (index, element) in elements.indexed) {
      final row = page.row();
      final el = _rules.bindRow(element, row);
      Future<String> field(String rule, {bool isUrl = false}) =>
          _rules.evalString(rule, content: el, ctx: row, isUrl: isUrl);

      Future<String> optional(
        String label,
        String selector, {
        bool tags = false,
        bool isUrl = false,
      }) async {
        if (selector.isEmpty) return '';
        // Assignments belong to the row, even when the display value is
        // optional. Let assignment failures propagate before parsing it.
        final display = LegadoRuleEngine.hasPutRules(selector)
            ? await _rules.applyPutRules(selector, content: el, ctx: row)
            : selector;
        final base = row.baseUrl;
        try {
          if (tags) return await _readKind(display, el, row);
          return await field(display, isUrl: isUrl);
        } catch (error) {
          _checkSession(page.source, sessionVersion);
          if (row.baseUrl != base || !_listingParseError(error, display)) {
            rethrow;
          }
          // If a script can share state with a dynamic URL, continuing
          // could reuse a previous row's cached URL and merge two books.
          if (!isLegadoElementIndexError(error) &&
              _readerScript.hasMatch(rule.bookUrl) &&
              _readerScript.hasMatch(display) &&
              (page.source.jsLib.isNotEmpty ||
                  _listingState.hasMatch(display))) {
            rethrow;
          }
          // Report only the first failure per field and page. Exception
          // messages can include script input, search terms or signed URLs.
          if (reported.add(label)) {
            final stage = channelUrl == null ? '搜索' : '发现';
            AppLog.w(
              'legado',
              '$stage第 ${page.page} 页第 ${index + 1} 项$label规则解析失败，'
                  '已留空（${error.runtimeType}）',
            );
          }
          return '';
        }
      }

      final rawName = await field(rule.name);
      final name = cleanLegadoBookName(rawName);
      if (name.isEmpty) continue;
      // Older locators can be built by scripts using the unformatted fields.
      // Replay that input once, without accepting a new URL on title alone.
      row.book['name'] = legacyListing ? rawName : name;
      final rawAuthor = await field(rule.author);
      final author = cleanLegadoBookAuthor(rawAuthor);
      row.book['author'] = legacyListing ? rawAuthor : author;
      // The URL may depend on variables stored by the other metadata rules.
      row.book['kind'] = await optional('分类', rule.kind, tags: true);
      final words = await optional('字数', rule.wordCount);
      final scriptWords = _scriptWordCount(words);
      row.book['wordCount'] = scriptWords;
      row.book['latestChapterTitle'] = await optional('最新章节', rule.lastChapter);
      row.book['intro'] = cleanLegadoIntro(await optional('简介', rule.intro));
      final cover = await optional('封面', rule.coverUrl, isUrl: true);
      if (cover.isNotEmpty) row.book['coverUrl'] = cover;
      final url = await field(rule.bookUrl, isUrl: true);
      final samePage = url.isEmpty || url == response.url;
      // Later rules, including bookUrl, can edit previously parsed fields.
      final book = LegadoBookItem(
        sourceUrl: page.source.sourceId,
        sourceName: page.source.bookSourceName,
        bookUrl: samePage ? (directUrl ?? response.url) : url,
        name: name,
        author: author,
        intro: row.book['intro'] as String,
        kind: row.book['kind'] as String,
        lastChapter: row.book['latestChapterTitle'] as String,
        coverUrl: row.book['coverUrl'] as String? ?? '',
        wordCount: row.book['wordCount'] == scriptWords
            ? words
            : row.book['wordCount'] as String,
        wordCountLiteral: row.book['wordCount'] != scriptWords,
        reverseToc: row.book['reverseToc'] == true,
        ruleVariables: _snapshot(row.variables),
        bookVariable: row.bookVariable.assigned ? row.bookVariable : null,
        listOrigin:
            (row.variables.isNotEmpty || row.bookVariable.assigned) &&
                (samePage || needsRow || _readerScript.hasMatch(url))
            ? origin
            : '',
      );
      final key = book.bookUrl.trim();
      final original = originalRows[key];
      if (original == null) {
        if (book.listOrigin.isNotEmpty || (author.isEmpty && rawName != name)) {
          originalRows[key] = (rawName.trim(), rawAuthor.trim());
        }
      } else if (original.$2.isEmpty && rawAuthor.trim().isNotEmpty) {
        originalRows[key] = (original.$1, rawAuthor.trim());
      }
      if (samePage) {
        _directPages[book] = directPage ??= _directPage(
          page.source,
          response,
          sessionVersion: sessionVersion,
        );
      }
      items.add(book);
    }
    final books = mergeLegadoSearchBooks(items);
    // A duplicate row can supply the author. Identify the merged listing,
    // before the detail page has a chance to rename it.
    for (var i = 0; i < books.length; i++) {
      final book = books[i];
      final original = originalRows[book.bookUrl.trim()];
      if (original == null) continue;
      final hash = _listingHash(original.$1, original.$2);
      final prefix = book.listOrigin.isEmpty ? '' : '$origin&';
      final identity = legacyListing ? hash : 'v2.$hash';
      books[i] = book.copyWith(listOrigin: '${prefix}row=$identity');
    }
    return reverse ? books.reversed.toList(growable: false) : books;
  }

  static final _listingState = RegExp(
    r'\b(?:java|book|chapter|cache|source)\b',
  );

  static bool _listingParseError(Object error, String selector) {
    // A malformed selector can fail before its chained script is reached.
    if (isLegadoElementIndexError(error)) return true;
    // Loading a script library, login data or a WebView can itself throw
    // FormatException. Only accept it from a purely declarative rule.
    if (error is FormatException) return !_readerScript.hasMatch(selector);
    if (error is! JSError ||
        classifyLegadoCheckError(error) != LegadoCheckIssue.rule) {
      return false;
    }
    // js_interpreter also wraps explicit throws in JSException. Only the
    // interpreter's own faults carry the internal HostErrorName marker.
    if (error is JSException) {
      final value = error.value;
      if (value is! JSObject ||
          value.getInternalSlot('HostErrorName') != error.name) {
        return false;
      }
    }
    return const {
      'TypeError',
      'SyntaxError',
      'ReferenceError',
    }.contains(error.name);
  }

  // BookList and BookInfo both ask for the list of tags, even when the
  // selector points directly to a JSON array or returns an array from JS.
  Future<String> _readKind(
    String rule,
    Object content,
    LegadoJsContext ctx,
  ) async {
    final tags = await _rules.evalStringList(rule, content: content, ctx: ctx);
    return tags.join(',');
  }

  Future<String> _readDetailKind(
    String rule,
    Object content,
    LegadoJsContext ctx,
  ) async {
    if (rule.trim().isEmpty) return '';
    try {
      return await _readKind(rule, content, ctx);
    } on Exception catch (error) {
      ctx.logs.add('[kind] $error');
      return '';
    }
  }

  /// A search may have already delivered the detail document. Reuse it, so a
  /// second network request cannot change the result or repeat a POST.
  Future<List<LegadoBookItem>> _searchDetail(
    LegadoBookSource source,
    LegadoHttpResponse response,
    String bookUrl,
    LegadoJsContext page,
    int sessionVersion, {
    String? fallbackKeyword,
  }) => withSession(source, () async {
    // The response may predate a session clear while waiting for this slot.
    _checkSession(source, sessionVersion);
    final rule = source.ruleBookInfo;
    if (rule == null || rule.name.trim().isEmpty) {
      return const <LegadoBookItem>[];
    }
    final book = LegadoBookItem(
      sourceUrl: source.sourceId,
      sourceName: source.bookSourceName,
      bookUrl: bookUrl,
      name: '',
      ruleVariables: _snapshot(page.variables),
      bookVariable: page.bookVariable.assigned ? page.bookVariable : null,
    );
    final speculative = fallbackKeyword != null;
    final ctx = _detailContext(source, book, speculative: speculative);
    final LegadoBookItem item;
    try {
      item = await _parseBookInfo(source, book, rule, ctx, response);
    } catch (error) {
      _checkSession(source, sessionVersion);
      // An ordinary empty search page need not satisfy the detail schema.
      // Explicit detail routes, network failures and challenges stay visible.
      if (speculative &&
          classifyLegadoCheckError(error) == LegadoCheckIssue.rule) {
        return const [];
      }
      rethrow;
    }
    LegadoHttpCancellation.current?.check();
    LegadoBackgroundProbe.current?.check();
    if (item.name.isEmpty) return const <LegadoBookItem>[];
    // Broad selectors such as h1 also match search headings and error pages.
    // A speculative result needs a title match or independent book metadata.
    if (fallbackKeyword != null &&
        item.name != cleanLegadoBookName(fallbackKeyword) &&
        item.author.isEmpty &&
        item.lastChapter.isEmpty &&
        item.wordCount.isEmpty &&
        (item.tocUrl.isEmpty || item.tocUrl == bookUrl)) {
      return const <LegadoBookItem>[];
    }
    if (ctx.pendingSourceVariable case final variable?) {
      _checkSession(source, sessionVersion);
      await _store.setSourceVariable(source.sourceKey, variable);
    }
    _rememberInitialization(source, item);
    _directPages[item] = _directPage(
      source,
      response,
      sessionVersion: sessionVersion,
    );
    return [item];
  });

  static String _listingHash(String first, String second) =>
      sha256.convert(utf8.encode(jsonEncode([first, second]))).toString();

  static final _reGetBook = RegExp(r'\bjava\s*\.\s*reGetBook\s*\(');

  static bool _legacyListing(LegadoBookItem book) {
    final row = Uri.splitQueryString(book.listOrigin)['row'];
    if (row != null) return !row.startsWith('v2.');
    return book.name != cleanLegadoBookName(book.name) ||
        book.author != cleanLegadoBookAuthor(book.author);
  }

  static String _rowIdentity(LegadoBookItem book) {
    final row = Uri.splitQueryString(book.listOrigin)['row'];
    if (row == null) return _listingHash(book.name.trim(), book.author.trim());
    return row.startsWith('v2.') ? row.substring(3) : row;
  }

  static List<String> _choiceHashes(
    List<LegadoExploreControl> controls,
    Map<String, String> values,
  ) => [
    for (final control in controls)
      if (control.type == LegadoExploreControlType.select ||
          control.type == LegadoExploreControlType.toggle)
        if (values[control.title] case final value?
            when control.options.contains(value))
          _listingHash(control.title, value),
  ];

  /// Fetch books from a single explore channel URL.
  Future<List<LegadoBookItem>> explore(
    LegadoBookSource source,
    String channelUrl, {
    int page = 1,
    Map<String, String> infoMap = const {},
    List<LegadoExploreControl> controls = const [],
  }) => _explore(
    source,
    channelUrl,
    page: page,
    infoMap: infoMap,
    controls: controls,
  );

  Future<List<LegadoBookItem>> _explore(
    LegadoBookSource source,
    String channelUrl, {
    required int page,
    required Map<String, String> infoMap,
    required List<LegadoExploreControl> controls,
    bool legacyListing = false,
  }) async {
    // Both rule types use the same fields. Empty explore fields inherit
    // the search defaults, including a missing list selector.
    final rule = LegadoSearchRule.fromJson({
      ...?source.ruleSearch?.toJson(),
      ...?source.ruleExplore?.toJson(),
    });
    if (rule.bookList.trim().isEmpty) {
      throw StateError('书源「${source.bookSourceName}」未配置发现解析规则');
    }
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      page: page,
      exploreInfoMap: Map.of(infoMap),
    );
    final spec = await _prepareRequestSpec(channelUrl, ctx);
    final sessionVersion = _store.sessionVersion(source.sourceKey);
    final resp = await _fetchPage(spec, ctx, '发现');
    // Only remember choices that can be reconstructed from the installed
    // source. Never store free text, action results or the script's infoMap.
    return _bookRows(
      rule,
      ctx,
      resp,
      sessionVersion,
      channelUrl: channelUrl,
      legacyListing: legacyListing,
      choices: _choiceHashes(controls, infoMap),
    );
  }

  // A new URL is acceptable only when the source asks for precise search.
  // Don't guess between multiple editions or migrate on title alone.
  static LegadoBookItem? _preciseMatch(
    LegadoBookItem book,
    List<LegadoBookItem> rows,
  ) {
    final author = cleanLegadoBookAuthor(book.author);
    final title = cleanLegadoBookName(book.name);
    // Without an independent author field, the original title byline may
    // be the only evidence that a site has reused this address.
    late final identity = _rowIdentity(book);
    final matches = rows.where(
      (row) =>
          row.sourceUrl == book.sourceUrl &&
          row.name.trim() == title &&
          row.author.trim() == author &&
          (author.isNotEmpty || identity == _rowIdentity(row)),
    );
    final exact = matches
        .where((row) => row.bookUrl == book.requestUrl)
        .firstOrNull;
    if (exact != null) return exact;
    return author.isNotEmpty && matches.length == 1 ? matches.single : null;
  }

  static final _readerScript = RegExp(
    r'@get:|@(?:web)?js:|<(?:web)?js>|\{\{|(?:java|book|chapter)\s*\.',
    caseSensitive: false,
  );

  static bool _mayReadListVariables(LegadoBookSource source) {
    if (source.jsLib.isNotEmpty || source.loginCheckJs.isNotEmpty) return true;
    if (_readerScript.hasMatch(source.header)) return true;
    for (final rule in [
      source.ruleBookInfo?.toJson(),
      source.ruleToc?.toJson(),
      source.ruleContent?.toJson(),
      source.ruleComment?.toJson(),
    ]) {
      if (rule != null &&
          rule.values.whereType<String>().any(_readerScript.hasMatch)) {
        return true;
      }
    }
    return false;
  }

  /// List variables can contain session data. Recreate them using today's
  /// rules and session, without trusting a URL supplied by a shelf backup.
  Future<LegadoBookItem> _restoreListing(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    final version = _store.sessionVersion(source.sourceKey);
    if (book.ruleVariables.isNotEmpty ||
        !book.needsListingReplay ||
        book.bookVariable?.current(source.sourceKey, version) == true) {
      return book;
    }
    final origin = Uri.splitQueryString(book.listOrigin);
    final legacyListing = _legacyListing(book);
    var retryTitle = true;
    final page = int.tryParse(origin['page'] ?? '') ?? 1;
    final enabled = _enabledInStore(source);
    LegadoBookItem? sameBook(List<LegadoBookItem> rows) {
      _checkSession(source, version);
      _checkStillEnabled(source, enabled);
      final identity = origin['row'];
      final exact = rows.where((row) {
        if (row.scopedBookId != book.scopedBookId) return false;
        if (identity == null) return true;
        return _rowIdentity(row) == _rowIdentity(book);
      }).firstOrNull;
      if (exact != null) return exact;
      final update = source.ruleToc?.preUpdateJs ?? '';
      return _reGetBook.hasMatch(update) ? _preciseMatch(book, rows) : null;
    }

    LegadoBookItem? hit;
    if (origin['channel'] case final fingerprint?) {
      final values = <String, String>{};
      var channels = await parseExploreChannels(source, infoMap: values);
      final selected = origin['choices']?.split(',').toSet();
      if (selected != null && channels.isNotEmpty) {
        var changed = false;
        for (final control in channels.first.controls) {
          if (control.type != LegadoExploreControlType.select &&
              control.type != LegadoExploreControlType.toggle) {
            continue;
          }
          for (final option in control.options) {
            if (!selected.contains(_listingHash(control.title, option))) {
              continue;
            }
            if (values[control.title] != option) {
              values[control.title] = option;
              changed = true;
            }
            break;
          }
        }
        // A dynamic channel may generate a different URL for each choice.
        if (changed &&
            source.exploreUrl.trimLeft().startsWith(
              RegExp(r'(?:@js:|<js>)', caseSensitive: false),
            )) {
          channels = await parseExploreChannels(source, infoMap: values);
        }
      }
      final channel = channels
          .where(
            (item) =>
                sha256.convert(utf8.encode(item.url)).toString() == fingerprint,
          )
          .firstOrNull;
      if (selected != null &&
          (channel == null ||
              !_choiceHashes(
                channel.controls,
                values,
              ).toSet().containsAll(selected))) {
        throw StateError('原发现分组或筛选条件已变更，请重新选择书籍');
      }
      if (channel != null) {
        hit = sameBook(
          await _explore(
            source,
            channel.url,
            legacyListing: legacyListing,
            page: page,
            infoMap: values,
            controls: channel.controls,
          ),
        );
      }
    } else if (origin['key'] case final key? when source.supportsSearch) {
      final rows = await _search(
        source,
        key,
        page: page,
        legacyListing: legacyListing,
      );
      hit = sameBook(rows);
      retryTitle = rows.isEmpty || key != book.name || page != 1;
    }
    final title = cleanLegadoBookName(book.name);
    if (hit == null &&
        source.supportsSearch &&
        title.isNotEmpty &&
        retryTitle &&
        (origin['key'] != title || page != 1)) {
      hit = sameBook(
        await _search(source, title, legacyListing: legacyListing),
      );
    }
    if (hit == null) {
      throw StateError('未能恢复原书的搜索信息，请重新搜索并确认书籍');
    }
    final restored = book.copyWith(
      name: title,
      author: cleanLegadoBookAuthor(book.author),
      ruleVariables: hit.ruleVariables,
      bookVariable: hit.bookVariable,
      requestUrl: hit.bookUrl,
    );
    _directPages[restored] = _directPages[hit];
    return restored;
  }

  /// Fetch and enrich book details (`ruleBookInfo`), including optional `tocUrl`.
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) => bookInfoWithOptions(source, book);

  /// A caller restoring existing metadata can suppress source-driven renames.
  Future<LegadoBookItem> bookInfoWithOptions(
    LegadoBookSource source,
    LegadoBookItem book, {
    bool canReName = true,
  }) async {
    final login = _store.loginVersion(source.sourceKey);
    if (_staleBook(source, book)) book = book.copyWith(resetVariables: true);
    if (legadoBookFileExtension(book.requestUrl) != null) {
      return book.copyWith(downloadUrls: [book.requestUrl]);
    }
    if (source.ruleBookInfo == null &&
        legadoBookFileExtension(book.tocUrl) != null) {
      return book.copyWith(downloadUrls: [book.tocUrl]);
    }
    book = await _restoreListing(source, book);
    _checkLogin(source, login);
    final rule = source.ruleBookInfo;
    if (rule == null) return book;
    final ctx = _detailContext(source, book);
    final direct =
        _directPages[book] != null || book.requestUrl.startsWith(_directPost);
    var resp = _takeDirectPage(source, book);
    final sessionVersion = _store.sessionVersion(source.sourceKey);
    if (resp == null) {
      final spec = await _prepareRequestSpec(book.requestUrl, ctx);
      _checkLogin(source, login);
      resp = await _fetchPage(spec, ctx, '详情');
    }
    final info = await _parseBookInfo(
      source,
      book,
      rule,
      ctx,
      resp,
      canReName: canReName,
    );
    _checkLogin(source, login);
    _rememberInitialization(source, info);
    _freshDetails[info] = (source: source, login: login);
    final tocUrl = info.tocUrl.isEmpty ? info.requestUrl : info.tocUrl;
    final samePage =
        rule.tocUrl.trim().isNotEmpty && info.tocUrl == info.requestUrl;
    if (samePage ||
        (direct && (tocUrl == info.requestUrl || tocUrl == resp.url))) {
      _directPages[info] = _directPage(
        source,
        resp,
        sessionVersion: sessionVersion,
        tocOnly: true,
      );
    }
    return info;
  }

  LegadoJsContext _detailContext(
    LegadoBookSource source,
    LegadoBookItem book, {
    bool speculative = false,
  }) {
    if (!speculative && source.needsBookInitialization) {
      _initializedBooks.remove(source.sourceKey);
    }
    // A shelf URL carries no proof of the account that produced it. Do
    // not offer it as a fallback to a fresh account's directory script.
    final unverified =
        hasLoginDirectory(source) &&
        book.loginVersion != directoryLogin(source);
    return LegadoJsContext(
      source: source,
      baseUrl: book.requestUrl,
      deferSourceVariable: speculative,
      variables: Map.of(book.ruleVariables),
      bookVariable: book.bookVariable?.copy(),
      book: book._scriptBook(directory: unverified ? '' : book.tocUrl),
    );
  }

  /// File sources are opened explicitly from the manager. Its bounded GET
  /// already fetched the detail page, so do not request the same page again.
  Future<LegadoBookItem> fileDetails(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoHttpResponse response,
  ) => withSession(source, () async {
    final rule = source.ruleBookInfo;
    if (!source.isFileSource || rule == null || !source.enabled) {
      throw StateError('文件书源不可用');
    }
    return _parseBookInfo(
      source,
      book,
      rule,
      _detailContext(source, book),
      response,
    );
  });

  Future<LegadoBookItem> _parseBookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoBookInfoRule rule,
    LegadoJsContext ctx,
    LegadoHttpResponse resp, {
    bool canReName = true,
  }) async {
    final login = directoryLogin(source);
    ctx.baseUrl = resp.url;
    ctx.content = resp.body;
    final directPost = book.requestUrl.startsWith(_directPost);
    if (directPost) ctx.book['bookUrl'] = resp.url;

    Object body = resp.body;
    if (rule.init.trim().isNotEmpty) {
      body = await _rules.evalElement(rule.init, content: body, ctx: ctx);
      ctx.content = body is String ? body : jsonEncode(body);
    }

    Future<String> safeEval(String r, {bool isUrl = false}) async {
      if (r.trim().isEmpty) return '';
      try {
        return await _rules.evalString(
          r,
          content: body,
          ctx: ctx,
          isUrl: isUrl,
        );
      } catch (_) {
        return '';
      }
    }

    Future<String> resolveToc() async {
      final url = await safeEval(rule.tocUrl, isUrl: true);
      // A configured rule that no longer finds a separate directory points
      // back to this book. Keep the request identity across redirects.
      if ((url.isEmpty && (directPost || rule.tocUrl.trim().isNotEmpty)) ||
          (directPost && url == resp.url)) {
        return book.requestUrl;
      }
      return url;
    }

    final rename = canReName && rule.canReName.trim().isNotEmpty;
    final rawName = await safeEval(rule.name);
    final name = cleanLegadoBookName(rawName);
    if (name.isNotEmpty && (rename || book.name.isEmpty)) {
      ctx.book['name'] = name;
    }
    final author = cleanLegadoBookAuthor(await safeEval(rule.author));
    if (author.isNotEmpty && (rename || book.author.isEmpty)) {
      ctx.book['author'] = author;
    }

    Future<List<String>> files(String toc) async {
      final urls = <String>{if (legadoBookFileExtension(toc) != null) toc};
      if (rule.downloadUrls.trim().isNotEmpty) {
        try {
          urls.addAll(
            await _rules.evalStringList(
              rule.downloadUrls,
              content: body,
              ctx: ctx,
              isUrl: true,
            ),
          );
        } catch (error) {
          if (book.downloadOnly(source) ||
              classifyLegadoCheckError(error) != LegadoCheckIssue.rule) {
            rethrow;
          }
          AppLog.w('legado', '下载地址规则出错，已保留在线目录');
        }
      }
      return List.unmodifiable(urls.where((url) => url.trim().isNotEmpty));
    }

    // BookInfo evaluates each field against the book as populated so far.
    // An empty detail field leaves the corresponding listing value intact.
    final kind = await _readDetailKind(rule.kind, body, ctx);
    if (kind.isNotEmpty) ctx.book['kind'] = kind;
    final wordCount = await safeEval(rule.wordCount);
    final scriptWords = _scriptWordCount(wordCount);
    if (scriptWords.isNotEmpty) ctx.book['wordCount'] = scriptWords;
    final lastChapter = await safeEval(rule.lastChapter);
    if (lastChapter.isNotEmpty) ctx.book['latestChapterTitle'] = lastChapter;
    final intro = cleanLegadoIntro(await safeEval(rule.intro));
    if (intro.isNotEmpty) ctx.book['intro'] = intro;
    final coverUrl = await safeEval(rule.coverUrl, isUrl: true);
    if (coverUrl.isNotEmpty) ctx.book['coverUrl'] = coverUrl;
    final toc = source.isFileSource ? '' : await resolveToc();
    final downloads = await files(toc);
    _checkLogin(source, login);
    final assignedWords = ctx.book['wordCount'] as String;
    final replacedWords =
        assignedWords !=
        (scriptWords.isEmpty ? book._scriptWords : scriptWords);
    return book.copyWith(
      loginVersion: login,
      name: rename || book.name.isEmpty ? name : book.name,
      // A direct search detail has no list row to retain its sole byline.
      listOrigin:
          book.name.isEmpty &&
              book.listOrigin.isEmpty &&
              book.author.isEmpty &&
              author.isEmpty &&
              name != rawName
          ? 'row=v2.${_listingHash(rawName.trim(), '')}'
          : book.listOrigin,
      author: rename || book.author.isEmpty ? author : book.author,
      intro: ctx.book['intro'] as String,
      kind: ctx.book['kind'] as String,
      lastChapter: ctx.book['latestChapterTitle'] as String,
      coverUrl: ctx.book['coverUrl'] as String,
      allowEmptyMetadata: true,
      wordCount: replacedWords
          ? assignedWords
          : (scriptWords.isEmpty ? null : wordCount),
      wordCountLiteral: replacedWords,
      reverseToc: ctx.book['reverseToc'] == true,
      tocUrl: toc,
      downloadUrls: downloads,
      ruleVariables: _snapshot(ctx.variables),
      bookVariable: ctx.bookVariable.assigned ? ctx.bookVariable : null,
    );
  }

  void _rememberInitialization(LegadoBookSource source, LegadoBookItem info) {
    if (!source.needsBookInitialization) return;
    _initializedBooks[source.sourceKey] = (
      url: info.requestUrl,
      login: _store.loginVersion(source.sourceKey),
      variables: info.ruleVariables,
      raw: info.bookVariable,
    );
  }

  /// Fetch full chapter directory (`ruleToc`), following `nextTocUrl`
  /// pagination with cycle and max-page protection.
  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    final cached = await cachedToc(source, book);
    if (cached != null) {
      _directPages[book]?.discard();
      _freshDetails[book] = null;
      return cached;
    }
    return _loadAndCacheToc(source, book);
  }

  /// Explicit refresh always contacts the source and replaces both cache tiers
  /// only after a non-empty directory has been obtained.
  Future<List<LegadoChapterItem>> refreshToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    _directPages[book]?.discard();
    return _loadAndCacheToc(source, book);
  }

  bool _staleBook(LegadoBookSource source, LegadoBookItem book) =>
      book.loginVersion != null &&
      book.loginVersion != _store.loginVersion(source.sourceKey);

  void _checkLogin(LegadoBookSource source, int? version) {
    if (version != null && version != _store.loginVersion(source.sourceKey)) {
      throw StateError('书源「${source.bookSourceName}」登录状态已变更，请重新请求');
    }
  }

  Future<List<LegadoChapterItem>> _loadAndCacheToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    final version = _store.sessionVersion(source.sourceKey);
    final login = _store.loginVersion(source.sourceKey);
    final cacheKey = await _tocCacheKey(source, book);
    _checkSession(source, version);
    final chapters = await probeToc(source, book);
    LegadoBackgroundProbe.current?.check();
    _checkLogin(source, login);
    if (cacheKey != null &&
        version == _store.sessionVersion(source.sourceKey) &&
        chapters.any((chapter) => !chapter.isVolume)) {
      _rememberToc(cacheKey, chapters);
      await _writeDiskToc(cacheKey, chapters);
      _checkLogin(source, login);
    }
    return chapters;
  }

  // Assign indices and deterministic IDs only after merging all pages.
  // Use the same pass on disk restore to retain next-chapter boundaries.
  static List<LegadoChapterItem> _orderedChapters(
    List<_TocRow> ordered, {
    required int? login,
    Map<String, String> bookVariables = const {},
    LegadoBookVariable? bookVariable,
    LegadoBookItem? directoryBook,
    Map<String, dynamic> directoryEdits = const {},
  }) {
    final sharedVariable = bookVariable ?? LegadoBookVariable();
    final seen = <String>{};
    final shared = <String>{};
    for (final row in ordered) {
      if (!row.isVolume && !seen.add(row.url)) shared.add(row.url);
    }
    final occurrences = <(String, String), int>{};
    final first = ordered.indexWhere((row) => !row.isVolume);
    var next = 0;
    return List.generate(ordered.length, (index) {
      final row = ordered[index];
      if (next <= index) next = index + 1;
      while (next < ordered.length && ordered[next].isVolume) {
        next++;
      }
      return LegadoChapterItem(
        loginVersion: login,
        index: index,
        totalChapterNum: ordered.length,
        title: row.title,
        url: row.url,
        isVolume: row.isVolume,
        isVip: row.isVip,
        isPay: row.isPay,
        vipKnown: row.vipKnown,
        updateTime: row.updateTime,
        bookVariables: bookVariables,
        bookVariable: sharedVariable,
        directoryBook: directoryBook,
        directoryEdits: directoryEdits,
        ruleVariables: row.variables,
        nextChapterUrl: next < ordered.length ? ordered[next].url : '',
        wraparoundUrl:
            next == ordered.length &&
                first >= 0 &&
                index > first &&
                !row.isVolume
            ? ordered[first].url
            : '',
        sharedUrlOccurrence: shared.contains(row.url)
            ? occurrences.update(
                (row.url, row.title),
                (n) => n + 1,
                ifAbsent: () => 1,
              )
            : 0,
      );
    }, growable: false);
  }

  static bool _enabledFlag(String value) {
    final text = value.trim().toLowerCase();
    return !const {'', 'false', 'no', 'not', '0', '0.0', 'null'}.contains(text);
  }

  bool _enabledInStore(LegadoBookSource source) =>
      _store.findByUrl(source.sourceId)?.enabled == true;

  void _checkStillEnabled(LegadoBookSource source, bool wasEnabled) {
    // Validation also runs on disabled and not-yet-installed sources.
    if (wasEnabled && !_enabledInStore(source)) {
      throw StateError('书源「${source.bookSourceName}」已禁用或移除');
    }
  }

  /// Validate or debug a live directory without reading or replacing the
  /// user's cached catalogue.
  Future<List<LegadoChapterItem>> probeToc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    _checkLogin(source, book.loginVersion);
    if (book.downloadOnly(source)) {
      throw StateError('文件型书籍请在详情中下载并导入本地书架');
    }
    final rule = source.ruleToc;
    if (rule == null || rule.chapterList.trim().isEmpty) {
      throw StateError('书源「${source.bookSourceName}」未配置目录规则');
    }

    final original = book;
    final wasEnabled = _enabledInStore(source);
    final login = directoryLogin(source);
    final version = _store.sessionVersion(source.sourceKey);
    book = await _restoreListing(source, book);
    _checkLogin(source, login);
    String directoryUrl() =>
        book.tocUrl.isNotEmpty ? book.tocUrl : book.requestUrl;
    final rawList = rule.chapterList.trim();
    final reverse = rawList.startsWith('-') && !rawList.startsWith('--');
    final listRule = (reverse ? rawList.substring(1).trim() : rawList)
        .replaceFirst(RegExp(r'^\+'), '');
    final rows = <_TocRow>[];
    final hasChapterUrl = rule.chapterUrl.trim().isNotEmpty;
    final defaults = _bookVariables(source, original);
    final variables = Map.of(_bookVariables(source, book));
    final raw = _bookVariable(source, book)?.copy() ?? LegadoBookVariable();
    final preUpdate = rule.preUpdateJs.trim();
    // Older app rules used result to transform each fetched page. A regular
    // preUpdateJs prepares variables before the first directory request.
    final transformResponse =
        RegExp(r'\bresult\b').hasMatch(preUpdate) &&
        !RegExp(r'\b(refreshTocUrl|reGetBook)\b').hasMatch(preUpdate);
    final fresh = _freshDetails[book];
    final fromDetails =
        identical(fresh?.source, source) &&
        fresh?.login == _store.loginVersion(source.sourceKey);
    _freshDetails[book] = null;
    // The pre-update script, chapter rows and page continuations operate on
    // one book. Keep changes local to this directory, including on failure.
    final metadata = book._scriptBook(directory: directoryUrl());
    Map<String, dynamic> directoryEdits = const {};
    void applyMetadata() {
      final words = metadata['wordCount'] as String;
      final replacedWords = words != book._scriptWords;
      if (metadata['kind'] == book.kind &&
          metadata['reverseToc'] == book.reverseToc &&
          metadata['intro'] == book.intro &&
          metadata['coverUrl'] == book.coverUrl &&
          metadata['latestChapterTitle'] == book.lastChapter &&
          !replacedWords) {
        return;
      }
      final previous = book._scriptBook();
      directoryEdits = Map.unmodifiable({
        for (final key in const [
          'kind',
          'reverseToc',
          'intro',
          'coverUrl',
          'latestChapterTitle',
          'wordCount',
        ])
          if (metadata[key] != previous[key]) key: metadata[key],
      });
      book = book.copyWith(
        kind: metadata['kind'] as String,
        reverseToc: metadata['reverseToc'] == true,
        intro: metadata['intro'] as String,
        coverUrl: metadata['coverUrl'] as String,
        lastChapter: metadata['latestChapterTitle'] as String,
        wordCount: replacedWords ? words : null,
        wordCountLiteral: replacedWords,
        allowEmptyMetadata: true,
      );
    }

    if (preUpdate.isNotEmpty && !transformResponse) {
      var loaded = fromDetails;
      final update = LegadoJsContext(
        source: source,
        baseUrl: directoryUrl(),
        variables: variables,
        bookVariable: raw,
        book: metadata,
        fromBookInfo: fromDetails,
        reloadBook: ({required bool search}) async {
          if (!search && loaded) return;
          _checkSession(source, version);
          _checkStillEnabled(source, wasEnabled);
          applyMetadata();
          if (search) {
            final results = await _search(
              source,
              cleanLegadoBookName(book.name),
              legacyListing: _legacyListing(book),
            );
            final hit = _preciseMatch(book, results);
            if (hit == null) {
              throw StateError('不能唯一确认原书，请重新搜索');
            }
            book = book.copyWith(
              requestUrl: hit.bookUrl,
              kind: hit.kind,
              intro: hit.intro,
              coverUrl: hit.coverUrl,
              lastChapter: hit.lastChapter,
              wordCount: hit.wordCount,
              wordCountLiteral: hit.wordCountLiteral,
              ruleVariables: hit.ruleVariables,
              bookVariable: hit.bookVariable,
            );
            _directPages[book] = _directPages[hit];
            variables.addAll(book.ruleVariables);
            if (hit.bookVariable case final incoming?) {
              raw.mergeFrom(incoming, source.sourceKey, version);
            }
          }
          _checkSession(source, version);
          _checkStillEnabled(source, wasEnabled);
          book = await bookInfoWithOptions(
            source,
            book.copyWith(
              ruleVariables: _snapshot(variables),
              bookVariable: raw.assigned ? raw : null,
            ),
            canReName: false,
          );
          _checkSession(source, version);
          _checkStillEnabled(source, wasEnabled);
          variables.addAll(book.ruleVariables);
          if (book.bookVariable case final updated?) raw.replaceWith(updated);
          metadata.addAll(book._scriptBook(directory: directoryUrl()));
          directoryEdits = const {};
          loaded = true;
        },
      );
      await _js.eval(preUpdate, update);
      _checkSession(source, version);
    }
    final startUrl = directoryUrl();
    final pages = _PageQueue(startUrl, '目录');

    while (pages.hasNext) {
      final currentUrl = pages.take();

      final ctx = LegadoJsContext(
        source: source,
        baseUrl: currentUrl,
        page: pages.page,
        variables: variables,
        bookVariable: raw,
        book: metadata,
      );
      final directPost = currentUrl.startsWith(_directPost);
      final saved = pages.firstPage
          ? _takeDirectPage(source, book, forToc: true)
          : null;
      final LegadoHttpResponse resp;
      if (saved == null) {
        final spec = await _prepareRequestSpec(currentUrl, ctx);
        _checkLogin(source, login);
        _checkStillEnabled(source, wasEnabled);
        resp = await _fetchPage(spec, ctx, pages.stage);
      } else {
        resp = saved;
        ctx.baseUrl = resp.url;
        ctx.content = resp.body;
      }
      if (directPost) {
        ctx.page = pages.page;
        ctx.book['bookUrl'] = resp.url;
        ctx.book['tocUrl'] = resp.url;
      }
      if (!pages.accept(resp)) continue;

      dynamic body = resp.body;
      if (transformResponse) {
        ctx.result = body;
        final updated = await _js.eval(preUpdate, ctx);
        if (updated != null && updated.toString().isNotEmpty) {
          body = updated is List || updated is Map
              ? jsonEncode(updated)
              : updated.toString();
        }
      }

      final fallbackUrl = directPost ? currentUrl : resp.url;
      final elements = await _rules.evalElements(
        listRule,
        content: body,
        ctx: ctx,
        retainNodes: true,
      );
      if (pages.discoverNext && rule.nextTocUrl.trim().isNotEmpty) {
        final nextUrls = await _rules.evalStringList(
          rule.nextTocUrl,
          content: body,
          ctx: ctx,
          isUrl: true,
        );
        // BookChapterList removes the current page before choosing the first
        // continuation. A pager may include the selected page as a link.
        pages.addAll(nextUrls.where((url) => url != resp.url));
      }
      final controls = _TocControls(resp.url, body);
      for (final element in elements) {
        final row = ctx.row(isChapter: true);
        final el = _rules.bindRow(element, row);
        final title = await _rules.evalString(
          rule.chapterName,
          content: el,
          ctx: row,
        );
        if (title.isEmpty) continue;
        row.chapter['title'] = title;
        final url = await _rules.evalChapterUrl(
          rule.chapterUrl,
          content: el,
          ctx: row,
        );
        final updateTime = rule.updateTime.trim().isEmpty
            ? ''
            : (await _rules.evalString(
                rule.updateTime,
                content: el,
                ctx: row,
              )).trim();
        row.chapter['tag'] = updateTime;
        final volume =
            rule.isVolume.isNotEmpty &&
            _enabledFlag(
              await _rules.evalString(rule.isVolume, content: el, ctx: row),
            );
        row.chapter['isVolume'] = volume;
        if (!volume &&
            hasChapterUrl &&
            (url.isEmpty || controls.matches(el, url))) {
          continue;
        }
        final vipFlag = rule.isVip.trim().isEmpty
            ? ''
            : (await _rules.evalString(
                rule.isVip,
                content: el,
                ctx: row,
              )).trim();
        final vip = _enabledFlag(vipFlag);
        row.chapter['isVip'] = vip;
        final payFlag = rule.isPay.trim().isEmpty
            ? ''
            : (await _rules.evalString(
                rule.isPay,
                content: el,
                ctx: row,
              )).trim();
        rows.add((
          title: title,
          url: volume
              ? 'volume://${rows.length}'
              : (url.isEmpty ? fallbackUrl : url),
          isVolume: volume,
          isVip: vip,
          isPay: payFlag.isEmpty || payFlag.toLowerCase() == 'null'
              ? null
              : _enabledFlag(payFlag),
          vipKnown: vipFlag.isNotEmpty && vipFlag.toLowerCase() != 'null',
          updateTime: updateTime,
          variables: _snapshot(row.variables),
        ));
      }
    }

    // Legado keeps the last occurrence in reading order. A list of recent
    // updates often precedes the complete catalogue, even across pages.
    // A volume or an index-based chapter has no unique chapter URL.
    final seen = <String>{};
    final unique = [
      for (final row in reverse ? rows : rows.reversed)
        if (row.isVolume || !hasChapterUrl || seen.add(row.url)) row,
    ];
    // BookChapterList applies the book preference after choosing which
    // duplicate survives. A leading '-' in the rule still controls that choice.
    final ordered = (metadata['reverseToc'] == true ? unique : unique.reversed)
        .toList(growable: false);
    final tocVariables = _snapshot({
      for (final entry in variables.entries)
        if (defaults[entry.key] != entry.value) entry.key: entry.value,
    });
    // A changed snapshot is shared via directoryBook and excluded from the
    // disk cache. A read-only script leaves the original identity untouched.
    applyMetadata();
    final directoryBook =
        identical(book, original) && book.requestUrl == book.bookUrl
        ? null
        : book;
    if (rule.formatJs.trim().isEmpty || ordered.isEmpty) {
      _checkLogin(source, login);
      return _orderedChapters(
        ordered,
        login: login,
        bookVariables: tocVariables,
        bookVariable: raw,
        directoryBook: directoryBook,
        directoryEdits: directoryEdits,
      );
    }
    final titles = await _js.formatChapterTitles(rule.formatJs, [
      for (var i = 0; i < ordered.length; i++)
        {
          'index': i,
          'title': ordered[i].title,
          'url': ordered[i].url,
          'isVolume': ordered[i].isVolume,
          'isVip': ordered[i].isVip,
          'isPay': ordered[i].isPay ?? false,
          'tag': ordered[i].updateTime,
        },
    ]);
    _checkLogin(source, login);
    return _orderedChapters(
      [
        for (var i = 0; i < ordered.length; i++)
          (
            title: titles[i],
            url: ordered[i].url,
            isVolume: ordered[i].isVolume,
            isVip: ordered[i].isVip,
            isPay: ordered[i].isPay,
            vipKnown: ordered[i].vipKnown,
            updateTime: ordered[i].updateTime,
            variables: ordered[i].variables,
          ),
      ],
      login: login,
      bookVariables: tocVariables,
      bookVariable: raw,
      directoryBook: directoryBook,
      directoryEdits: directoryEdits,
    );
  }

  /// Fetch chapter text (`ruleContent`), following `nextContentUrl` pagination
  /// and applying `replaceRegex` cleanup into clean reader paragraphs.
  Future<LegadoChapterContent> content(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    final shared = chapter.bookVariable;
    if (shared == null || !_usesBookVariable(source)) {
      return _loadContent(source, book, chapter);
    }
    // A read-modify-write script needs the last completed chapter. Keep
    // prefetch parallel for unrelated directories and stateless rules.
    final gate = _variableGates[shared] ??= RequestGate(maxConcurrent: 1);
    final version = _store.sessionVersion(source.sourceKey);
    final request = LegadoHttpCancellation.current;
    try {
      return await gate.run(
        chapter.url,
        share: false,
        request: request,
        send: () {
          _checkSession(source, version);
          return _loadContent(source, book, chapter);
        },
      );
    } on BackendRequestAborted {
      request?.check();
      rethrow;
    }
  }

  Future<LegadoChapterContent> _loadContent(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    _checkLogin(source, chapter.loginVersion);
    if (book.downloadOnly(source)) {
      throw StateError('文件型书籍不能按在线章节读取，请先下载导入');
    }
    if (chapter.isVolume) {
      return LegadoChapterContent(
        title: chapter.title,
        paragraphs: [chapter.title],
        rawText: chapter.title,
      );
    }
    if (chapter.requiresPurchase) {
      throw StateError('本章为 VIP 章节，书源未确认已购。请从书籍详情前往原站确认权限，再刷新目录');
    }
    final rule = source.ruleContent;
    if (rule == null || rule.content.trim().isEmpty) {
      throw StateError('书源「${source.bookSourceName}」未配置正文规则');
    }

    // Offline text is served by the chapter cache before reaching here. For
    // an online miss, never execute a script with stale source state.
    final wasEnabled = _enabledInStore(source);
    final refreshed = chapter.directoryBook;
    final fromDirectory =
        refreshed != null && refreshed.scopedBookId == book.scopedBookId;
    if (fromDirectory) book = refreshed;
    final requiresSetup = source.needsBookInitialization;
    bool contextChanged() => requiresSetup && !_hasInitialization(source, book);
    if (contextChanged()) book = await bookInfo(source, book);
    _checkLogin(source, chapter.loginVersion);

    final nextChapter = chapter.nextChapterUrl.isEmpty
        ? chapter.wraparoundUrl
        : chapter.nextChapterUrl;
    final pages = _PageQueue(
      chapter.url,
      '正文',
      boundary: LegadoHttpClient.resolveUrl(chapter.url, nextChapter),
    );
    final parts = <String>[];
    final noticeHeadings = <String>{};
    LegadoChapterImages? images;
    var resolvedTitle = chapter.title;
    final variables = Map.of(chapter.ruleVariables);
    final bookVariables = {
      ..._bookVariables(source, book),
      ...chapter.bookVariables,
    };
    // Do not commit an append from a partial or rejected chapter.
    final session = _store.sessionVersion(source.sourceKey);
    final saved = chapter.bookVariable;
    final initial = saved?.assigned == true
        ? saved
        : _bookVariable(source, book);
    final raw = initial?.copy() ?? LegadoBookVariable();
    raw.applyTo(bookVariables, source.sourceKey, session);
    // All pages and the final title/replacement rules see the same writes,
    // without sharing a mutable map across parallel chapter requests.
    final metadata = book._scriptBook()
      ..['totalChapterNum'] = chapter.totalChapterNum;
    if (fromDirectory) metadata.addAll(chapter.directoryEdits);
    LegadoJsContext? firstContext;

    while (pages.hasNext) {
      final nextUrl = pages.take();
      final ctx = LegadoJsContext(
        source: source,
        baseUrl: nextUrl,
        page: pages.page,
        variables: variables,
        bookVariables: bookVariables,
        bookVariable: raw,
        book: metadata,
        chapter: {
          'title': chapter.title,
          'url': chapter.url,
          'index': chapter.index,
          'isVolume': chapter.isVolume,
          'isVip': chapter.isVip,
          'isPay': chapter.isPay,
          'tag': chapter.updateTime,
          'nextChapterUrl': nextChapter,
        },
      );
      var spec = await _prepareRequestSpec(nextUrl, ctx);
      if (spec.useWebView ||
          rule.webJs.trim().isNotEmpty ||
          rule.sourceRegex.trim().isNotEmpty) {
        // Explicit URL options take precedence over content-rule defaults.
        spec = spec.copyWith(
          useWebView: true,
          webJs: spec.webJs.isEmpty ? rule.webJs.trim() : spec.webJs,
          sourceRegex: spec.sourceRegex.isEmpty
              ? rule.sourceRegex.trim()
              : spec.sourceRegex,
        );
      }
      _checkLogin(source, chapter.loginVersion);
      _checkStillEnabled(source, wasEnabled);
      final resp = await _fetchPage(spec, ctx, pages.stage);
      if (!pages.accept(resp)) continue;
      if (pages.firstPage) {
        // BookContent uses a separate AnalyzeRule on the original first page
        // for subContent, replaceRegex and title. Page-local setContent must
        // not replace its document, but chapter and book variables are shared.
        firstContext = LegadoJsContext(
          source: source,
          baseUrl: resp.url,
          content: resp.body,
          variables: variables,
          bookVariables: bookVariables,
          bookVariable: raw,
          book: ctx.book,
          chapter: ctx.chapter,
        )..sourceHeaders = ctx.sourceHeaders;
      }

      final html = await _rules.evalString(
        rule.content,
        content: resp.body,
        ctx: ctx,
      );
      final chunk = html.length < 64 * 1024
          ? _htmlToPlainText(html)
          : await compute(_htmlToPlainText, html);
      _checkChapterBody(chunk, chapter.title, noticeHeadings);
      if (source.isTextSource && LegadoChapterImages.hasPictures(html)) {
        images ??= LegadoChapterImages();
        await images.add(parts.length, html, resp.url, chunk);
      }
      if (chunk.isNotEmpty) parts.add(chunk);

      if (pages.discoverNext && rule.nextContentUrl.trim().isNotEmpty) {
        final nextList = await _rules.evalStringList(
          rule.nextContentUrl,
          content: resp.body,
          ctx: ctx,
          isUrl: true,
        );
        pages.addAll(nextList);
      }
    }

    if (contextChanged()) throw StateError('书源已切换书籍，请重新加载章节');
    if (firstContext == null) throw StateError('正文地址已跳转到下一章，未找到当前章节');
    if (source.bookSourceType == 0 && rule.subContent.trim().isNotEmpty) {
      // Online text sources append this field verbatim, including URL-like
      // text. It is not a second network request or a pagination link.
      final extra = await _rules.evalString(
        rule.subContent,
        content: firstContext.content,
        ctx: firstContext,
      );
      if (extra.isNotEmpty) parts.add(extra);
    }
    var fullText = parts.join('\n');
    final replacement = rule.replaceRegex.trim();
    if (replacement.isNotEmpty && fullText.isNotEmpty) {
      fullText = fullText.split('\n').map((line) => line.trim()).join('\n');
      // Preserve legacy sources with one replacement per line. A multiline
      // script or expression must be passed to the interpreter intact.
      final lines = const LineSplitter()
          .convert(replacement)
          .where((line) => line.trim().isNotEmpty);
      final rules = lines.every((line) => line.trimLeft().startsWith('##'))
          ? lines
          : [replacement];
      for (final replace in rules) {
        fullText = await _rules.evalString(
          replace,
          content: fullText,
          ctx: firstContext,
          ruleContent: firstContext.content,
        );
      }
    }
    if (rule.title.trim().isNotEmpty) {
      final version = _store.sessionVersion(source.sourceKey);
      try {
        final title = await _rules.evalString(
          rule.title,
          content: firstContext.content,
          ctx: firstContext,
        );
        if (title.isNotEmpty) resolvedTitle = title;
      } catch (error) {
        // BookContent treats a title override as optional. A bad title rule
        // must not discard chapter text that was already read successfully.
        _checkSession(source, version);
        if (classifyLegadoCheckError(error) != LegadoCheckIssue.rule) rethrow;
        AppLog.w('legado', '正文标题规则出错，保留目录标题（${error.runtimeType}）');
      }
    }
    if (contextChanged()) throw StateError('书源已切换书籍，请重新加载章节');

    _checkChapterBody(fullText, chapter.title, noticeHeadings);
    // A later page can contain only the rule's title and a login prompt.
    // The title rule runs after pagination, when the full text may also
    // include genuine paragraphs from earlier pages.
    if (resolvedTitle != chapter.title &&
        noticeHeadings.any((h) => chapterTitlesMatch(h, resolvedTitle))) {
      throw StateError(_accessNoticeMessage);
    }
    final paragraphs = cleanLegadoParagraphs(fullText);

    var illustrated = images?.attach(parts, paragraphs);
    // EPUB sees only the catalogue title after a cold start. A title supplied
    // by the content rule must not turn a picture-only page into prose.
    if (illustrated != null &&
        resolvedTitle != chapter.title &&
        paragraphs.length == 1 &&
        chapterTitlesMatch(paragraphs.single, resolvedTitle)) {
      illustrated = illustrated.withoutLeadingTitle(resolvedTitle);
    }
    final content = LegadoChapterContent(
      title: resolvedTitle,
      paragraphs: paragraphs,
      rawText: paragraphs.join('\n\n'),
      illustrated: illustrated,
    );
    _checkLogin(source, chapter.loginVersion);
    if (raw.differsFrom(initial) && !content.isEmpty) {
      _checkSession(source, session);
      saved?.replaceWith(raw);
    }
    return content;
  }

  // Some sites return an HTTP 200 interstitial after a purchase expires.
  // Only reject standalone notices, not dialogue in a normal chapter.
  static final _accessNotice = RegExp(
    r'^(?:(?:本章(?:节)?|该章(?:节)?)(?:为|是)?(?:VIP|付费)?(?:章(?:节)?)?[,，。！!：:]?)?'
    r'(?:请(?:先)?|需要?|尚未|未)(?:登录|登陆|购买|订阅|付费|解锁|开通会员)'
    r'(?:本章(?:节)?|该章(?:节)?)?(?:(?:后)?(?:再|方可|才能|即可|才可|可)?(?:继续)?(?:查看|阅读|见)(?:本章(?:节)?|全文|正文|剩余内容)?)?[。！!…]*$',
    caseSensitive: false,
  );
  static final _errorNotice = RegExp(
    r'^(?:HTTP\s*)?(?:401 Unauthorized|403 Forbidden|404 Not Found|5\d\d (?:Bad Gateway|Internal Server Error|Service Unavailable|Gateway Timeout)|Access Denied|无权访问|暂无阅读权限|章节不存在)[。！!]*$',
    caseSensitive: false,
  );

  static bool isAccessNotice(String body) {
    final text = body.trim();
    if (text.length > 240) return false;
    return _accessNotice.hasMatch(text.replaceAll(RegExp(r'\s+'), '')) ||
        _errorNotice.hasMatch(text);
  }

  static const _accessNoticeMessage = '书源返回权限提示或错误页面，未缓存正文，请前往原站确认';

  static void _checkChapterBody(
    String body,
    String chapterTitle,
    Set<String> noticeHeadings,
  ) {
    final text = body.trim();
    if (!isAccessNotice(text)) {
      // The reader removes a repeated heading. Only ignore that same heading
      // here, never an arbitrary first paragraph of a short chapter.
      if (text.length > 512) return;
      final end = text.indexOf(RegExp(r'[\r\n]'));
      if (end < 1 || !isAccessNotice(text.substring(end))) return;
      final heading = text.substring(0, end);
      if (!chapterTitlesMatch(heading, chapterTitle)) {
        noticeHeadings.add(heading);
        return;
      }
    }
    throw StateError(_accessNoticeMessage);
  }

  /// Evaluate a `ruleComment` script with the reader's usual Legado globals.
  Future<String> _evalCommentRule(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem? chapter,
    String rule, {
    String content = '',
    String key = '',
    int page = 1,
    String commentId = '',
  }) async {
    _checkLogin(source, chapter?.loginVersion);
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: chapter?.url ?? book.bookUrl,
      book: {'name': book.name, 'author': book.author, 'bookUrl': book.bookUrl},
      chapter: chapter == null
          ? null
          : {
              'title': chapter.title,
              'url': chapter.url,
              'index': chapter.index,
            },
      key: key,
      page: page,
      commentId: commentId,
    );
    return _rules.evalString(rule, content: content, ctx: ctx);
  }

  /// Paragraph comment counts for a text chapter (bubble badges).
  ///
  /// The source returns bubbles keyed by the first 8 hex chars of the
  /// paragraph's MD5 (the 七猫 convention) or by paragraph ordinal. Buckets are
  /// matched against the same paragraph split the reader uses, so the text
  /// hash is computed here and [ParagraphIdeas.paraIndex] is the body ordinal
  /// the layout looks up.
  Future<ChapterIdeas> chapterIdeas(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
    String rawText,
  ) async {
    final rule = source.ruleComment;
    if (rule == null) return ChapterIdeas.empty;
    // A chapter discussion can be opened without a badge-count rule.
    const chapterOnly = ChapterIdeas(
      hasUncountedChapterComments: true,
      chapterEndParaIndex: legadoChapterEndParaIndex,
      paragraphs: [ParagraphIdeas(paraIndex: legadoChapterEndParaIndex)],
    );
    final fallback = rule.chapterComments.trim().isNotEmpty
        ? chapterOnly
        : ChapterIdeas.empty;
    if (!rule.hasIdeas) return fallback;
    dynamic decoded;
    try {
      final raw = await _evalCommentRule(
        source,
        book,
        chapter,
        rule.ideas,
        content: rawText,
      );
      if (raw.trim().isEmpty) return fallback;
      decoded = jsonDecode(raw);
    } catch (_) {
      return fallback;
    }
    if (decoded is! Map) return fallback;

    final counts = <String, int>{};
    final bubbles = decoded['bubbles'] ?? decoded['paragraphs'];
    if (bubbles is List) {
      for (final item in bubbles) {
        if (item is! Map) continue;
        final key = (item['key'] ?? item['p'] ?? item['id'] ?? '')
            .toString()
            .toLowerCase();
        final count = _legadoInt(item['count'] ?? item['c'] ?? item['n']);
        if (key.isNotEmpty && count > 0) counts[key] = count;
      }
    } else if (bubbles is Map) {
      for (final entry in bubbles.entries) {
        final key = entry.key.toString().toLowerCase();
        final value = entry.value;
        final count = value is Map
            ? _legadoInt(value['count'] ?? value['c'] ?? value['n'])
            : _legadoInt(value);
        if (key.isNotEmpty && count > 0) counts[key] = count;
      }
    }

    final texts = _legadoParagraphTexts(rawText, chapter.title);
    final paragraphs = <ParagraphIdeas>[];
    for (var i = 0; i < texts.length; i++) {
      final count = counts[_legadoParagraphKey(texts[i])];
      if (count != null && count > 0) {
        paragraphs.add(ParagraphIdeas(paraIndex: i, count: count));
      }
    }
    final rawChapterCount = decoded['chapterCount'] ?? decoded['chapter_count'];
    final chapterCount = _legadoInt(rawChapterCount);
    if (chapterCount > 0) {
      paragraphs.add(
        ParagraphIdeas(
          paraIndex: legadoChapterEndParaIndex,
          count: chapterCount,
        ),
      );
    }
    if (paragraphs.isEmpty && fallback.isEmpty) return ChapterIdeas.empty;
    return ChapterIdeas(
      itemVersion: (decoded['version'] ?? '').toString(),
      hasUncountedChapterComments:
          rawChapterCount == null && fallback.isNotEmpty,
      paragraphs: paragraphs.isEmpty
          ? fallback.paragraphs
          : List.unmodifiable(paragraphs),
      chapterEndParaIndex: legadoChapterEndParaIndex,
    );
  }

  /// One paragraph's comments (or the chapter-end bucket when [paraIndex] is
  /// [legadoChapterEndParaIndex]).
  Future<BookCommentPage> paragraphComments(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
    String rawText,
    int paraIndex,
    String? cursor,
  ) async {
    final rule = source.ruleComment;
    if (rule == null) return const BookCommentPage();
    final isChapter = paraIndex == legadoChapterEndParaIndex;
    final script = isChapter ? rule.chapterComments : rule.comments;
    if (script.trim().isEmpty) return const BookCommentPage();
    var key = '';
    if (!isChapter) {
      final texts = _legadoParagraphTexts(rawText, chapter.title);
      if (paraIndex < 0 || paraIndex >= texts.length) {
        return const BookCommentPage();
      }
      key = _legadoParagraphKey(texts[paraIndex]);
    }
    final page = _legadoCommentPageNumber(cursor);
    final raw = await _evalCommentRule(
      source,
      book,
      chapter,
      script,
      content: rawText,
      key: key,
      page: page,
    );
    return _parseLegadoCommentPage(raw, page);
  }

  /// One comment's replies for a paragraph, from an optional
  /// `ruleComment.replies` script. [cursor] is the opaque next-page cursor
  /// returned by the client's previous page (a decimal page number here).
  Future<CommentReplyPage> paragraphReplies(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
    String rawText,
    int paraIndex,
    String commentId,
    String? cursor,
  ) async {
    final rule = source.ruleComment;
    if (rule == null || !rule.hasReplies || commentId.isEmpty) {
      return CommentReplyPage.empty;
    }
    // Chapter-end comments (paraIndex == legadoChapterEndParaIndex) have no
    // body paragraph key; pass an empty key so the source can route replies to
    // its chapter-comment endpoint.
    var key = '';
    if (paraIndex != legadoChapterEndParaIndex) {
      final texts = _legadoParagraphTexts(rawText, chapter.title);
      if (paraIndex < 0 || paraIndex >= texts.length) {
        return CommentReplyPage.empty;
      }
      key = _legadoParagraphKey(texts[paraIndex]);
    }
    final page = _legadoCommentPageNumber(cursor);
    final raw = await _evalCommentRule(
      source,
      book,
      chapter,
      rule.replies,
      content: rawText,
      key: key,
      page: page,
      commentId: commentId,
    );
    return _parseLegadoReplyPage(raw, page);
  }

  /// Book reviews from an optional `ruleComment.reviews` script.
  Future<BookCommentPage> bookReviews(
    LegadoBookSource source,
    LegadoBookItem book, {
    String? cursor,
  }) async {
    final rule = source.ruleComment;
    if (rule == null || !rule.hasReviews) return const BookCommentPage();
    final page = _legadoCommentPageNumber(cursor);
    final raw = await _evalCommentRule(
      source,
      book,
      null,
      rule.reviews,
      page: page,
    );
    return _parseLegadoCommentPage(raw, page);
  }

  /// Real end-to-end source validation: Search/Explore → Detail → TOC → Content.
  Future<LegadoSourceCheckResult> validateSource(
    LegadoBookSource source, {
    String defaultKeyword = '我的',
  }) async {
    final sw = Stopwatch()..start();
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      List<LegadoBookItem> books = const [];
      if (source.supportsSearch) {
        books = await search(source, source.checkKeyword(defaultKeyword));
      } else if (source.supportsExplore) {
        final filters = <String, String>{};
        final channels = await parseExploreChannels(source, infoMap: filters);
        if (channels.isNotEmpty) {
          books = await explore(
            source,
            channels.first.url,
            infoMap: filters,
            controls: channels.first.controls,
          );
        }
      } else {
        return LegadoSourceCheckResult(
          sourceUrl: source.sourceId,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '规则校验',
          message: source.isTextSource ? '未配置搜索或发现规则' : source.managementLabel,
          issue: source.isTextSource
              ? LegadoCheckIssue.rule
              : LegadoCheckIssue.unsupported,
          checkedAtMs: now,
        );
      }

      if (books.isEmpty) {
        return LegadoSourceCheckResult(
          sourceUrl: source.sourceId,
          ok: false,
          searchHitCount: source.supportsSearch ? 0 : null,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '搜索/发现',
          message: '返回 0 条书籍结果',
          checkedAtMs: now,
        );
      }

      final detail = await bookInfo(source, books.first);
      final chapters = await probeToc(source, detail);
      final firstReadable = chapters
          .where((c) => !c.isVolume && !c.requiresPurchase)
          .firstOrNull;
      if (firstReadable == null) {
        return LegadoSourceCheckResult(
          sourceUrl: source.sourceId,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '目录解析',
          message: '未解析到章节目录',
          checkedAtMs: now,
        );
      }

      final chContent = await content(source, detail, firstReadable);
      final picturesOnly = chContent.onlyPictureLinks(firstReadable.title);
      if (chContent.isEmpty || picturesOnly) {
        return LegadoSourceCheckResult(
          sourceUrl: source.sourceId,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '正文解析',
          issue: picturesOnly
              ? LegadoCheckIssue.unsupported
              : LegadoCheckIssue.rule,
          message: picturesOnly
              ? LegadoChapterContent.unverifiedPictures
              : '首章正文为空',
          checkedAtMs: now,
        );
      }

      sw.stop();
      return LegadoSourceCheckResult(
        sourceUrl: source.sourceId,
        ok: true,
        elapsedMs: sw.elapsedMilliseconds,
        stage: '全链通过',
        message:
            '搜索 ${books.length} 本 · 目录 ${chapters.length} 章 · 正文 ${chContent.paragraphs.length} 段',
        checkedAtMs: now,
      );
    } catch (e) {
      sw.stop();
      return LegadoSourceCheckResult(
        sourceUrl: source.sourceId,
        ok: false,
        elapsedMs: sw.elapsedMilliseconds,
        stage: '链路异常',
        issue: classifyLegadoCheckError(e),
        message: legadoCheckErrorMessage(e),
        checkedAtMs: now,
      );
    }
  }

  static String _htmlToPlainText(String raw) {
    final text = raw
        .replaceAll(
          RegExp(
            r'<(script|style)\b[^>]*>[\s\S]*?</\1\s*>',
            caseSensitive: false,
          ),
          '',
        )
        .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '')
        .replaceAll(
          RegExp(
            r'</?(?:div|p|br|hr|h[1-6]|article|dd|dl)(?=[\s/>])[^>]*>',
            caseSensitive: false,
          ),
          '\n',
        )
        .replaceAll(RegExp(r'</?[a-zA-Z][\w:-]*(?=[\s/>])[^<>]*>'), '');
    // Decode entities once after stripping markup. Keep literal comparison
    // signs in source text from being interpreted as tags during decoding.
    final decoded = text.contains('&')
        ? parseFragment(text.replaceAll('<', '&lt;')).text ?? ''
        : text;
    // Adjacent end/start tags and pretty-printed markup still mark a single
    // paragraph boundary for whole-chapter replacement rules.
    return decoded
        .replaceAll('\u00a0', ' ')
        .replaceAll('\u3000', ' ')
        .replaceAll(RegExp(r'\n[ \t\r\n]*'), '\n')
        .trim();
  }
}

/// Pseudo paragraph index used for chapter-end comments in text-indexed ideas.
///
/// Larger than any real paragraph ordinal so it never collides with an inline
/// bubble, and it stays last in ascending order for the "本章评论" entry.
const int legadoChapterEndParaIndex = 1000000;

String _legadoParagraphKey(String text) =>
    md5.convert(utf8.encode(text)).toString().substring(0, 8);

List<String> _legadoParagraphTexts(String rawText, String chapterTitle) {
  final content = ChapterContent.fromPlainText(
    rawText,
  ).withoutLeadingTitle(chapterTitle);
  return [
    for (final block in content.blocks)
      if (block is ChapterParagraph) block.text,
  ];
}

int _legadoInt(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}

int _legadoCommentPageNumber(String? cursor) {
  final page = int.tryParse((cursor ?? '').trim()) ?? 1;
  return page > 0 ? page : 1;
}

// Legado page numbers start at one. Never repeat a page when a rule only
// specifies hasMore without providing a next page number.
int _legadoNextPage(Map decoded, int page) {
  if (decoded['hasMore'] != true) return 0;
  final next = _legadoInt(decoded['next'] ?? decoded['nextOffset']);
  if (next == 0) return page + 1;
  if (next <= page) throw const FormatException('评论页码未递增');
  return next;
}

BookCommentPage _parseLegadoCommentPage(String raw, int page) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) throw const FormatException('评论页格式错误');
  final list = decoded['comments'] ?? decoded['list'] ?? decoded['data'];
  final comments = <BookComment>[];
  if (list is! List) throw const FormatException('评论列表格式错误');
  for (final item in list) {
    if (item is! Map) continue;
    final text = (item['text'] ?? item['content'] ?? '').toString().trim();
    if (text.isEmpty) continue;
    comments.add(
      BookComment(
        id: (item['id'] ?? item['comment_id'] ?? '').toString(),
        text: text,
        userName: (item['user'] ?? item['userName'] ?? item['nickname'] ?? '书友')
            .toString(),
        userAvatar: parseCommentAvatarUrl(
          item['avatar'] ?? item['userAvatar'] ?? item['user_avatar'],
        ),
        userId: (item['userId'] ?? item['user_id'] ?? '').toString(),
        diggCount: _legadoInt(
          item['likes'] ?? item['diggCount'] ?? item['like_count'],
        ),
        replyCount: _legadoInt(
          item['replies'] ?? item['replyCount'] ?? item['reply_count'],
        ),
        dateSuffixText:
            (item['time'] ?? item['date'] ?? item['comment_time'] ?? '')
                .toString(),
        score: _legadoInt(item['score'] ?? item['eval_rating']),
      ),
    );
  }
  final total = _legadoInt(
    decoded['total'] ?? decoded['totalCount'] ?? decoded['count'],
  );
  final next = _legadoNextPage(decoded, page);
  return BookCommentPage(
    comments: List.unmodifiable(comments),
    // A page length is not the total. Let the consumer retain a known count.
    totalCount: total,
    hasMore: decoded['hasMore'] == true,
    nextOffset: next,
  );
}

CommentReplyPage _parseLegadoReplyPage(String raw, int page) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) throw const FormatException('评论页格式错误');
  final list =
      decoded['replies'] ??
      decoded['comments'] ??
      decoded['list'] ??
      decoded['data'];
  final replies = <CommentReply>[];
  if (list is! List) throw const FormatException('评论列表格式错误');
  for (final item in list) {
    if (item is! Map) continue;
    final text = (item['text'] ?? item['content'] ?? '').toString().trim();
    if (text.isEmpty) continue;
    final timeRaw = (item['time'] ?? item['createdAt'] ?? '').toString().trim();
    final replyTo = (item['replyTo'] ?? item['replyToUserName'] ?? '')
        .toString()
        .trim();
    final replyToId = (item['replyToId'] ?? item['replyToReplyId'] ?? '')
        .toString()
        .trim();
    replies.add(
      CommentReply(
        id: (item['id'] ?? item['comment_id'] ?? '').toString(),
        text: text,
        userName: (item['user'] ?? item['userName'] ?? item['nickname'] ?? '书友')
            .toString(),
        userId: (item['userId'] ?? item['user_id'] ?? '').toString(),
        userAvatar: parseCommentAvatarUrl(
          item['avatar'] ?? item['userAvatar'] ?? item['user_avatar'],
        ),
        diggCount: _legadoInt(
          item['likes'] ?? item['like_count'] ?? item['diggCount'],
        ),
        createdAt: timeRaw.isEmpty ? null : DateTime.tryParse(timeRaw),
        replyToUserName: replyTo,
        replyToReplyId: replyToId,
        replyToUserId: (item['replyToUserId'] ?? '').toString(),
        hasReplyTarget: replyTo.isNotEmpty || replyToId.isNotEmpty,
      ),
    );
  }
  final total = _legadoInt(
    decoded['total'] ?? decoded['totalCount'] ?? decoded['count'],
  );
  final next = _legadoNextPage(decoded, page);
  final hasMore = decoded['hasMore'] == true;
  return CommentReplyPage(
    replies: List.unmodifiable(replies),
    totalCount: total > 0 ? total : replies.length,
    hasMore: hasMore,
    cursor: hasMore && next > 0 ? '$next' : '',
  );
}
