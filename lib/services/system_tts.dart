import 'system_tts_file_synthesizer.dart';
import 'platform_channel.dart';
import 'platform_capabilities.dart';
import 'desktop_platform.dart';
import 'desktop_listening_volume.dart';
import 'linux_platform.dart';

import 'dart:async';
import 'dart:io';
import 'dart:typed_data' show Float32List;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/media_item.dart';
import '../models/text_replacement_rule.dart';
import 'book_replacement_context.dart';
import 'text_replacement_engine.dart';
import 'text_replacement_store.dart';
import 'api_client.dart';
import 'audio_playback_choice.dart';
import 'audio_preferences.dart';
import 'backend_transport.dart';
import 'book_cover_preferences.dart';
import 'chapter_cache_store.dart';
import 'chapter_text_formatter.dart';
import 'imported_book_store.dart';
import 'listening_session.dart';
import 'narration_sentence.dart';
import 'narration_roles.dart';
import 'narration_mix.dart';
import 'native_player.dart';
import 'ios_audio_session.dart';
import 'reader_style_store.dart';
import 'reader_chapter_order.dart';
import 'reader_history.dart';
import 'playback_clock.dart';
import 'reader_epub_document.dart';
import 'shuqi_reader_source.dart';
import 'library_store.dart';
import 'legado_http_tts_rule.dart';
import 'legado_http_tts_cache.dart';
import 'legado_http_tts_voice.dart';
import 'system_tts_voice_binding.dart';
import 'legado_http_tts_preview.dart';
import 'legado_http_tts_store.dart';
import 'legado_http_tts_synthesizer.dart';

class SystemTtsEngine {
  const SystemTtsEngine(this.package, this.label);
  final String package;
  final String label;
}

class SystemTtsVoice {
  const SystemTtsVoice({
    required this.name,
    required this.locale,
    required this.label,
    this.network = false,
    this.quality = 300,
  });

  final String name;
  final String locale;
  final String label;
  final bool network;
  final int quality;

  bool get isChinese {
    final lower = locale.toLowerCase();
    return lower.startsWith('zh') ||
        lower.startsWith('cmn') ||
        lower.startsWith('yue') ||
        lower.contains('hans') ||
        lower.contains('hant') ||
        lower.endsWith('-cn') ||
        lower.endsWith('_cn') ||
        lower.endsWith('-tw') ||
        lower.endsWith('-hk');
  }

  String get displayLabel {
    final base = label.trim().isNotEmpty ? label.trim() : name;
    return network ? '$base · 在线' : base;
  }

  static List<SystemTtsVoice> sortVoices(Iterable<SystemTtsVoice> voices) {
    final list = voices.toList();
    list.sort((a, b) {
      if (a.isChinese != b.isChinese) return a.isChinese ? -1 : 1;
      if (a.network != b.network) return a.network ? 1 : -1;
      if (a.quality != b.quality) return b.quality.compareTo(a.quality);
      return a.displayLabel.compareTo(b.displayLabel);
    });
    return List.unmodifiable(list);
  }
}

class SystemTts {
  static const _channel = AppMethodChannel('fqapp/system_tts');
  static const _events = AppEventChannel('fqapp/system_tts_events');
  static final events = _events.receiveBroadcastStream();

  static Future<T?> _call<T>(String method, [Object? arguments]) async {
    requireSystemTtsSupport();
    final pending = _channel.invokeMethod<T>(method, arguments);
    // Linux worker owns the operation until acknowledgement, including close.
    return isLinuxDesktop
        ? pending
        : pending.timeout(const Duration(seconds: 20));
  }

  static Future<({List<SystemTtsEngine> engines, String? defaultEngine})>
  engines() async {
    final data = await _call<Map<Object?, Object?>>('engines');
    return (
      engines: [
        for (final item in (data?['engines'] as List? ?? const []))
          if (item is Map)
            SystemTtsEngine(item['package'] as String, item['label'] as String),
      ],
      defaultEngine: data?['defaultEngine'] as String?,
    );
  }

  static Future<List<SystemTtsVoice>> voices({String? engine}) async {
    try {
      final raw = await _call<List<Object?>>('voices', {
        if (engine != null && engine.isNotEmpty) 'engine': engine,
      });
      final parsed = <SystemTtsVoice>[];
      final seen = <String>{};
      for (final item in raw ?? const []) {
        if (item is! Map) continue;
        final name = item['name']?.toString() ?? '';
        if (name.isEmpty || !seen.add(name)) continue;
        final locale = item['locale']?.toString() ?? '';
        final label = item['label']?.toString() ?? name;
        final network = item['network'] == true;
        final quality = item['quality'] is num
            ? (item['quality'] as num).toInt()
            : 300;
        parsed.add(
          SystemTtsVoice(
            name: name,
            locale: locale,
            label: label,
            network: network,
            quality: quality,
          ),
        );
      }
      return SystemTtsVoice.sortVoices(parsed);
    } on MissingPluginException {
      return const [];
    } catch (_) {
      return const [];
    }
  }

  static Future<int> initialize(SystemTtsPreferences prefs) async =>
      await _call<int>('initialize', {
        'engine': prefs.engine,
        'rate': prefs.rate,
        'pitch': prefs.safePitch,
        if (prefs.voice != null && prefs.voice!.isNotEmpty)
          'voice': prefs.voice,
        if (isLinuxDesktop && prefs.volume != null) 'volume': prefs.safeVolume,
      }) ??
      4000;

  /// Speaks [text] as utterance [id]. [queue] appends it behind the utterance
  /// already playing instead of cutting it off, which is what lets one sentence
  /// follow the previous one without a gap.
  static Future<void> speak(
    String text,
    String id, {
    bool queue = false,
    bool retryAfterIdle = false,
    Map<String, Object>? delivery,
  }) => _call<void>('speak', {
    'text': text,
    'id': id,
    'queue': queue,
    if (retryAfterIdle) 'retryAfterIdle': true,
    ...?delivery,
  });
  static Future<void> setVolume(double value) =>
      _call<void>('setVolume', {'volume': value});
  static Future<void> stop() => _call<void>('stop');

  /// Uses the same live rate control as the system media session.
  static Future<void> setRate(double rate) =>
      _call<void>('setRate', {'rate': rate.clamp(0.5, 3.0).toDouble()});

  static Future<void> setPitch(double pitch) =>
      _call<void>('setPitch', {'pitch': pitch.clamp(0.5, 2.0).toDouble()});

  static Future<void> setVoice(String? voice) =>
      _call<void>('setVoice', {'voice': voice});

  static Future<void> preview({
    required SystemTtsPreferences prefs,
    String text = '这是一段系统朗读试听，当前语速与音调已生效。',
  }) => _call<void>('preview', {
    'text': text,
    'engine': prefs.engine,
    'rate': prefs.rate,
    'pitch': prefs.safePitch,
    if (prefs.voice != null && prefs.voice!.isNotEmpty) 'voice': prefs.voice,
  });

  /// Stops the engine but **keeps** the audio focus: a pause must not abandon
  /// the focus, or the system never sends the GAIN that follows a call, and
  /// `focus_resume` can never bring the narration back.
  static Future<void> pause() => _call<void>('pause');
  static Future<void> shutdown() => _call<void>('shutdown');
  static Future<void> openSettings() => _call<void>('settings');

  static String errorMessage(Object error) => switch (error) {
    PlatformException(:final message) => message ?? '系统朗读失败，请检查引擎配置',
    MissingPluginException() => '当前平台不支持系统朗读',
    TimeoutException() => '朗读响应超时，请重试或更换引擎',
    StateError(:final message) => message,
    _ => '无法加载正文或朗读引擎，请重试',
  };
}

const Object _ttsPrefSentinel = Object();

class SystemTtsPreferences {
  const SystemTtsPreferences({
    this.engine,
    this.rate = 1,
    this.pitch = 1,
    this.voice,
    this.volume,
  });

  final String? engine;
  final double rate;
  final double pitch;
  final String? voice;

  /// 0..1 maps to libspeechd -100..100; null preserves the daemon default.
  final double? volume;

  double get safeRate => rate.isFinite ? rate.clamp(0.5, 3.0).toDouble() : 1.0;
  double get safePitch =>
      pitch.isFinite ? pitch.clamp(0.5, 2.0).toDouble() : 1.0;
  double get safeVolume =>
      volume?.isFinite == true ? volume!.clamp(0, 1).toDouble() : 1.0;

  SystemTtsPreferences copyWith({
    Object? engine = _ttsPrefSentinel,
    double? rate,
    double? pitch,
    Object? voice = _ttsPrefSentinel,
    Object? volume = _ttsPrefSentinel,
  }) => SystemTtsPreferences(
    engine: identical(engine, _ttsPrefSentinel)
        ? this.engine
        : engine as String?,
    rate: rate ?? this.rate,
    pitch: pitch ?? this.pitch,
    voice: identical(voice, _ttsPrefSentinel) ? this.voice : voice as String?,
    volume: identical(volume, _ttsPrefSentinel)
        ? this.volume
        : volume as double?,
  );

  static Future<SystemTtsPreferences> load() async {
    final sp = await SharedPreferences.getInstance();
    final rate = sp.getDouble('system_tts_rate') ?? 1.0;
    final pitch = sp.getDouble('system_tts_pitch') ?? 1.0;
    final voice = sp.getString('system_tts_voice');
    return SystemTtsPreferences(
      engine: sp.getString('system_tts_engine'),
      voice: voice != null && voice.isNotEmpty ? voice : null,
      volume: sp.containsKey('system_tts_volume')
          ? SystemTtsPreferences(
              volume: sp.getDouble('system_tts_volume'),
            ).safeVolume
          : null,
      rate: rate.isFinite ? rate.clamp(0.5, 3.0).toDouble() : 1.0,
      pitch: pitch.isFinite ? pitch.clamp(0.5, 2.0).toDouble() : 1.0,
    );
  }

  Future<void> save() async {
    final sp = await SharedPreferences.getInstance();
    if (engine == null || engine!.isEmpty) {
      await sp.remove('system_tts_engine');
    } else {
      await sp.setString('system_tts_engine', engine!);
    }
    if (voice == null || voice!.isEmpty) {
      await sp.remove('system_tts_voice');
    } else {
      await sp.setString('system_tts_voice', voice!);
    }
    await sp.setDouble('system_tts_rate', safeRate);
    await sp.setDouble('system_tts_pitch', safePitch);
    if (volume != null) await sp.setDouble('system_tts_volume', safeVolume);
  }
}

/// Builds the text the client TTS engines speak for one chapter: the chapter
/// title first, then the body paragraphs joined by '\n'.
///
/// The body has already had a leading title paragraph stripped by
/// [ChapterContent.withoutLeadingTitle], so a title that still matches the
/// first transformed body paragraph is not repeated (that paragraph is the
/// title the listener would hear anyway). A blank title contributes nothing.
/// [titleLength] is the length of the spoken title prefix inside [text] (0
/// when no separate title precedes the body); the character right after it is
/// the '\n' separator when a body follows.
({String text, int titleLength}) systemTtsSpokenText(
  String chapterTitle,
  List<ChapterBlock> bodyBlocks,
) {
  final paragraphs = bodyBlocks
      .whereType<ChapterParagraph>()
      .map((p) => p.text)
      .toList();
  final body = paragraphs.join('\n');
  final title = chapterTitle.trim();
  if (title.isEmpty) return (text: body, titleLength: 0);
  final firstBody = paragraphs
      .map((text) => text.trim())
      .firstWhere((text) => text.isNotEmpty, orElse: () => '');
  if (firstBody.isNotEmpty && chapterTitlesMatch(firstBody, title)) {
    return (text: body, titleLength: 0);
  }
  return (
    text: body.isEmpty ? title : '$title\n$body',
    titleLength: title.length,
  );
}

/// Length of the title prefix (the spoken title plus its '\n' separator)
/// that precedes the body in [systemTtsSpokenText] output, or 0 when the
/// body starts at offset 0.
int systemTtsTitlePrefixLength(
  String chapterTitle,
  List<ChapterBlock> bodyBlocks,
) {
  final spoken = systemTtsSpokenText(chapterTitle, bodyBlocks);
  if (spoken.titleLength <= 0) return 0;
  return spoken.text.length > spoken.titleLength ? spoken.titleLength + 1 : 0;
}

/// All sources are data/store references. No reader State or BuildContext is
/// retained when loading the following chapter after the reader has closed.
class SystemTtsBook {
  SystemTtsBook({
    required this.bookId,
    required this.title,
    this.coverUrl = '',
    required List<Chapter> chapters,
    required this.startIndex,
    required this.initialContent,
    this.outline,
    this.verifyEpubChapter,
    this.initialSourceOffset,
    this.startOffset = 0,
    this.localOnly = false,
    this.textLoader,
    this.cache,
    TextReplacementSnapshot? replacementSnapshot,
    TextReplacementStore? replacementStore,
    this.replacementContext,
    this.displayResolver,
    this.historyStore,
  }) : replacementStore = replacementStore ?? TextReplacementStore.instance,
       replacementSnapshot =
           replacementSnapshot ??
           (replacementStore ?? TextReplacementStore.instance).snapshot,
       chapters = List.unmodifiable(chapters);

  final String bookId;
  final String title;

  /// 当前书的封面地址：交给 `ListenKeepAliveService` 当通知大图与媒体卡封面，
  /// 与听书走同一条通路（官方 `dn2/i.java` 的 `setLargeIcon`）。空串时退回
  /// 应用图标。
  final String coverUrl;

  final List<Chapter> chapters;
  final int startIndex;
  final ChapterContent initialContent;
  final EpubChapterIndex? outline;
  final Future<void> Function(String chapterId)? verifyEpubChapter;
  final int? initialSourceOffset;
  final int startOffset;
  final bool localOnly;
  final Future<String> Function(Chapter)? textLoader;
  final ChapterCache? cache;
  final ReaderStore? historyStore;

  String get initialChapterId => chapters[startIndex].itemId;
  final TextReplacementSnapshot replacementSnapshot;
  final TextReplacementStore replacementStore;
  final TextReplacementContext? replacementContext;

  /// Optional final-display resolver shared with the reader. When present it
  /// must return a result whose `source` is [content] (the immutable original)
  /// and whose `content` is the AI/custom display text.
  final Future<TextReplacementResult> Function(
    ChapterContent content,
    Chapter chapter,
  )?
  displayResolver;

  Future<TextReplacementResult> loadDisplay(
    int index, {
    BackendRequest? request,
    TextReplacementCancellation? cancellation,
  }) async {
    final content = await load(index, request: request);
    final resolver = displayResolver;
    if (resolver != null) return resolver(content, chapters[index]);
    return TextReplacementEngine.instance.transform(
      source: content,
      chapterTitle: chapters[index].title,
      snapshot: replacementSnapshot,
      cancellation: cancellation,
      context:
          replacementContext ??
          bookReplacementContext(bookId: bookId, bookTitle: title),
      target: TextReplacementTarget.tts,
      includeTitle: false,
    );
  }

  Future<ChapterContent> load(int index, {BackendRequest? request}) async {
    final chapter = chapters[index];
    // The reader loads the style store before creating this book. Narration
    // only reads its edits, including after the reader page has closed.
    final styles = ReaderStyleStore.instance;
    final edited = styles.chapterContentEdit(bookId, chapter.itemId);
    if (edited != null) return ChapterContent.fromCacheText(edited);
    if (chapter.itemId == initialChapterId) return initialContent;
    final loader = textLoader;
    // The offline reader injects its chapter cache and a loader that reports
    // missing downloads. Imported TXT/EPUB files own their text instead.
    if (localOnly &&
        (ImportedBookStore.isLocalBookId(bookId) ||
            (cache == null && shuqiBookIdFromReaderId(bookId) == null))) {
      if (loader == null) throw StateError('本地书籍正文不可用');
      return ChapterContent.fromCacheText(await loader(chapter));
    }
    try {
      final cached = await (cache ?? ChapterCacheStore.instance).read(
        bookId: bookId,
        chapterId: chapter.itemId,
      );
      if (cached != null) {
        final content = ChapterContent.fromCacheText(cached);
        if (!content.withoutLeadingTitle(chapter.title).isEmpty) return content;
      }
    } catch (_) {
      // Online novels retain their normal network fallback on a cache miss.
    }
    if (loader != null) {
      return ChapterContent.fromCacheText(await loader(chapter));
    }
    if (localOnly) throw StateError('本地书籍正文不可用');
    if (request?.isCancelled ?? false) throw BackendRequestAborted('已停止朗读');
    return ApiClient.instance.withCancellation(
      request ?? BackendRequest(),
      () => ApiClient.instance.chapterContent(chapter.itemId),
    );
  }

  static String plainText(ChapterContent content, String title) =>
      systemTtsSpokenText(
        title,
        content.withoutLeadingTitle(title).blocks,
      ).text;
}

// Note: .agents/notes/implemented/feature/2026-10-15-system-tts.md
// The scope serializes ownership. Generations cancel deferred loads/play, and
// utterance IDs reject late callbacks after pause, chapter changes or shutdown.
class SystemTtsPlayback extends ChangeNotifier with WidgetsBindingObserver {
  SystemTtsPlayback(
    this.book, {
    required this.beforePlay,
    required this.onStop,
    this.httpRule,
    LegadoHttpTtsSynthesizer? httpSynthesizer,
    NativePlayer Function()? httpPlayerFactory,
    LegadoHttpTtsCache? httpCache,
    this.httpPrewarmNextChapter = true,
    this.preparationTimeout = const Duration(seconds: 60),
    PlaybackClock? clock,
  }) : _clock =
           clock ??
           PlaybackClock(
             readNative: isAndroidPlatform
                 ? NativePlayer.elapsedRealtime
                 : null,
           ),
       _httpCache = httpCache ?? _sharedHttpCache,
       _httpSynthesizer = httpSynthesizer ?? LegadoHttpTtsSynthesizer(),
       _httpPlayerFactory =
           httpPlayerFactory ?? (() => NativePlayer(audioOnly: true)),
       index = book.startIndex,
       _chapters = book.chapters,
       _history = ReaderHistory(book.historyStore ?? LibraryStore.instance);

  final Duration preparationTimeout;
  final PlaybackClock _clock;
  Timer? _preparationTimer;
  bool _preparationAborted = false;

  void _preparePlayback() {
    if (closed || _preparationTimer != null) return;
    _preparationAborted = false;
    _preparationTimer = Timer(preparationTimeout, () {
      _preparationTimer = null;
      if (closed) return;
      _preparationFailed(TimeoutException('朗读准备超时，请重试'));
    });
  }

  void _preparedPlayback() {
    _preparationTimer?.cancel();
    _preparationTimer = null;
  }

  void _preparationFailed(Object failure) {
    if (closed) return;
    _preparedPlayback();
    _preparationAborted = true;
    // A non-responsive bridge/decoder must not strand pause, close or retry.
    // Generation checks still retire every late result from the old queues.
    _notificationQueue = Future<void>.value();
    _pumps = Future<void>.value();
    unawaited(NativePlayer.stopListenForeground(owner: _mediaOwner));
    unawaited(_fail(failure));
  }

  final SystemTtsBook book;
  List<Chapter> _chapters;
  List<Chapter> get chapters => _chapters;
  int get canonicalIndex => _chapters.isEmpty || book.chapters.isEmpty
      ? 0
      : ReaderChapterOrder.instance.indexOfChapter(
          book.chapters,
          chapter.itemId,
        );
  final ReaderHistory _history;
  Future<void> _historyWrites = Future<void>.value();
  VoidCallback? _unsubscribeOrder;
  Timer? _historyTimer;
  TextReplacementResult? _displayContent;
  final Future<void> Function() beforePlay;
  final VoidCallback onStop;
  final LegadoHttpTtsRule? httpRule;
  late final bool _httpUsesSpeed = httpRule?.validate().usesSpeakSpeed ?? false;
  static final _sharedHttpCache = LegadoHttpTtsCache(
    directory: () async {
      final temporary = await getTemporaryDirectory();
      return Directory('${temporary.path}/fq-http-tts-cache-v1');
    },
  );
  final LegadoHttpTtsCache _httpCache;
  final bool httpPrewarmNextChapter;
  final LegadoHttpTtsSynthesizer _httpSynthesizer;
  final NativePlayer Function() _httpPlayerFactory;
  late final List<LegadoHttpTtsRule> _httpSourceSnapshots = List.unmodifiable(
    {
      for (final source in LegadoHttpTtsStore.instance.rules) source.id: source,
      for (final rule in [?httpRule]) rule.id: rule,
    }.values,
  );
  List<LegadoHttpTtsRule> get httpSources => _httpSourceSnapshots
      .where(
        (source) =>
            identical(source, httpRule) ||
            LegadoHttpTtsStore.instance.rules.any(
              (current) => identical(current, source),
            ),
      )
      .toList(growable: false);
  List<SystemTtsVoice> get httpVoices => [
    for (final source in httpSources)
      for (final tone in [null, ...source.speakers])
        SystemTtsVoice(
          name: HttpTtsVoiceBinding(
            source.id,
            toneId: tone?.id,
            emotionTag: source.selectedEmotionTag,
          ).encode(),
          locale: 'zh',
          label: '${source.name} · ${tone?.label ?? '默认音色'}',
          network: true,
        ),
  ];
  LegadoHttpTtsRule _resolveHttpVoice(String? voice) => voice == null
      ? httpRule!
      : HttpTtsVoiceBinding.decode(voice).resolve(httpSources);
  String httpVoiceLabel(String? voice) {
    if (voice == null) return '跟随默认 HTTP 音源';
    try {
      final rule = _resolveHttpVoice(voice);
      return [
        rule.name,
        rule.activeSpeaker?.label ?? '默认音色',
        if (rule.activeEmotion != null) rule.activeEmotion!.label,
      ].join(' · ');
    } catch (_) {
      return '音源或音色已失效，请重新选择';
    }
  }

  bool _nativeReady = false;
  bool _activeSystem = false;
  String? _nativeEngine;
  SystemTtsPreferences _systemDefaults = const SystemTtsPreferences();

  bool _voiceIsHttp(String? voice) =>
      voice == null ? isHttpTts : HttpTtsVoiceBinding.isEncoded(voice);
  bool get usesHttpVoices =>
      isHttpTts ||
      (_roles?.enabled == true &&
          _roles!.voices.values.any(HttpTtsVoiceBinding.isEncoded));
  bool _systemFileSynthesis = false;
  String? _fileDefaultEngine;
  final _fileSynthesizer = SystemTtsFileSynthesizer();
  bool get usesSystemAudioFiles => _systemFileSynthesis;
  bool get _usesAudioFiles => _systemFileSynthesis || usesHttpVoices;
  bool _voiceUsesFile(String? voice) =>
      _systemFileSynthesis || _voiceIsHttp(voice);
  bool get _currentUsesFile => _systemFileSynthesis || _currentIsHttp;

  bool get _currentIsHttp {
    final range = _queued[_speakingId] ?? _httpPaused?.range;
    return _voiceIsHttp(
      range == null ? null : _roles?.segment(range.start, range.end).voice,
    );
  }

  String roleVoiceLabel(String? voice) {
    if (voice == null) return isHttpTts ? '跟随默认 HTTP 音源' : '跟随系统音色';
    if (HttpTtsVoiceBinding.isEncoded(voice)) return httpVoiceLabel(voice);
    if (SystemTtsVoiceBinding.isEncoded(voice)) {
      final ref = SystemTtsVoiceBinding.decode(voice);
      return '系统 · ${ref.voice ?? '默认音色'}${ref.engine == null ? '' : ' · ${ref.engine}'}';
    }
    return voice;
  }

  Future<List<SystemTtsVoice>> roleVoices() async {
    await LegadoHttpTtsStore.instance.load();
    final defaults = await SystemTtsPreferences.load();
    final engine = defaults.engine ?? (await SystemTts.engines()).defaultEngine;
    final native = await SystemTts.voices(engine: engine);
    return [
      SystemTtsVoice(
        name: const SystemTtsVoiceBinding().encode(),
        locale: 'zh',
        label: '系统默认音色',
        network: false,
      ),
      for (final v in native)
        SystemTtsVoice(
          name: SystemTtsVoiceBinding(engine: engine, voice: v.name).encode(),
          locale: v.locale,
          label: '系统 · ${v.displayLabel}',
          network: v.network,
        ),
      ...httpVoices,
    ];
  }

  Future<bool> roleVoiceAvailable(String voice) async {
    try {
      if (HttpTtsVoiceBinding.isEncoded(voice)) {
        _resolveHttpVoice(voice);
        return true;
      }
      if (!SystemTtsVoiceBinding.isEncoded(voice)) return false;
      final ref = SystemTtsVoiceBinding.decode(voice);
      if (ref.engine != null) {
        final engines = await SystemTts.engines();
        if (!engines.engines.any((e) => e.package == ref.engine)) return false;
      }
      if (ref.voice == null) return true;
      final engine =
          ref.engine ??
          (await SystemTtsPreferences.load()).engine ??
          (await SystemTts.engines()).defaultEngine;
      return (await SystemTts.voices(
        engine: engine,
      )).any((v) => v.name == ref.voice);
    } catch (_) {
      return false;
    }
  }

  void _listenSystemEvents() {
    _subscription ??= SystemTts.events.listen(
      _event,
      onError: (Object e) {
        if (!closed && _activeSystem) unawaited(_fail(e));
      },
    );
  }

  Future<void> _applySystemVolume() async {
    if (!isMediaDesktop || !DesktopListeningVolume.hasSelection) return;
    double sent;
    do {
      sent = DesktopListeningVolume.level.value;
      await SystemTts.setVolume(sent);
    } while (!closed && sent != DesktopListeningVolume.level.value);
  }

  Future<void> _ensureRoleSystem(String? voice, int token) async {
    _listenSystemEvents();
    final ref = SystemTtsVoiceBinding.isEncoded(voice)
        ? SystemTtsVoiceBinding.decode(voice!)
        : SystemTtsVoiceBinding(
            engine: _systemDefaults.engine,
            voice: voice ?? _systemDefaults.voice,
          );
    final engine = ref.engine ?? _systemDefaults.engine;
    final selected =
        ref.voice ??
        (engine == _systemDefaults.engine ? _systemDefaults.voice : null);
    if (!_nativeReady || _nativeEngine != engine) {
      await SystemTts.initialize(
        SystemTtsPreferences(
          engine: engine,
          voice: selected,
          rate: _rate,
          pitch: _pitch,
        ),
      );
      // Track the actual initialized engine even if a pause invalidated this job.
      _nativeReady = true;
      _nativeEngine = engine;
      _appliedVoice = selected;
    }
    if (!_current(token)) return;
    if (selected != _appliedVoice) {
      await SystemTts.setVoice(selected);
      _appliedVoice = selected;
    }
    if (!_current(token)) return;
    await SystemTts.setRate(_rate);
    await SystemTts.setPitch(_pitch);
    if (_current(token)) await _applySystemVolume();
  }

  BackendRequest? _httpSampleRequest;
  bool get _httpAnyUsesSpeed =>
      _httpUsesSpeed ||
      (_roles?.enabled == true &&
          _roles!.voices.values.any(
            (voice) =>
                _voiceIsHttp(voice) &&
                _resolveHttpVoice(voice).validate().usesSpeakSpeed,
          ));
  bool get _httpCurrentUsesSpeed {
    if (!_currentIsHttp) return _systemFileSynthesis;
    final range = _queued[_speakingId] ?? _httpPaused?.range;
    final voice = range == null
        ? null
        : _roles?.segment(range.start, range.end).voice;
    return _resolveHttpVoice(voice).validate().usesSpeakSpeed;
  }

  LegadoHttpTtsRule? _httpActiveRule;
  int index;
  bool loading = false;
  bool wantPlay = false;
  // 上次暂停是被系统临时抢焦点（来电、导航）造成的：焦点交还时收到
  // focus_resume 就自动续播。用户手动暂停会清掉它，电话里自己停下的
  // 不会被误恢复。
  bool _resumeOnFocusGain = false;
  int? _visibilityResumeGeneration;
  Future<void> _visibilityPause = Future<void>.value();
  // 焦点已交还（收到 focus_resume），但当时 app 还在后台、不允许出声：
  // 记下来等回到前台再补。否则 resume() 的 _allowed 闸会把它直接吞掉。
  bool _pendingFocusResume = false;
  bool closed = false;
  bool completed = false;
  String? error;
  String? _engine;
  String? _voice;
  String? _appliedVoice;
  NarrationRoles? _roles;
  NarrationRoles? get roles => _roles;
  int _expression = 0;
  bool get supportsDelivery => _expression > 0;
  bool get supportsBalance => _expression > 1;

  Map<String, Object>? _delivery(String text, int? line) {
    final script = _roles;
    if (!supportsDelivery || script == null || !script.enabled) return null;
    final name = script.roleFor(line);
    final delivery = script.deliveryFor(name);
    final balance = supportsBalance && script.balance;
    if (delivery == null && !balance) return null;
    return {
      ...?delivery?.parameters(text, rate: _rate, basePitch: _pitch),
      if (balance) 'balance': true,
    };
  }

  String? _sampleId;

  // 试听不进正文队列。暂停和换章都会撤销尚未开始的试听。
  Future<void> sampleRole(String? voice) async {
    if (_voiceUsesFile(voice)) {
      if (closed || loading || !_ready || !_appActive) {
        throw StateError('当前无法试听');
      }
      final rule = _voiceIsHttp(voice) ? _resolveHttpVoice(voice) : null;
      final stopped = pause();
      final token = _generation;
      await stopped;
      if (closed || wantPlay || token != _generation || !_appActive) return;
      await stopRoleSample();
      if (closed || wantPlay || token != _generation || !_appActive) return;
      final request = _httpSampleRequest = BackendRequest();
      try {
        late final LegadoHttpTtsAudio audio;
        if (rule != null) {
          audio = await _httpSynthesizer.synthesize(
            rule: rule,
            text: '你好，这是我的声音。',
            rate: _rate,
            cancellation: request,
          );
        } else {
          final clip = await _obtainAudioClip(
            text: '你好，这是我的声音。',
            voice: voice,
            request: request,
          );
          try {
            audio = LegadoHttpTtsAudio(
              bytes: await clip.file.readAsBytes(),
              contentType: 'audio/wav',
            );
          } finally {
            clip.release();
          }
        }
        if (request.isCancelled || closed) return;
        await LegadoHttpTtsPreview(playerFactory: _httpPlayerFactory).play(
          audio,
          cancellation: request,
          onPlaying: () {},
          rate: rule == null || rule.validate().usesSpeakSpeed ? 1 : _rate,
        );
      } finally {
        if (identical(_httpSampleRequest, request)) _httpSampleRequest = null;
      }
      return;
    }
    if (closed || loading || !_ready || !_appActive) {
      throw StateError('当前无法试听');
    }
    final stopped = pause();
    final token = _generation;
    final id = 'sample-${identityHashCode(this)}-${++_serial}';
    _sampleId = id;
    await stopped;
    bool valid() => !closed && !wantPlay && token == _generation && _appActive;
    if (!valid() || _sampleId != id) return;
    await _engineCall<void>(() async {
      if (!valid() || _sampleId != id) return;
      final ref = SystemTtsVoiceBinding.isEncoded(voice)
          ? SystemTtsVoiceBinding.decode(voice!)
          : SystemTtsVoiceBinding(
              engine: _systemDefaults.engine,
              voice: voice ?? _systemDefaults.voice,
            );
      _listenSystemEvents();
      final engine = ref.engine ?? _systemDefaults.engine;
      final chosen =
          ref.voice ??
          (engine == _systemDefaults.engine ? _systemDefaults.voice : null);
      if (!_nativeReady ||
          _nativeEngine != (ref.engine ?? _systemDefaults.engine)) {
        await SystemTts.initialize(
          SystemTtsPreferences(
            engine: engine,
            voice: chosen,
            rate: _rate,
            pitch: _pitch,
          ),
        );
        _nativeReady = true;
        _nativeEngine = ref.engine ?? _systemDefaults.engine;
        _appliedVoice = chosen;
      }
      if (!valid() || _sampleId != id) return;
      _activeSystem = true;
      if (_appliedVoice != chosen) {
        await SystemTts.setVoice(chosen);
        _appliedVoice = chosen;
      }
      if (valid() && _sampleId == id) await _applySystemVolume();
      if (valid() && _sampleId == id) {
        await SystemTts.speak('你好，这是我的声音。', id);
      }
    });
  }

  Future<void> stopRoleSample() async {
    _httpSampleRequest?.cancel();
    _httpSampleRequest = null;
    if (_sampleId == null) return;
    _sampleId = null;
    if (!closed && !wantPlay) {
      await _engineCall<void>(SystemTts.stop).catchError((Object _) {});
    }
  }

  Future<void> applyRoles(NarrationRoles draft) async {
    if (closed ||
        draft.chapterId != speechId ||
        draft.bookId != book.bookId ||
        draft.text != _text ||
        draft.engine != _engine) {
      throw StateError('章节或引擎已改变');
    }
    for (final voice in draft.enabled ? draft.voices.values : <String>[]) {
      if (HttpTtsVoiceBinding.isEncoded(voice)) _resolveHttpVoice(voice);
      if (SystemTtsVoiceBinding.isEncoded(voice)) {
        SystemTtsVoiceBinding.decode(voice);
      }
    }
    final hadHttp = _usesAudioFiles;
    final original = _roles;
    await draft.save();
    if (closed || original != _roles || draft.chapterId != speechId) {
      return;
    }
    _roles = draft;
    if (hadHttp || _usesAudioFiles) {
      _httpRanges = null;
      _cancelHttpPrefetch();
      _offset = _httpResumeOffset();
      _resetQueue(_offset);
      if (wantPlay) await _jumpHttp(++_generation);
      _publish();
      return;
    }
    if (wantPlay && !loading && _ready) {
      final token = ++_generation;
      _offset = _safeOffset(_rangeSeen ? _offset : _pieceStart);
      _resetQueue(_offset);
      _schedulePump(token);
      await _pumps;
    } else {
      _publish();
    }
  }

  double _rate = 1.0;
  double _pitch = 1.0;
  int? _sleepDeadline;
  Timer? _sleepTimer;
  Timer? _sleepTicker;
  SleepTimerChoice _sleepChoice = const SleepTimerChoice.off();

  double get rate => _rate;
  double get pitch => _pitch;
  String? get voice => _voice;
  String? get engine => _engine;
  bool get sleepAtChapterEnd => _sleepChoice.endOfChapter;
  bool get isHttpTts => httpRule != null;

  // Speech Dispatcher maps 50% to its neutral volume. Keep its actual
  // starting level local to this session until the user changes volume.
  double _speechVolume = .5;
  double get initialListeningVolume =>
      isLinuxDesktop && !isHttpTts ? _speechVolume : 1;

  NativePlayer? get httpPlayer => _httpPlayer;

  int _volumeRevision = 0;

  Future<void> applyListeningVolume() async {
    if (!isMediaDesktop || closed) return;
    if (_currentUsesFile) {
      final player = _httpPlayer;
      await DesktopListeningVolume.apply(player);
      if (isLinuxDesktop && player != null && identical(player, _httpPlayer)) {
        _publish();
      }
      return;
    }
    if (!_ready) return;
    final revision = ++_volumeRevision;
    // AVSpeechUtterance snapshots volume at creation. Coalesce slider motion,
    // but stop a loud utterance immediately when the user mutes.
    if (isMacOSDesktop &&
        _queued.isNotEmpty &&
        DesktopListeningVolume.level.value > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
      if (closed || !_ready || revision != _volumeRevision) return;
    }
    final restart =
        isMacOSDesktop &&
        !loading &&
        _current(_generation) &&
        _queued.isNotEmpty;
    final token = restart ? ++_generation : _generation;
    if (restart) {
      _resetQueue(_offset);
    }
    try {
      await _engineCall<void>(() async {
        if (closed || !_ready) return;
        if (restart && _current(token)) await SystemTts.stop();
        if (!closed && _ready) {
          await SystemTts.setVolume(
            DesktopListeningVolume.hasSelection
                ? DesktopListeningVolume.level.value
                : initialListeningVolume,
          );
        }
      });
      if (restart && _current(token)) {
        _schedulePump(token);
        await _pumps;
      } else if (isLinuxDesktop && revision == _volumeRevision) {
        _publish();
      }
    } catch (error) {
      if (restart && _current(token)) await _fail(error);
    }
  }

  bool get supportsMix => isAndroidPlatform || isIOSPlatform;
  NarrationMix _mix = const NarrationMix();
  NarrationMix get mix => _mix;
  bool _mixPlaying = false;
  bool _mixHeld = false;
  ({NarrationMix mix, double gain, bool held})? _appliedMix;
  int _mixRevision = 0;
  String get _mixRequest => '$_mediaOwner-$_mixRevision';
  String? mixError;

  Future<void> setMix(NarrationMix value) async {
    if (closed || !supportsMix) return;
    _mix = value;
    mixError = null;
    _syncMix();
    notifyListeners();
    if (!await value.save(book.bookId)) throw StateError('未能保存配乐');
  }

  void _mixFailed(String request) {
    if (closed || request != _mixRequest || _appliedMix == null) return;
    _appliedMix = null;
    mixError = '背景声音暂不可用，正文继续朗读';
    notifyListeners();
  }

  // HTTP synthesis may take seconds between cues. Pause the existing loops
  // during the gap or temporary focus loss, preserving their playheads.
  void _syncMix({bool? playing, bool hold = false}) {
    if (playing != null) {
      _mixHeld = hold && !playing && (_mixPlaying || _mixHeld);
      _mixPlaying = playing;
    }
    if (!supportsMix) return;
    final remaining = sleepRemaining;
    final gain = remaining == null
        ? 1.0
        : (remaining.inMilliseconds / 30000).clamp(0.0, 1.0);
    final active = wantPlay && !closed && _mix.enabled;
    final next = active && (_mixPlaying || _mixHeld)
        ? (mix: _mix, gain: _mixHeld ? 0.0 : gain, held: _mixHeld)
        : null;
    if (next == _appliedMix) return;
    _appliedMix = next;
    ++_mixRevision;
    final request = _mixRequest;
    unawaited(
      SystemTts._call<void>('narrationMix', {
        ..._mix.levels(next?.gain ?? 0),
        'http': _currentUsesFile,
        'hold': next?.held ?? false,
        'request': request,
      }).then<void>((_) {
        if (!closed &&
            request == _mixRequest &&
            _appliedMix != null &&
            !_mixHeld &&
            mixError != null) {
          mixError = null;
          notifyListeners();
        }
      }, onError: (Object _) => _mixFailed(request)),
    );
  }

  Duration? get sleepRemaining {
    final deadline = _sleepDeadline;
    if (deadline == null) return null;
    return Duration(milliseconds: (deadline - _clock.now).clamp(0, 1 << 53));
  }

  bool get hasSleepTimer => !_sleepChoice.isOff;
  SleepTimerChoice get sleepChoice => _sleepChoice;

  /// System and HTTP TTS share this session-local timer.
  void setSleepTimer(SleepTimerChoice choice) {
    if (closed) return;
    _cancelSleepTimers();
    _sleepChoice = choice;
    if (choice.chapters == 1) _cancelHttpPrewarm();
    _sleepDeadline = null;
    if (choice.minutes case final minutes?) {
      final duration = Duration(minutes: minutes);
      _sleepDeadline = _clock.now + duration.inMilliseconds;
      void expire() {
        if (closed) return;
        _syncMix(playing: false);
        cancelSleepTimer();
        unawaited(pause());
      }

      final deadline = _sleepDeadline;
      Future<void> refreshClock() async {
        await _clock.synchronize();
        if (!closed &&
            _sleepDeadline == deadline &&
            sleepRemaining == Duration.zero) {
          expire();
        }
      }

      unawaited(refreshClock());
      _sleepTimer = Timer(duration, expire);
      _sleepTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        unawaited(refreshClock());
        if (sleepRemaining == Duration.zero) {
          expire();
        } else {
          _syncMix();
          notifyListeners();
        }
      });
    }
    _syncMix();
    notifyListeners();
  }

  void cancelSleepTimer() => setSleepTimer(const SleepTimerChoice.off());

  void _cancelSleepTimers() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTicker?.cancel();
    _sleepTicker = null;
  }

  /// Persists and applies a new speech rate live during active narration.
  Future<void> setLiveRate(double nextRate) async {
    final clamped = nextRate.isFinite
        ? nextRate.clamp(0.5, 3.0).toDouble()
        : 1.0;
    final current = await SystemTtsPreferences.load();
    final updated = current.copyWith(rate: clamped);
    await updated.save();
    await applyPreferences(updated);
  }

  /// Persists and applies a new pitch live during active narration.
  Future<void> setLivePitch(double nextPitch) async {
    if (isHttpTts) return;
    final clamped = nextPitch.isFinite
        ? nextPitch.clamp(0.5, 2.0).toDouble()
        : 1.0;
    final current = await SystemTtsPreferences.load();
    final updated = current.copyWith(pitch: clamped);
    await updated.save();
    await applyPreferences(updated);
  }

  /// Persists and applies a new voice live during active narration.
  Future<void> setLiveVoice(String? nextVoice) async {
    if (isHttpTts) return;
    final normalized = nextVoice != null && nextVoice.trim().isNotEmpty
        ? nextVoice.trim()
        : null;
    final current = await SystemTtsPreferences.load();
    final updated = current.copyWith(voice: normalized);
    await updated.save();
    await applyPreferences(updated);
  }

  int _preferencesRevision = 0;

  /// Applies updated [SystemTtsPreferences] to this live playback session.
  ///
  /// When playing, flushes the queued utterances and seamlessly restarts from
  /// the current sentence offset (`QUEUE_FLUSH`) so rate/pitch/voice changes
  /// take effect immediately without losing position or dropping audio focus.
  Future<void> applyPreferences(SystemTtsPreferences next) async {
    if (closed) return;
    final revision = ++_preferencesRevision;
    final rateChanged = (_rate - next.safeRate).abs() > 0.001;
    final pitchChanged = (_pitch - next.safePitch).abs() > 0.001;
    final voiceChanged = _voice != next.voice;
    final engineChanged = !isHttpTts && _engine != next.engine;
    final systemEngineChanged = _systemDefaults.engine != next.engine;
    final systemVoiceChanged = _systemDefaults.voice != next.voice;
    final updateFileSettings =
        _systemFileSynthesis &&
        (rateChanged ||
            pitchChanged ||
            systemVoiceChanged ||
            systemEngineChanged);
    String? resolvedEngine = _fileDefaultEngine;
    if (updateFileSettings) {
      try {
        resolvedEngine =
            next.engine ?? (await SystemTts.engines()).defaultEngine;
      } catch (_) {
        if (closed || revision != _preferencesRevision) return;
        rethrow;
      }
      if (closed || revision != _preferencesRevision) return;
    }

    _rate = next.safeRate;
    _pitch = next.safePitch;
    if (!isHttpTts) {
      _voice = next.voice;
      _engine = next.engine;
    }
    _systemDefaults = next;
    notifyListeners();
    if (updateFileSettings) {
      _fileDefaultEngine = resolvedEngine;
      _cancelHttpPrefetch(preserveCurrent: _currentIsHttp);
      if (engineChanged) {
        final resume = wantPlay;
        await _halt(keepFocus: false);
        if (closed || revision != _preferencesRevision) return;
        _resetQueue(_offset);
        _roles = null;
        _ready = false;
        if (resume && !closed) {
          wantPlay = true;
          await _begin(_generation);
        }
        return;
      }
      if (!_currentIsHttp) {
        _offset = _httpResumeOffset();
        _resetQueue(_offset);
        if (wantPlay) await _jumpHttp(++_generation);
        _publish();
        return;
      }
    }
    if (_usesAudioFiles && rateChanged && !_currentUsesFile) {
      _cancelHttpPrefetch();
    }

    if (_currentUsesFile) {
      final currentUsesSpeed = _httpCurrentUsesSpeed;
      if (_httpAnyUsesSpeed && rateChanged) {
        if (currentUsesSpeed) {
          _httpPaused?.clip.release();
          _httpPaused = null;
        }
        _cancelHttpPrefetch(preserveCurrent: !currentUsesSpeed);
      }
      final player = _httpPlayer;
      if (currentUsesSpeed &&
          rateChanged &&
          wantPlay &&
          _queued.containsKey(_speakingId) &&
          player?.completed != true) {
        // A new speed changes the synthesized audio. Replace only the
        // current sentence, including an outstanding synthesis request.
        _offset = _httpResumeOffset();
        _resetQueue(_offset);
        await _jumpHttp(++_generation);
        return;
      }
      if (!currentUsesSpeed && player != null && rateChanged) {
        try {
          await player.setRate(_rate);
        } catch (error) {
          if (!closed && identical(player, _httpPlayer)) {
            await _fail(_httpDecodeError(error));
          }
          return;
        }
      }
      if (rateChanged && wantPlay && player != null) {
        _prefetchHttp(_generation);
        _maybePrewarmHttpChapter(_generation);
      }
      _publish();
      return;
    }

    if (!_ready) return;

    if (engineChanged) {
      // Initializing another engine releases both native audio layers.
      _syncMix(playing: false);
      _roles = null;
      _ready = false;
      if (wantPlay && !loading) {
        final token = ++_generation;
        final restartOffset = _rangeSeen ? _offset : _pieceStart;
        _offset = _safeOffset(restartOffset.clamp(0, _text.length));
        _resetQueue(_offset);
        try {
          await _begin(token);
        } catch (e) {
          if (!closed && token == _generation) await _fail(e);
        }
      }
      return;
    }

    if (!rateChanged && !pitchChanged && !voiceChanged) return;

    await _engineCall<void>(() async {
      if (rateChanged) {
        try {
          await SystemTts.setRate(_rate);
        } on MissingPluginException {
          // Allow lightweight platform mocks without setRate.
        }
      }
      if (pitchChanged) {
        try {
          await SystemTts.setPitch(_pitch);
        } on MissingPluginException {
          // Allow lightweight platform mocks without setPitch.
        }
      }
      if (voiceChanged) {
        try {
          await SystemTts.setVoice(_voice);
          _appliedVoice = _voice;
        } on MissingPluginException {
          // Allow lightweight platform mocks without setVoice.
        }
      }
    });

    if (closed) return;
    if (wantPlay && !loading && _text.isNotEmpty) {
      final token = ++_generation;
      final restartOffset = _rangeSeen ? _offset : _pieceStart;
      _offset = _safeOffset(restartOffset.clamp(0, _text.length));
      _resetQueue(_offset);
      _schedulePump(token);
      await _pumps;
    } else {
      _publish();
    }
  }

  String _text = '';
  int _estimatedDurationMs = 0;

  // The Android media clock runs at _rate. Keep its 1x length stable across
  // speed changes and map both directions using the reader's UTF-16 offsets.
  static int _estimateSpeechMs(String text) {
    var ms = 0;
    final units = RegExp(r'[A-Za-z]+|[^\s]', unicode: true);
    for (final match in units.allMatches(text)) {
      final first = text.codeUnitAt(match.start);
      final latin =
          (first >= 65 && first <= 90) || (first >= 97 && first <= 122);
      ms += latin ? 400 : 220;
    }
    return ms < 1000 ? 1000 : ms;
  }

  /// Length of the spoken chapter-title prefix at the start of [_text], or 0
  /// when the chapter has no title (or it is already the first body text).
  int _spokenTitleLength = 0;
  int _offset = 0;
  int _pieceStart = 0;
  int _pieceEnd = 0;
  int _generation = 0;
  int _serial = 0;
  int _maxLength = 300;

  /// Utterances already handed to the engine, keyed by utterance id. One
  /// sentence each: most Chinese voices never report progress inside an
  /// utterance, so the sentence is the finest wash the reader can get.
  final Map<String, ({int start, int end})> _queued = {};

  /// Id of the utterance the engine has started. Events from utterances still
  /// waiting in its queue must not move the highlight.
  String? _speakingId;

  /// First character not yet handed to the engine.
  int _cursor = 0;

  /// The next `speak` must replace the engine queue instead of appending.
  bool _flushing = true;
  // Only a completed sentence or an explicit restart earns another attempt.
  bool _retriedAfterIdle = false;
  bool _ready = false;
  bool _started = false;

  /// Whether the current piece has reported an `onRangeStart`. This no longer
  /// decides the wash — a piece is one sentence — but it keeps [_offset]
  /// tracking the voice inside a long sentence, so progress and the follow
  /// page do not lag behind by a whole sentence.
  bool _rangeSeen = false;
  bool _rangeCapable = false;
  bool _appActive = true;
  StreamSubscription<dynamic>? _subscription;
  NativePlayer? _httpPlayer;
  HttpTtsCachedClip? _httpClip;
  // Until create completes, native position may still be zero. Keep the
  // intended start across another pause, including the cached-file lookup.
  Duration? _httpStartPosition;
  ({
    HttpTtsCachedClip clip,
    ({int start, int end}) range,
    Duration position,
    double rate,
  })?
  _httpPaused;
  final _httpPrefetch =
      <int, ({BackendRequest request, Future<HttpTtsCachedClip> future})>{};
  StreamSubscription<bool>? _httpCompleteSubscription;
  StreamSubscription<bool>? _httpPlayingSubscription;
  StreamSubscription<Duration>? _httpPositionSubscription;
  StreamSubscription<Object>? _httpErrorSubscription;
  BackendRequest? _httpRequest;
  int _httpPlayerGeneration = 0;
  Future<void> _notificationQueue = Future<void>.value();
  bool _androidSessionFocus = false;
  Future<void>? _interruptionPause;

  Future<bool> _prepareNarrationFocus(
    int token, {
    bool resumeOnly = false,
  }) async {
    if (!isAndroidPlatform || !_systemFileSynthesis) return true;
    await _notificationQueue;
    if (!_current(token)) return false;
    _androidSessionFocus = true;
    final granted = await NativePlayer.requestNarrationFocus(
      _mediaOwner,
      resumeOnly: resumeOnly,
    );
    if (!_current(token)) {
      if (closed || !wantPlay) {
        await NativePlayer.releaseNarrationFocus(_mediaOwner);
      }
      return false;
    }
    if (!granted) {
      if (resumeOnly) {
        await _pauseForInterruption();
      } else {
        await pause();
      }
      return false;
    }
    return true;
  }

  Timer? _progressNotification;
  int? _publishedPercent;
  int? _publishedBucketSeconds;
  late final _androidRate = Float32List(1);
  Future<void> _pumps = Future<void>.value();
  Future<void> _engineQueue = Future<void>.value();
  Future<void>? _closeFuture;
  BackendRequest? _loadRequest;
  TextReplacementCancellation? _replacementCancellation;

  ReaderEpubNavigationNode? _logical;
  int _spokenBase = 0;
  int _fullSpeechLength = 0;
  int get physicalSpokenOffset =>
      _spokenBase + (_currentUsesFile ? _httpResumeOffset() : _offset);
  // A completed range often ends just before a separator. A new engine
  // must start at the next readable entry, not wait for a nonexistent cue.
  ({int index, int offset, int? sourceOffset}) get enginePosition {
    if (completed) {
      final target = directoryIndex + 1 < directory.length
          ? directoryIndex + 1
          : directoryIndex;
      if (_logical == null) {
        final canonical = ReaderChapterOrder.instance.indexOfChapter(
          book.chapters,
          directory[target].itemId,
        );
        return (index: canonical, offset: 0, sourceOffset: null);
      }
      final entry = _outline!.readable[target];
      return (index: entry.sectionIndex!, offset: 0, sourceOffset: entry.start);
    }
    return (
      index: canonicalIndex,
      offset: physicalSpokenOffset,
      sourceOffset: null,
    );
  }

  String? _originalSpeech;
  String get chapterTitle => _logical?.label ?? chapter.title;

  // The media session and reader always address the original chapter. The
  // player controls use separate identities for ranges sharing that chapter.
  late EpubChapterIndex? _outline = book.outline;
  List<Chapter>? _directoryCache;
  void _syncOutlineOrder() {
    if (_outline == null) return;
    final next = book.outline?.ordered(
      ReaderChapterOrder.instance.isReversed(book.bookId),
    );
    if (identical(next, _outline)) return;
    final active = _logical;
    _outline = next;
    _directoryCache = null;
    if (active != null) {
      _logical = next?.at(active.sectionIndex!, active.start!);
    }
  }

  List<Chapter>? get _logicalDirectory => _directoryCache ??= _outline?.readable
      .map(
        (node) => Chapter(
          itemId: '${node.chapterId}#${node.start}',
          title: node.label,
          volumeName: '',
          wordCount: node.words,
        ),
      )
      .toList(growable: false);
  List<Chapter> get directory =>
      _logical == null ? _chapters : _logicalDirectory!;
  int get directoryIndex =>
      _logical == null ? index : _outline!.readableIndex(_logical!);
  String get directoryId => directory[directoryIndex].itemId;
  String get speechId => _logical == null
      ? chapter.itemId
      : '${chapter.itemId}@${_logical!.start}';

  Future<void> openDirectoryEntry(int target) async {
    if (target < 0 || target >= directory.length) return;
    if (_logical == null) return openChapter(target);
    final node = _outline!.readable[target];
    final i = _chapters.indexWhere((c) => c.itemId == node.chapterId);
    if (i >= 0) await openChapter(i, sourceOffset: node.start);
  }

  // Translate the complete physical section's source coordinates in one pass.
  // Images and code occupy source space but do not enter the spoken text.
  static ({
    String text,
    int offset,
    int base,
    ReaderEpubNavigationNode? logical,
  })
  _projectSpeech({
    required EpubChapterIndex? outline,
    required int section,
    required TextReplacementResult display,
    required String title,
    required String text,
    required int titleLength,
    required int offset,
    int? sourceOffset,
  }) {
    final fullLength = text.length;
    var base = 0;
    ReaderEpubNavigationNode? logical;
    ({String text, int offset, int base, ReaderEpubNavigationNode? logical})
    result() => (text: text, offset: offset, base: base, logical: logical);
    if (outline == null) return result();
    final entries = outline.section(section);
    if (entries.isEmpty) return result();
    if (entries.first.sectionIndex != section) {
      logical = entries.first;
      if (titleLength > 0 && fullLength > titleLength) {
        base = titleLength + 1;
        text = text.substring(base);
        offset = (offset - base).clamp(0, text.length);
      }
      return result();
    }
    final source = display.source;
    final body = source.readingBody(title);
    var raw = title.isEmpty ? 0 : title.length + 1;
    var spoken = titleLength == 0 ? 0 : titleLength + 1;
    final positions = <int, int>{0: 0};
    final boundaries = <int>{
      for (final entry in entries) entry.start!,
      ?sourceOffset,
    }.toList()..sort();
    var cursor = 0;
    for (final (index, block) in body.blocks.indexed) {
      raw += body.sourceGapBefore(index);
      final blockIndex = body.sourceIndex(index);
      if (blockIndex >= display.content.blocks.length) return result();
      final shown = display.content.blocks[blockIndex];
      final end = raw + block.readerText.length;
      while (cursor < boundaries.length && boundaries[cursor] <= end) {
        final boundary = boundaries[cursor++];
        if (boundary == 0) continue;
        final local = (boundary - raw).clamp(0, block.readerText.length);
        final delta = shown is ChapterParagraph
            ? display.paragraphMaps[blockIndex]?.toDisplay(
                    local,
                    bias: TextBoundaryBias.start,
                  ) ??
                  local
            : 0;
        positions[boundary] = (spoken + delta).clamp(0, text.length);
      }
      if (shown is ChapterParagraph) spoken += shown.text.length + 1;
      raw = end + 1;
    }
    if (sourceOffset != null) offset = positions[sourceOffset] ?? offset;
    final active = sourceOffset == null
        ? entries.lastWhere(
            (e) => (positions[e.start] ?? text.length) <= offset,
            orElse: () => entries.first,
          )
        : outline.at(section, sourceOffset)!;
    final start = positions[active.start] ?? 0;
    final end = positions[active.end] ?? text.length;
    logical = active;
    base = start;
    text = end <= start ? '' : text.substring(start, end);
    offset = (offset - start).clamp(0, text.length);
    return result();
  }

  void _selectSpeechRange(
    int section,
    TextReplacementResult display,
    int? sourceOffset,
  ) {
    final projected = _projectSpeech(
      outline: _outline,
      section: section,
      display: display,
      title: chapter.title,
      text: _text,
      titleLength: _spokenTitleLength,
      offset: _offset,
      sourceOffset: sourceOffset,
    );
    _text = projected.text;
    _offset = projected.offset;
    _spokenBase = projected.base;
    _logical = projected.logical;
  }

  Chapter get chapter => _chapters[index];
  int get spokenOffset => _offset;
  bool get canSeekSentence =>
      !closed &&
      (!loading || (_usesAudioFiles && _httpRequest != null)) &&
      error == null &&
      _text.isNotEmpty;
  String get spokenText => _text;
  int get speechLimit => _maxLength;

  /// 展示和实际入队使用相同的正文、标题前缀、引擎长度上限和角色边界。
  ({int start, int end, int? line, String? voice})? nextCue(int cursor) {
    final sentence = nextSentenceRange(_text, cursor, maxLength: _maxLength);
    if (sentence == null) return null;
    final segment = _roles?.segment(sentence.start, sentence.end);
    return (
      start: sentence.start,
      end: segment?.end ?? sentence.end,
      line: segment?.line,
      voice: segment?.voice ?? _voice,
    );
  }

  double get progress =>
      _text.isEmpty ? 0 : (_offset / _text.length).clamp(0, 1);
  bool get _allowed =>
      !(isLinuxDesktop && DesktopSystemSession.instance.suspended) &&
      (_appActive || AudioPreferences.instance.backgroundPlayback.value);

  final String _mediaOwner = NativePlayer.allocateRemoteOwner();

  /// Engine switches use the live position in the book's canonical order.
  /// Keep book.startIndex tied to initialContent for the original chapter.
  void start({({int index, int offset})? resumeAt, int? resumeSourceOffset}) {
    if (_started || closed) return;
    if (resumeAt != null) index = resumeAt.index;
    _started = true;
    _preparePlayback();
    LegadoHttpTtsStore.instance.addListener(_httpRuleChanged);
    // Rule updates can occur while this book waits for history or ownership,
    // before this session has subscribed to future changes.
    if (book.replacementStore.snapshot.revision !=
        book.replacementSnapshot.revision) {
      _replacementChanged();
      return;
    }
    WidgetsBinding.instance.addObserver(this);
    if (isLinuxDesktop) {
      DesktopSystemSession.instance.addListener(_systemSessionChanged);
    }
    book.replacementStore.changes.addListener(_replacementChanged);
    if (isAndroidPlatform && book.coverUrl.isNotEmpty) {
      BookCoverPreferences.instance.addListener(_syncNotification);
    }
    _appActive =
        WidgetsBinding.instance.lifecycleState == null ||
        playbackAppIsActive(WidgetsBinding.instance.lifecycleState!);
    AudioPreferences.instance.backgroundPlayback.addListener(
      _preferencesChanged,
    );
    if (!isHttpTts || isAndroidPlatform) {
      _listenSystemEvents();
    }
    NativePlayer.setRemoteCommandHandler(
      owner: _mediaOwner,
      onBecomingNoisy: () => unawaited(pause()),
      onSetting: (property, value) async {
        if (closed) throw StateError('Closed TTS');
        if (_currentUsesFile) {
          final player = _httpPlayer;
          if (player == null) throw StateError('HTTP 朗读播放器尚未就绪');
          if (property == 'Volume') {
            await player.setVolume(value);
            if (isMediaDesktop && !closed && identical(player, _httpPlayer)) {
              DesktopListeningVolume.select(value);
            }
            return value;
          }
          await setLiveRate(value);
          return _rate;
        }
        await SystemTts._call<void>(
          property == 'Volume' ? 'setVolume' : 'setRate',
          {property == 'Volume' ? 'volume' : 'rate': value},
        );
        if (closed) throw StateError('Closed TTS');
        final settings = await SystemTts._call<Map>('getPlaybackSettings');
        final actual =
            (settings![property == 'Volume' ? 'volume' : 'rate'] as num)
                .toDouble();
        if (isMediaDesktop && property == 'Volume' && !closed) {
          DesktopListeningVolume.select(actual);
        }
        return actual;
      },
      onAction: (action) {
        if (closed) return;
        switch (action) {
          case 'interruptionPause':
            unawaited(_pauseForInterruption());
          case 'interruptionResume':
            _focusGained();
          case 'interruptionStop':
            unawaited(_stopForFocusLoss());
          case 'play':
            unawaited(resume());
          case 'pause':
            unawaited(pause());
          case 'playPause':
            unawaited(toggle());
          case 'prev':
            unawaited(openDirectoryEntry(directoryIndex - 1));
          case 'next':
            unawaited(openDirectoryEntry(directoryIndex + 1));
          case 'stop':
            onStop();
        }
      },
      onSeek: (milliseconds) {
        if (_estimatedDurationMs > 0) {
          _seekSpeech(milliseconds);
        } else if (_currentUsesFile) {
          unawaited(_httpSeek(milliseconds));
        }
      },
    );
    unawaited(
      _startOrdered(
        resumeAt?.offset ?? book.startOffset,
        resumeAt == null ? book.initialSourceOffset : resumeSourceOffset,
      ),
    );
  }

  Future<void> _startOrdered(int startOffset, int? sourceOffset) async {
    final token = _generation;
    try {
      await LegadoHttpTtsStore.instance.load();
      if (supportsMix) _mix = await NarrationMix.load(book.bookId);
      await ReaderChapterOrder.instance.load();
      if (closed || token != _generation || error != null) return;
      final chapterId = chapter.itemId;
      _chapters = ReaderChapterOrder.instance.chapters(
        book.bookId,
        book.chapters,
      );
      index = ReaderChapterOrder.instance.indexOfChapter(
        _chapters,
        chapterId,
        fallback: index,
      );
      _syncOutlineOrder();
      _unsubscribeOrder = ReaderChapterOrder.instance.subscribe(
        book.bookId,
        _orderChanged,
      );
      _historyTimer = Timer.periodic(const Duration(seconds: 5), (_) {
        if (wantPlay && !loading) unawaited(_persistProgress());
      });
      await openChapter(index, offset: startOffset, sourceOffset: sourceOffset);
    } catch (e) {
      if (!closed && token == _generation) await _fail(e);
    }
  }

  Future<void> _orderChanged() async {
    if (closed || _chapters.isEmpty) return;
    final chapterId = chapter.itemId;
    _cancelHttpPrewarm();
    _chapters = ReaderChapterOrder.instance.chapters(
      book.bookId,
      book.chapters,
    );
    index = ReaderChapterOrder.instance.indexOfChapter(
      _chapters,
      chapterId,
      fallback: index,
    );
    _syncOutlineOrder();
    // The engine only queues sentences from this identity. Remapping its
    // index leaves the spoken character and queued sentences untouched.
    _publish();
    await _persistProgress();
  }

  Future<void> openChapter(
    int next, {
    int offset = 0,
    int? sourceOffset,
    bool afterInterruption = false,
  }) async {
    IosAudioSession.cancelInterruption(_mediaOwner);
    if (closed || next < 0 || next >= _chapters.length) return;
    _preparePlayback();
    final target = _chapters[next];
    final warmed = _httpWarmDisplay;
    final useWarm =
        warmed != null &&
        warmed.id == target.itemId &&
        warmed.edit ==
            ReaderStyleStore.instance.chapterContentEdit(
              book.bookId,
              target.itemId,
            );
    _syncMix(playing: false);
    unawaited(_persistProgress());
    final token = ++_generation;
    _estimatedDurationMs = 0;
    _loadRequest?.cancel();
    _replacementCancellation?.cancel();
    final cancellation = _replacementCancellation =
        TextReplacementCancellation();
    final request = _loadRequest = BackendRequest();
    _cancelHttpPrefetch();
    _httpRequest?.cancel();
    _httpRequest = null;
    await _disposeHttpPlayer();
    if (closed || token != _generation) return;
    _resetQueue(_offset);
    wantPlay = _allowed;
    loading = true;
    completed = false;
    error = null;
    index = next;
    _logical = null;
    _originalSpeech = null;
    _spokenBase = 0;
    _text = '';
    _roles = null;
    _spokenTitleLength = 0;
    _displayContent = null;
    // The old piece belongs to the previous chapter's coordinates; keeping it
    // would let the reader paint a range that now points into other text.
    _pieceStart = 0;
    _pieceEnd = 0;
    _offset = offset;
    _publish();
    try {
      // Initial chapter loading also needs a session owner; _begin runs only
      // after the text arrives. Complete audio handoff before claiming it.
      if (isAndroidPlatform &&
          wantPlay &&
          !NativePlayer.ownsRemoteOwner(_mediaOwner)) {
        await beforePlay();
        if (!_current(token)) return;
        NativePlayer.claimRemoteOwner(_mediaOwner);
        _syncNotification();
      }
      await _notificationQueue;
      if (closed || token != _generation) return;
      if (isAndroidPlatform && wantPlay) {
        _systemFileSynthesis = await SystemTtsFileSynthesizer.supported();
        if (!_current(token) ||
            !await _prepareNarrationFocus(
              token,
              resumeOnly: afterInterruption,
            )) {
          return;
        }
      }
      if (_nativeReady || _activeSystem || !isHttpTts) {
        _activeSystem = false;
        await _engineCall<void>(() => SystemTts.stop());
      }
      if (closed || token != _generation) return;
      final sourceIndex = book.chapters.indexWhere(
        (c) => c.itemId == target.itemId,
      );
      if (sourceIndex < 0) throw StateError('章节已不在目录中');
      final verify = book.verifyEpubChapter;
      if (_outline != null && verify != null) {
        try {
          await verify(target.itemId);
        } on Exception {
          if (closed || token != _generation) return;
          // Narration can outlive the reader. Preserve the saved text, but
          // never use a stale EPUB range to slice it or write progress.
          _outline = null;
          _directoryCache = null;
        }
        if (closed || token != _generation) return;
      }
      final content = useWarm
          ? warmed.display
          : await book
                .loadDisplay(
                  sourceIndex,
                  request: request,
                  cancellation: cancellation,
                )
                .timeout(
                  const Duration(seconds: 30),
                  onTimeout: () {
                    request.cancel();
                    throw TimeoutException('正文加载超时');
                  },
                );
      if (closed || token != _generation) return;
      _displayContent = content;
      final spoken = systemTtsSpokenText(
        chapter.title,
        content.bodyBlocks(chapter.title),
      );
      _text = spoken.text;
      _spokenTitleLength = spoken.titleLength;
      _fullSpeechLength = _text.length;
      _selectSpeechRange(sourceIndex, content, sourceOffset);
      if (_logical != null) {
        _originalSpeech = spoken.text;
        // Only markup/images, or a saved offset in the final whitespace.
        // There will be no platform completion callback for an empty queue.
        if (nextSentenceRange(_text, _offset, maxLength: 300) == null) {
          loading = false;
          if (wantPlay) {
            await _advance(token);
          } else {
            _publish();
          }
          return;
        }
      }
      if (_text.trim().isEmpty) throw StateError('本章没有可朗读的文字');
      if ((isAndroidPlatform || isIOSPlatform) && !isHttpTts) {
        _estimatedDurationMs = _estimateSpeechMs(_text);
      }
      _offset = _safeOffset(_offset.clamp(0, _text.length));
      loading = false;
      unawaited(_persistProgress());
      if (wantPlay) {
        await _begin(token, afterInterruption: afterInterruption);
      } else {
        _publish();
      }
    } catch (e) {
      if (!closed && token == _generation) await _fail(e);
    } finally {
      if (identical(_loadRequest, request)) _loadRequest = null;
    }
  }

  Future<void> _begin(int token, {bool afterInterruption = false}) async {
    _preparePlayback();
    // A restored chapter-end position has no decoder to emit completion.
    // Advance before scheduling the pump, whose queue also owns the next chapter.
    if (isHttpTts &&
        nextSentenceRange(_text, _offset, maxLength: _maxLength) == null) {
      await _advance(token);
      return;
    }
    // A seek during audio handoff or engine initialization changes the
    // starting offset. Only this generation may start speech once ready.
    if (isAndroidPlatform && !isHttpTts) loading = true;
    await beforePlay();
    if (!_current(token)) return;
    if (isMediaDesktop || isAndroidPlatform) {
      NativePlayer.claimRemoteOwner(_mediaOwner);
    }
    if (isIOSPlatform) {
      NativePlayer.claimRemoteOwner(_mediaOwner);
      if (!await IosAudioSession.prepare(owner: _mediaOwner, mode: 'audio')) {
        if (_current(token)) {
          wantPlay = false;
          loading = false;
          _publish();
        }
        return;
      }
      if (!_current(token)) return;
    }
    if (!_ready) {
      loading = true;
      _publish();
      final prefs = await SystemTtsPreferences.load();
      _systemDefaults = prefs;
      if (!_current(token)) return;
      _engine = isHttpTts ? 'http:${httpRule!.id}' : prefs.engine;
      _voice = isHttpTts ? null : prefs.voice;
      _rate = prefs.safeRate;
      _pitch = prefs.safePitch;
      // A pending pause/stop must land before a new engine starts, but the
      // initialization itself stays cancellable: pause() must not wait for a
      // slow engine handshake before it can invalidate this generation.
      await _engineQueue;
      if (!_current(token)) return;
      if (isAndroidPlatform) {
        _systemFileSynthesis = await SystemTtsFileSynthesizer.supported();
        if (_systemFileSynthesis) {
          _fileDefaultEngine =
              prefs.engine ?? (await SystemTts.engines()).defaultEngine;
        }
        if (!_current(token)) return;
      }
      if (isHttpTts || _systemFileSynthesis) {
        _maxLength = 300;
        if (_systemFileSynthesis) _expression = 2;
      } else {
        _maxLength = (await SystemTts.initialize(prefs)).clamp(2, 300);
        _nativeReady = true;
        _nativeEngine = prefs.engine;
        if (!_current(token)) return;
        if (isLinuxDesktop && !DesktopListeningVolume.hasSavedLevel) {
          _speechVolume = prefs.volume ?? .5;
          try {
            final settings = await SystemTts._call<Map>('getPlaybackSettings');
            final level = settings?['volume'];
            if (level is num && level.isFinite && level >= 0 && level <= 1) {
              _speechVolume = level.toDouble();
            }
          } catch (_) {
            // Older runners may only support setting the volume.
          }
          if (!_current(token)) return;
        }
        _expression = 0;
        if (isAndroidPlatform || isIOSPlatform) {
          try {
            _expression = await SystemTts._call<int>('deliverySupport') ?? 0;
          } catch (_) {
            // Older native bridges can still speak with their default parameters.
          }
        }
        if (!_current(token)) return;
        _appliedVoice = _voice;
      }
      _ready = true;
      if (isMediaDesktop && !isHttpTts && DesktopListeningVolume.hasSelection) {
        await applyListeningVolume();
        if (!_current(token)) return;
      }
    }
    if (!await _prepareNarrationFocus(token, resumeOnly: afterInterruption) ||
        !_current(token)) {
      return;
    }
    if (_roles == null) {
      final script = NarrationRoles(book.bookId, speechId, _text, _engine);
      await script.load(
        originalId: chapter.itemId,
        originalText: _originalSpeech,
        originalOffset: _spokenBase,
      );
      if (!_current(token)) return;
      _roles = script;
    }
    loading = false;
    if (_httpCurrentUsesSpeed &&
        _httpPaused != null &&
        _httpPaused!.rate != _rate) {
      _httpPaused!.clip.release();
      _httpPaused = null;
    }
    final paused = _httpPaused;
    _httpPaused = null;
    _resetQueue(
      paused?.range.start ?? _offset,
      preserveIdleRetry: afterInterruption,
    );
    _httpPaused = paused;
    _schedulePump(token);
    await _pumps;
  }

  bool _current(int token) =>
      !closed && token == _generation && wantPlay && _allowed;

  bool get _canSeekSpeech =>
      !closed && _allowed && error == null && _estimatedDurationMs > 0;

  void _seekSpeech(int milliseconds) {
    // The previous chapter can still be on the platform while a notification
    // is in flight, even after the next chapter's text has loaded.
    if (!_canSeekSpeech ||
        !NativePlayer.ownsRemoteChapter(_mediaOwner, speechId)) {
      return;
    }
    _seekOffset((milliseconds / _estimatedDurationMs * _text.length).round());
  }

  /// 页面直接提供句首的 UTF-16 偏移，不经由通知栏的估算时长换算。
  void seekToSentence(String chapterId, int offset) {
    if (!canSeekSentence ||
        !_allowed ||
        speechId != chapterId ||
        _sampleId != null) {
      return;
    }
    _seekOffset(offset);
  }

  void _seekOffset(int target) {
    // Leave a playable character at the end. A whitespace-only suffix never
    // produces an utterance, so there would be no completion callback.
    final last = _text.trimRight().length - 1;
    if (last < 0) return;
    _offset = _safeOffset(target.clamp(0, last));
    _resetQueue(_offset);
    _rangeSeen = false;
    _pieceStart = _pieceEnd = _offset;
    completed = false;
    if (_usesAudioFiles && wantPlay) {
      unawaited(_jumpHttp(++_generation));
    } else if (wantPlay && !loading) {
      // The first utterance flushes both the playing and queued sentences.
      _schedulePump(++_generation);
    } else {
      _publish(seeked: true);
    }
    unawaited(_persistProgress());
  }

  int _safeOffset(int offset) {
    if (offset > 0 && offset < _text.length) {
      final unit = _text.codeUnitAt(offset);
      if (unit >= 0xdc00 && unit <= 0xdfff) return offset - 1;
    }
    return offset;
  }

  /// Drops the engine side of the session and rewinds the enqueue cursor.
  void _resetQueue(int offset, {bool preserveIdleRetry = false}) {
    _httpPaused?.clip.release();
    _httpPaused = null;
    _httpSampleRequest?.cancel();
    _httpRanges = null;
    _sampleId = null;
    _queued.clear();
    _speakingId = null;
    _cursor = offset;
    _flushing = true;
    if (!preserveIdleRetry) _retriedAfterIdle = false;
  }

  /// Keeps the engine queue one sentence ahead of the voice.
  ///
  /// Speaking a sentence and waiting for `done` before the next one leaves an
  /// audible hole every few seconds, so the next utterance is appended while
  /// the current one plays. One ahead is enough to hide the start latency and
  /// still stops promptly.
  Future<void> _pump(int token, {required bool retryAfterIdle}) async {
    if (!_current(token)) return;
    if (_httpPlayer != null || _httpRequest != null) return;
    final upcoming = nextCue(_httpPaused?.range.start ?? _cursor);
    if (upcoming != null && _voiceUsesFile(upcoming.voice)) {
      if (_queued.isNotEmpty) return;
      if (_activeSystem) {
        _activeSystem = false;
        await _engineCall<void>(SystemTts.stop);
      }
      if (_current(token)) await _pumpHttp(token);
      return;
    }
    // Re-checked per sentence: a pause inside the loop must not enqueue more.
    // The macOS flutter_tts bridge has one callback ID and no per-sentence
    // start events. Keep its ID bound to the utterance actually playing.
    // 部分引擎在真正播出时才读取音色。分角色时不预排另一种音色。
    final queueDepth = isMacOSDesktop || _roles?.enabled == true ? 1 : 2;
    while (_current(token) && _queued.length < queueDepth) {
      final cue = nextCue(_cursor);
      if (cue == null) return;
      final range = (start: cue.start, end: cue.end);
      final voice = cue.voice;
      if (_voiceUsesFile(voice)) return;
      _cursor = range.end;
      final id = '${identityHashCode(this)}-${++_serial}';
      _queued[id] = range;
      final roleEngine = SystemTtsVoiceBinding.isEncoded(voice)
          ? SystemTtsVoiceBinding.decode(voice!).engine ??
                _systemDefaults.engine
          : _systemDefaults.engine;
      // A backend handoff or initialize() releases native audio focus. The
      // first utterance must request focus again rather than append to a queue.
      final flush =
          _flushing ||
          isMacOSDesktop ||
          !_activeSystem ||
          !_nativeReady ||
          _nativeEngine != roleEngine;
      _flushing = false;
      // A drained queue can be refilled without a flush (e.g. a role change).
      // Engines that skip onStart still need a current sentence for ranges
      // and for recovery if the new utterance never completes.
      if (flush || (isAndroidPlatform && _queued.length == 1)) {
        _show(id, range);
      }
      if (flush) {
        // Android 15+ requires foreground eligibility before requesting audio
        // focus.
        await _notificationQueue;
        if (!_current(token) || !_queued.containsKey(id)) return;
      }
      await _engineCall<void>(() async {
        if (!_current(token)) return;
        if (isHttpTts ||
            SystemTtsVoiceBinding.isEncoded(voice) ||
            _nativeEngine != _systemDefaults.engine) {
          await _ensureRoleSystem(voice, token);
        } else if (_appliedVoice != voice) {
          // Android can lose a voice pack after the cast was saved.
          // Keep the assignment intact and cache only the accepted voice.
          final candidates = <String?>{
            voice,
            if (cue.line != null &&
                _roles!.speaker(cue.line!) != NarrationRoles.narrator &&
                voice != _voice &&
                _roles!.voices[NarrationRoles.fallback] != null)
              _roles!.voices[NarrationRoles.fallback],
            if (_roles?.enabled == true &&
                _roles!.voices[NarrationRoles.narrator] != null)
              _roles!.voices[NarrationRoles.narrator],
            _voice,
            null,
          };
          for (final candidate in candidates.where(
            (v) =>
                !HttpTtsVoiceBinding.isEncoded(v) &&
                !SystemTtsVoiceBinding.isEncoded(v),
          )) {
            if (!_current(token)) return;
            if (candidate == _appliedVoice) break;
            try {
              await SystemTts.setVoice(candidate);
              _appliedVoice = candidate;
              break;
            } on PlatformException catch (error) {
              if (error.code != 'voice_unavailable' || candidate == null) {
                rethrow;
              }
            }
          }
          if (!_current(token)) return;
        }
        if (!_current(token)) return;
        _activeSystem = true;
        loading = false;
        final text = _text.substring(range.start, range.end);
        await SystemTts.speak(
          text,
          id,
          queue: !flush,
          retryAfterIdle: flush && retryAfterIdle,
          delivery: _delivery(text, cue.line),
        );
        if (_current(token)) {
          // Desktop bridges may acknowledge speech without per-utterance start events.
          if (!isAndroidPlatform) _preparedPlayback();
          _syncMix(playing: true);
          _prefetchHttp(token);
          _maybePrewarmHttpChapter(token);
        }
      });
      if (!_current(token)) return;
    }
  }

  BackendRequest? _httpPrewarmRequest;
  TextReplacementCancellation? _httpPrewarmReplacement;
  String? _httpPrewarmTarget;
  final Set<String> _httpPrewarmSources = {};
  ({String id, String? edit, TextReplacementResult display})? _httpWarmDisplay;
  List<({int start, int end})>? _httpRanges;

  void _cancelHttpPrewarm() {
    _httpPrewarmRequest?.cancel();
    _httpPrewarmReplacement?.cancel();
    _httpPrewarmRequest = null;
    _httpPrewarmReplacement = null;
    _httpPrewarmTarget = null;
    _httpPrewarmSources.clear();
    _httpWarmDisplay = null;
  }

  ({int index, int? sourceOffset})? _nextHttpChapter() {
    final extra = _logical?.continuations;
    if (extra != null && extra.isNotEmpty) {
      final part = extra.indexOf(canonicalIndex) + 1;
      if (part < extra.length) {
        final id = book.chapters[extra[part]].itemId;
        final i = _chapters.indexWhere((c) => c.itemId == id);
        return i < 0 ? null : (index: i, sourceOffset: null);
      }
    }
    if (_sleepChoice.chapters == 1 || directoryIndex + 1 >= directory.length) {
      return null;
    }
    if (_logical == null) return (index: index + 1, sourceOffset: null);
    final node = _outline!.readable[directoryIndex + 1];
    final i = _chapters.indexWhere((c) => c.itemId == node.chapterId);
    return i < 0 ? null : (index: i, sourceOffset: node.start);
  }

  void _maybePrewarmHttpChapter(int token) {
    if (!_usesAudioFiles || !httpPrewarmNextChapter || !_current(token)) return;
    final ranges = _httpRanges ??= [
      for (var cue = nextCue(0); cue != null; cue = nextCue(cue.end))
        (start: cue.start, end: cue.end),
    ];
    if (ranges.isEmpty) return;
    final multiRole = _roles?.enabled == true;
    final fraction = (ranges.length * (multiRole ? .6 : .75)).floor();
    final remaining = (ranges.length - (multiRole ? 15 : 6)).clamp(
      0,
      ranges.length,
    );
    final threshold = fraction < remaining ? fraction : remaining;
    final at = ranges.indexWhere((range) => range.end > _pieceStart);
    if (at < threshold) return;
    final next = _nextHttpChapter();
    if (next == null) return;
    final target = _chapters[next.index];
    final key = '${target.itemId}@${next.sourceOffset}';
    if (_httpPrewarmTarget == key) return;
    _cancelHttpPrewarm();
    _httpPrewarmTarget = key;
    final request = _httpPrewarmRequest = BackendRequest();
    final replacement = _httpPrewarmReplacement = TextReplacementCancellation();
    unawaited(
      _prewarmHttpChapter(
        token,
        target,
        next.sourceOffset,
        request,
        replacement,
      ),
    );
  }

  Future<void> _prewarmHttpChapter(
    int token,
    Chapter target,
    int? sourceOffset,
    BackendRequest request,
    TextReplacementCancellation replacement,
  ) async {
    bool valid() =>
        _current(token) &&
        !request.isCancelled &&
        identical(_httpPrewarmRequest, request);
    try {
      final section = book.chapters.indexWhere(
        (c) => c.itemId == target.itemId,
      );
      if (section < 0) return;
      final edit = ReaderStyleStore.instance.chapterContentEdit(
        book.bookId,
        target.itemId,
      );
      if (_outline != null) await book.verifyEpubChapter?.call(target.itemId);
      if (!valid()) return;
      final display = await book
          .loadDisplay(section, request: request, cancellation: replacement)
          .timeout(
            const Duration(seconds: 30),
            onTimeout: () {
              request.cancel();
              replacement.cancel();
              throw TimeoutException('预加载超时');
            },
          );
      if (!valid()) return;
      _httpWarmDisplay = (id: target.itemId, edit: edit, display: display);
      final spoken = systemTtsSpokenText(
        target.title,
        display.bodyBlocks(target.title),
      );
      final projected = _projectSpeech(
        outline: _outline,
        section: section,
        display: display,
        title: target.title,
        text: spoken.text,
        titleLength: spoken.titleLength,
        offset: 0,
        sourceOffset: sourceOffset,
      );
      final script = NarrationRoles(
        book.bookId,
        projected.logical == null
            ? target.itemId
            : '${target.itemId}@${projected.logical!.start}',
        projected.text,
        _engine,
      );
      await script.load(
        originalId: target.itemId,
        originalText: spoken.text,
        originalOffset: projected.base,
      );
      var cursor = 0;
      final openingCount = script.enabled ? 4 : 3;
      for (var count = 0; count < openingCount && valid(); count++) {
        final sentence = nextSentenceRange(
          projected.text,
          cursor,
          maxLength: _maxLength,
        );
        if (sentence == null) break;
        final cue = script.segment(sentence.start, sentence.end);
        final text = projected.text.substring(sentence.start, cue.end);
        cursor = cue.end;
        if (!_voiceUsesFile(cue.voice)) continue;
        if (_voiceIsHttp(cue.voice)) {
          _httpPrewarmSources.add(_resolveHttpVoice(cue.voice).id);
        }
        final clip = await _obtainAudioClip(
          text: text,
          voice: cue.voice,
          request: request,
          delivery: script.enabled
              ? script
                    .deliveryFor(script.roleFor(cue.line))
                    ?.parameters(text, rate: _rate, basePitch: _pitch)
              : null,
        );
        clip.release();
        cursor = cue.end;
      }
    } catch (_) {
      // Speculative failures never stop current playback. Foreground loading
      // remains authoritative and can retry the missing chapter or clip.
    }
  }

  void _cancelHttpPrefetch({bool preserveCurrent = false}) {
    _cancelHttpPrewarm();
    final active = preserveCurrent && _httpRequest != null ? _pieceStart : null;
    final obsolete = _httpPrefetch.keys
        .where((start) => start != active)
        .toList();
    for (final start in obsolete) {
      final job = _httpPrefetch.remove(start)!;
      job.request.cancel();
      unawaited(
        job.future.then<void>(
          (clip) => clip.release(),
          onError: (Object _, StackTrace _) {},
        ),
      );
    }
  }

  ({BackendRequest request, Future<HttpTtsCachedClip> future})
  _scheduleHttpClip(({int start, int end}) range, int token) {
    final existing = _httpPrefetch[range.start];
    if (existing != null) return existing;
    final request = BackendRequest();
    if (!_current(token)) request.cancel();
    final text = _text.substring(range.start, range.end);
    final future =
        _obtainAudioClip(
          text: text,
          voice: _roles?.segment(range.start, range.end).voice,
          request: request,
          delivery: _delivery(
            text,
            _roles?.segment(range.start, range.end).line,
          ),
        ).then((clip) {
          if (!_current(token) || request.isCancelled) {
            clip.release();
            throw BackendRequestAborted('请求已取消');
          }
          return clip;
        });
    final job = (request: request, future: future);
    _httpPrefetch[range.start] = job;
    // A speculative failure must not interrupt the current sentence. Remove
    // it so that the foreground can retry when this sentence becomes current.
    unawaited(
      future.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (identical(_httpPrefetch[range.start]?.request, job.request)) {
            _httpPrefetch.remove(range.start);
          }
        },
      ),
    );
    return job;
  }

  Future<HttpTtsCachedClip> _obtainAudioClip({
    required String text,
    required String? voice,
    required BackendRequest request,
    Map<String, Object>? delivery,
  }) {
    final rate = _voiceIsHttp(voice)
        ? _rate
        : (delivery?['roleRate'] as num?)?.toDouble() ?? _rate;
    if (_voiceIsHttp(voice)) {
      final rule = _resolveHttpVoice(voice);
      return _httpCache.obtain(
        key: LegadoHttpTtsCache.key(rule, text, rate),
        cancellation: request,
        synthesize: () => _httpSynthesizer.synthesize(
          rule: rule,
          text: text,
          rate: rate,
          cancellation: request,
        ),
      );
    }
    final ref = SystemTtsVoiceBinding.isEncoded(voice)
        ? SystemTtsVoiceBinding.decode(voice!)
        : SystemTtsVoiceBinding(voice: voice);
    final engine = ref.engine ?? _fileDefaultEngine;
    final name =
        ref.voice ?? (ref.engine == null ? _systemDefaults.voice : null);
    final pitch = (delivery?['rolePitch'] as num?)?.toDouble() ?? _pitch;
    return _httpCache.obtain(
      key: SystemTtsFileSynthesizer.key(
        text: text,
        engine: engine,
        voice: name,
        rate: rate,
        pitch: pitch,
      ),
      cancellation: request,
      synthesize: () => _fileSynthesizer.synthesize(
        text: text,
        engine: engine,
        voice: name,
        rate: rate,
        pitch: pitch,
        cancellation: request,
      ),
    );
  }

  void _prefetchHttp(int token) {
    var cursor = _cursor;
    final depth = _roles?.enabled == true ? 3 : 2;
    for (var ahead = 0; ahead < depth && _current(token); ahead++) {
      final cue = nextCue(cursor);
      if (cue == null) break;
      final range = (start: cue.start, end: cue.end);
      if (_voiceUsesFile(cue.voice)) _scheduleHttpClip(range, token);
      cursor = range.end;
    }
  }

  Future<void> _pumpHttp(int token) async {
    if (!_current(token) || _httpPlayer != null || _httpRequest != null) return;
    _preparePlayback();
    final paused = _httpPaused;
    _httpPaused = null;
    final cue = nextCue(_cursor);
    final range =
        paused?.range ??
        (cue == null ? null : (start: cue.start, end: cue.end));
    if (range == null) return;
    _cursor = range.end;
    final id = '${identityHashCode(this)}-${++_serial}';
    _queued[id] = range;
    final request = _httpRequest = BackendRequest();
    if (paused != null) {
      _httpClip = paused.clip;
      _httpStartPosition = paused.position;
    }
    loading = true;
    _show(id, range);
    HttpTtsCachedClip? decoderClip;
    try {
      // Submit the loading notification before starting synthesis/network work.
      await _notificationQueue;
      if (!_current(token) || request.isCancelled) {
        paused?.clip.release();
        return;
      }
      HttpTtsCachedClip clip;
      int? resumeMs;
      final canResume =
          paused != null &&
          paused.clip.isValid &&
          await paused.clip.file.exists();
      if (!_current(token) || request.isCancelled) {
        paused?.clip.release();
        return;
      }
      if (canResume) {
        clip = paused.clip;
        resumeMs = paused.position.inMilliseconds;
      } else {
        paused?.clip.release();
        _httpClip = null;
        _httpStartPosition = null;
        do {
          final job = _scheduleHttpClip(range, token);
          clip = await job.future;
          if (identical(_httpPrefetch[range.start]?.request, job.request)) {
            _httpPrefetch.remove(range.start);
          }
          if (!clip.isValid) clip.release();
        } while (!clip.isValid && _current(token) && !request.isCancelled);
      }
      if (!_current(token) || request.isCancelled) {
        clip.release();
        return;
      }
      _httpClip = clip;
      decoderClip = clip;
      final voice = _roles?.segment(range.start, range.end).voice;
      _httpActiveRule = _voiceIsHttp(voice) ? _resolveHttpVoice(voice) : null;
      _httpStartPosition = Duration(milliseconds: resumeMs ?? 0);
      final file = clip.file;
      ++_httpPlayerGeneration;

      final player = _httpPlayerFactory()
        ..iosMediaOwner = _mediaOwner
        ..narrationFocusOwner = _androidSessionFocus ? _mediaOwner : null;
      final generation = _httpPlayerGeneration;
      _httpPlayer = player;
      player.onAudioFocusLost = () {
        if (_current(token) &&
            generation == _httpPlayerGeneration &&
            identical(_httpPlayer, player)) {
          unawaited(_stopForFocusLoss());
        }
      };
      _httpPlayingSubscription = player.playingStream.listen((playing) {
        if (_current(token) &&
            generation == _httpPlayerGeneration &&
            identical(_httpPlayer, player)) {
          if (playing) _preparedPlayback();
          _syncMix(playing: playing, hold: !playing);
        }
      });
      _httpCompleteSubscription = player.completedStream.listen((completed) {
        if (completed) {
          unawaited(_httpUtteranceDone(token, generation, id, player));
        }
      });
      _httpPositionSubscription = player.positionStream.listen((position) {
        if (_current(token) && generation == _httpPlayerGeneration) {
          _httpPositionChanged(position, player.duration);
        }
      });
      _httpErrorSubscription = player.errorStream.listen((error) {
        if (_current(token) && generation == _httpPlayerGeneration) {
          unawaited(_failHttpClip(clip, _httpDecodeError(error)));
        }
      });
      await player.create(file.uri.toString(), '', startMs: resumeMs);
      if (!_current(token) || request.isCancelled) return;
      _httpStartPosition = null;
      if (player.lastError case final Object error) {
        throw _httpDecodeError(error);
      }
      await player.setRate(
        (_httpActiveRule == null || _httpActiveRule!.validate().usesSpeakSpeed)
            ? 1
            : _rate,
      );
      if (!_current(token) || request.isCancelled) return;
      if (isMediaDesktop) {
        await DesktopListeningVolume.apply(player);
        if (!_current(token) || request.isCancelled) return;
      }
      if (_httpActiveRule == null) {
        final delivery = _delivery(
          _text.substring(range.start, range.end),
          _roles?.segment(range.start, range.end).line,
        );
        final gain = delivery?['balance'] == true
            ? systemTtsWavGain(await file.readAsBytes())
            : 1.0;
        if (!_current(token) || request.isCancelled) return;
        await player.setVolume(
          ((delivery?['roleVolume'] as num?)?.toDouble() ?? 1) * gain,
        );
        if (!_current(token) || request.isCancelled) return;
      }
      await player.play();
      if (!_current(token) || request.isCancelled) return;
      if (!player.playWhenReady) {
        await _stopForFocusLoss();
        return;
      }
      loading = false;
      if (player.playing) _preparedPlayback();
      _prefetchHttp(token);
      _maybePrewarmHttpChapter(token);
      // playWhenReady may stay true while Media3 suppresses playback.
      _syncMix(playing: player.playing, hold: !player.playing);
      _publish();
    } catch (error) {
      paused?.clip.release();
      if (!_current(token) || request.isCancelled) return;
      if (decoderClip != null) {
        await _failHttpClip(decoderClip, error);
      } else {
        await _fail(error);
      }
    } finally {
      if (identical(_httpRequest, request)) _httpRequest = null;
    }
  }

  Future<void> _failHttpClip(HttpTtsCachedClip clip, Object error) async {
    final invalidated = _httpCache.invalidate(clip);
    await _fail(error);
    await invalidated;
  }

  void _httpPositionChanged(Duration position, Duration duration) {
    _offset = _httpTextOffset(position, duration);
    _publish(notification: false);
  }

  int _httpResumeOffset() {
    final player = _httpPlayer;
    if (player == null) return _offset;
    return _httpTextOffset(
      player.position,
      player.duration,
      resume: !player.completed,
    );
  }

  static final _httpWord = RegExp(r'[^\s\p{P}]+', unicode: true);

  int _httpTextOffset(
    Duration position,
    Duration duration, {
    bool resume = false,
  }) {
    final range = _queued[_speakingId];
    if (range == null || duration <= Duration.zero) return _offset;
    final fraction = (position.inMicroseconds / duration.inMicroseconds).clamp(
      0.0,
      1.0,
    );
    final offset = range.start + ((range.end - range.start) * fraction).round();
    // A time estimate can reach closing punctuation or even round up to
    // the end before completion. Resume with the last word in that case.
    if (resume) {
      final word = _httpWord
          .allMatches(_text.substring(range.start, range.end))
          .lastOrNull;
      if (word == null) return range.start;
      if (offset >= range.start + word.end) return range.start + word.start;
    }
    if (offset == range.end && _httpPlayer?.completed != true) {
      return _safeOffset(offset - 1);
    }
    return _safeOffset(offset);
  }

  Future<void> _httpUtteranceDone(
    int token,
    int playerGeneration,
    String id,
    NativePlayer player,
  ) async {
    if (!_current(token) ||
        playerGeneration != _httpPlayerGeneration ||
        !identical(_httpPlayer, player)) {
      return;
    }
    final range = _queued.remove(id);
    if (range == null) return;
    _syncMix(playing: false, hold: true);
    // Commit the completed boundary before releasing the decoder: a focus
    // interruption during release must resume the next sentence.
    _speakingId = null;
    _offset = range.end;
    _pieceStart = range.start;
    _pieceEnd = range.end;
    _preparePlayback();
    await _disposeHttpPlayer();
    if (!_current(token)) return;
    loading = false;
    if (nextSentenceRange(_text, _cursor, maxLength: _maxLength) == null) {
      await _advance(token);
      return;
    }
    // The next sentence publishes the new offset together with its loading state.
    _publish(notification: !isAndroidPlatform);
    _schedulePump(token);
  }

  /// HTTP has one independent decoder per sentence. A chapter-relative text
  /// offset cannot be used as a timestamp inside the old sentence's audio.
  Future<void> _jumpHttp(int token) async {
    _preparePlayback();
    _cancelHttpPrefetch();
    _httpRequest?.cancel();
    _httpRequest = null;
    _syncMix(playing: false);
    loading = true;
    _publish(seeked: true);
    await _disposeHttpPlayer();
    if (_nativeReady || _activeSystem) {
      _activeSystem = false;
      await _engineCall<void>(SystemTts.stop);
    }
    if (_current(token)) _schedulePump(token);
  }

  Future<void> _httpSeek(int milliseconds) async {
    final player = _httpPlayer;
    if (player == null || milliseconds < 0) return;
    try {
      await player.seek(Duration(milliseconds: milliseconds));
      if (identical(player, _httpPlayer)) {
        _httpPositionChanged(player.position, player.duration);
      }
    } catch (error) {
      if (identical(player, _httpPlayer)) await _fail(_httpDecodeError(error));
    }
  }

  Future<void> _disposeHttpPlayer() async {
    ++_httpPlayerGeneration;
    final player = _httpPlayer;
    _httpPlayer = null;
    final playingSub = _httpPlayingSubscription;
    _httpPlayingSubscription = null;
    final completedSub = _httpCompleteSubscription;
    final positionSub = _httpPositionSubscription;
    final errorSub = _httpErrorSubscription;
    final clip = _httpClip;
    _httpClip = null;
    _httpStartPosition = null;
    _httpCompleteSubscription = null;
    _httpPositionSubscription = null;
    _httpErrorSubscription = null;
    await playingSub?.cancel();
    await completedSub?.cancel();
    await positionSub?.cancel();
    await errorSub?.cancel();
    if (player != null) {
      try {
        await player.dispose();
      } catch (_) {
        // Teardown errors must not replace the user's playback error.
      }
    }
    clip?.release();
  }

  Object _httpDecodeError(Object error) {
    if (error is LegadoHttpTtsException) return error;
    if (error is NativePlaybackException && error.message.trim().isNotEmpty) {
      return LegadoHttpTtsException('本机无法解码或播放朗读音频：${error.message}');
    }
    return LegadoHttpTtsException(
      '本机无法打开朗读音频（${error.runtimeType}）；请检查音频格式和播放器权限',
      cause: error,
    );
  }

  /// Speak/pause/stop calls share one queue so a late pause/stop can never land
  /// after the next resume's speak and silence it.
  Future<T> _engineCall<T>(Future<T> Function() call) {
    final next = _engineQueue.then((_) => call());
    _engineQueue = next.then<void>((_) {}).catchError((Object _) {});
    return next;
  }

  /// Serializes [_pump]. Two overlapping runs would append a sentence behind
  /// the one a pending flush is about to replace: the engine drops it and the
  /// reader waits for a `done` that never comes.
  void _schedulePump(int token, {bool retryAfterIdle = false}) {
    // Only the watchdog's immediate retry uses Android's retained focus.
    // A later focus resume still counts that attempt but sends a normal speak.
    final next = _pumps.then(
      (_) => _pump(token, retryAfterIdle: retryAfterIdle),
    );
    _pumps = next.catchError((Object e) async {
      if (closed || token != _generation) return;
      if (e is PlatformException && e.code == 'tts_interrupted') {
        if (e.details == true) {
          await _pauseForInterruption();
        } else {
          await _stopForFocusLoss();
        }
        return;
      }
      await _fail(e);
    });
  }

  /// Points the reader at [id] and publishes its sentence.
  void _show(String id, ({int start, int end}) range) {
    // The previous utterance's done event can already have advanced to this id.
    if (_speakingId == id) return;
    if (_rangeSeen) _rangeCapable = true;
    _rangeSeen = false;
    _speakingId = id;
    _pieceStart = range.start;
    _pieceEnd = range.end;
    _offset = range.start;
    _publish();
  }

  MapEntry<String, ({int start, int end})>? _earliest() {
    MapEntry<String, ({int start, int end})>? best;
    for (final entry in _queued.entries) {
      if (best == null || entry.value.start < best.value.start) best = entry;
    }
    return best;
  }

  Future<void> _advance(int token) async {
    if (!_current(token)) return;
    final extra = _logical?.continuations;
    if (extra != null && extra.isNotEmpty) {
      final nextPart = extra.indexOf(canonicalIndex) + 1;
      if (nextPart < extra.length) {
        final id = book.chapters[extra[nextPart]].itemId;
        await openChapter(_chapters.indexWhere((c) => c.itemId == id));
        return;
      }
    }
    final last = directoryIndex + 1 >= directory.length;
    final counting = _sleepChoice.chapters != null;
    _sleepChoice = _sleepChoice.afterChapter(isLast: last);
    if (last || (counting && _sleepChoice.isOff)) {
      // 记住句队列已耗尽，避免手动继续时在章末空转。
      completed = true;
      await pause();
      return;
    }
    await openDirectoryEntry(directoryIndex + 1);
  }

  void _event(dynamic value) {
    if (closed || value is! Map) return;
    if (value['type'] == 'mixError') {
      if (value['request'] == _mixRequest) _mixFailed(_mixRequest);
      return;
    }
    // Only the active backend owns focus/completion events. Native events
    // from the previous segment must not pause or advance an HTTP segment.
    if (!_activeSystem && _usesAudioFiles ||
        _httpPlayer != null ||
        _httpRequest != null) {
      return;
    }
    if (value['type'] == 'interrupted') {
      // 旧事件没有 keepFocus 字段，按临时打断处理以兼容既有调用方。
      if (value['keepFocus'] == false) {
        unawaited(_stopForFocusLoss());
      } else {
        // 焦点被临时抢走（来电、导航提示）：停朗读但**不弃焦点**，等系统
        // 交还焦点时的 focus_resume 自动续播。带不带 id 都一样处理。
        unawaited(_pauseForInterruption());
      }
      return;
    }
    final id = value['id'];
    if (value['type'] == 'engine_stopped') {
      // Linux can report a disconnected engine without an utterance ID.
      // Android's onStop belongs only to the utterance that was stopped.
      if (id is String &&
          id.isNotEmpty &&
          id != _sampleId &&
          !_queued.containsKey(id)) {
        return;
      }
      unawaited(_fail(StateError('朗读引擎已停止，请重试')));
      return;
    }
    if (value['type'] == 'focus_resume') {
      _focusGained();
      return;
    }
    if (id is! String) return;
    if (id == _sampleId) {
      if (value['type'] == 'done' || value['type'] == 'error') {
        unawaited(stopRoleSample());
      }
      return;
    }
    final range = _queued[id];
    // A queued utterance that has not started yet, or a callback from the
    // piece that is already behind us: neither may move the reader.
    if (range == null && id != _speakingId) return;
    // Android plays the queue in order but some engines omit or delay onDone.
    // A later start/done proves playback has passed the preceding sentence.
    // Synthesis and range events can arrive early and must not retire it.
    if (isAndroidPlatform &&
        range != null &&
        (value['type'] == 'start' || value['type'] == 'done')) {
      final count = _queued.length;
      _queued.removeWhere((_, earlier) => earlier.end <= range.start);
      if (_queued.length != count) {
        _retriedAfterIdle = false;
        _speakingId = null;
      }
    }
    switch (value['type']) {
      case 'start':
        _preparedPlayback();
        if (range != null) _show(id, range);
        _schedulePump(_generation);
      case 'range':
        final start = value['start'];
        if (range == null ||
            id != _speakingId ||
            start is! int ||
            start < 0 ||
            start >= range.end - range.start) {
          return;
        }
        _rangeSeen = true;
        _offset = _safeOffset(range.start + start);
        _publish(notification: false);
      case 'done':
        _preparedPlayback();
        _retriedAfterIdle = false;
        _queued.remove(id);
        if (_speakingId == id) _speakingId = null;
        if (range != null) _offset = range.end;
        // Engines that never call `onRangeStart` still fire `done`, so the
        // highlight is advanced here as well — the next sentence is already
        // playing by the time this lands.
        final next = _earliest();
        if (next != null) {
          _show(next.key, next.value);
        } else if (nextSentenceRange(_text, _cursor, maxLength: _maxLength) ==
            null) {
          final token = _generation;
          unawaited(_advance(token));
          return;
        }
        _schedulePump(_generation);
      case 'error':
        // The Android watchdog has already flushed the idle engine. Reissue
        // only the active sentence, once, without acquiring audio focus.
        if (value['code'] == 'engine_timeout' &&
            value['canRetry'] == true &&
            isAndroidPlatform &&
            !_retriedAfterIdle &&
            _current(_generation) &&
            !loading &&
            id == _speakingId &&
            range != null &&
            NativePlayer.ownsRemoteOwner(_mediaOwner)) {
          _syncMix(playing: false);
          final restart = _text.substring(_offset, range.end).trim().isEmpty
              ? range.start
              : _offset;
          _resetQueue(restart);
          _retriedAfterIdle = true;
          _schedulePump(++_generation, retryAfterIdle: true);
          return;
        }
        final message = value['code'] == 'engine_timeout'
            ? '朗读引擎响应超时，点「重试」从当前位置继续'
            : '引擎朗读失败，请检查音色或网络后重试';
        unawaited(_fail(StateError(message)));
    }
  }

  Future<void> toggle() => wantPlay ? pause() : resume();

  void _focusGained() {
    unawaited(_resumeAfterFocusGain());
  }

  Future<void> _resumeAfterFocusGain() async {
    await _interruptionPause;
    if (closed || !_resumeOnFocusGain) return;
    if (!_allowed) {
      // 挂断那一下人还在通话界面或锁屏上：等回到前台再补。
      _pendingFocusResume = true;
      return;
    }
    _pendingFocusResume = false;
    _resumeOnFocusGain = false;
    await _resume(afterInterruption: true);
  }

  Future<void> resume() => _resume(afterInterruption: false);

  Future<void> _resume({required bool afterInterruption}) async {
    IosAudioSession.cancelInterruption(_mediaOwner);
    if (closed || wantPlay || !_allowed) return;
    _pendingFocusResume = false;
    _resumeOnFocusGain = false;
    if (completed && directoryIndex + 1 < directory.length) {
      await openDirectoryEntry(directoryIndex + 1);
      return;
    }
    if (_text.isEmpty) {
      await openChapter(
        index,
        offset: _offset,
        afterInterruption: afterInterruption,
      );
      return;
    }
    final token = ++_generation;
    wantPlay = true;
    if (isLinuxDesktop || isIOSPlatform) {
      NativePlayer.claimRemoteOwner(_mediaOwner);
    }
    error = null;
    if (completed) {
      _offset = 0;
      completed = false;
    }
    try {
      await _begin(token, afterInterruption: afterInterruption);
    } catch (e) {
      if (!closed && token == _generation) await _fail(e);
    }
  }

  /// 用户主动暂停（阅读页胶囊、听书面板的暂停钮）。
  ///
  /// 和被打断不一样：用户按停之后可能去放音乐、打游戏，这时还占着音频焦点
  /// 会让蓝牙播放键、媒体通知都指向这个已经停下的朗读。所以这里照旧 `stop()`，
  /// 把焦点交还；`_pauseForInterruption` 才保留焦点等系统交还后自动续播。
  Future<void> pause() async {
    IosAudioSession.cancelInterruption(_mediaOwner);
    _visibilityResumeGeneration = null;
    if (closed) return;
    // 用户（或任何非焦点路径）主动暂停：清掉「挂断后自动续播」的意图，
    // 电话里自己按停的，挂断后不会被复活。
    _resumeOnFocusGain = false;
    _pendingFocusResume = false;
    await _halt(keepFocus: false);
    await _persistProgress();
  }

  /// 焦点被临时抢走（来电、导航提示）造成的暂停：记下打断前是否在播，
  /// 焦点交还（focus_resume）时据此续播。用户手动暂停会清掉这个意图。
  Future<void> _pauseForInterruption() async {
    if (closed || (!wantPlay && !loading)) return;
    if (wantPlay) _resumeOnFocusGain = true;
    await (_interruptionPause = _halt(keepFocus: true));
  }

  /// 永久丢失焦点（其他应用接管媒体音频、拔耳机）后不能等 GAIN：旧焦点
  /// 已经交还，系统不会再发恢复事件。下次播放必须重新初始化引擎并重新
  /// 申请焦点，否则在线引擎可能继续“成功”朗读但实际没有输出。
  Future<void> _stopForFocusLoss() async {
    if (closed) return;
    _resumeOnFocusGain = false;
    _pendingFocusResume = false;
    _ready = false;
    _nativeReady = false;
    await _halt(keepFocus: false);
    await _persistProgress();
  }

  /// [keepFocus] 为真时停朗读但**不放弃音频焦点**：一旦弃了，系统在对方
  /// 说完后就不会再发 GAIN，自动续播永远等不到。只有「被打断」这一种暂停
  /// 需要它；用户手动暂停与出错停下都交还焦点。
  Future<void> _halt({required bool keepFocus}) async {
    _preparedPlayback();
    _syncMix(playing: false);
    ++_generation;
    if (isAndroidPlatform) {
      _notificationQueue = Future<void>.value();
      unawaited(NativePlayer.cancelListenForegroundStart(_mediaOwner));
    }
    _loadRequest?.cancel();
    final player = _httpPlayer;
    final range = _queued[_speakingId];
    final paused =
        _currentUsesFile &&
            (player?.isCreated == true || _httpStartPosition != null) &&
            player?.completed != true &&
            range != null &&
            _httpClip?.isValid == true &&
            error == null
        ? (
            clip: _httpClip!.retain(),
            range: range,
            position: _httpStartPosition ?? player!.position,
            rate: _rate,
          )
        : _httpPaused;
    if (paused != null) _httpPaused = null;
    if (_usesAudioFiles) {
      _offset = _httpResumeOffset();
      _cancelHttpPrefetch();
      _httpRequest?.cancel();
      _httpRequest = null;
    }
    _resetQueue(_offset, preserveIdleRetry: keepFocus);
    _httpPaused = paused;
    wantPlay = false;
    loading = false;
    _publish();
    if (_androidSessionFocus && !keepFocus) {
      await NativePlayer.releaseNarrationFocus(_mediaOwner);
    }
    await _disposeHttpPlayer();
    if (_nativeReady || _activeSystem || !isHttpTts) {
      try {
        await _engineCall<void>(
          () => keepFocus ? SystemTts.pause() : SystemTts.stop(),
        );
      } catch (_) {}
    }
  }

  Future<void> _fail(Object e) async {
    if (closed) return;
    error = e is LegadoHttpTtsException ? e.message : SystemTts.errorMessage(e);
    _ready = false;
    await pause();
  }

  ({int offset, int length})? _readingPosition() {
    final display = _displayContent;
    if (display == null || _text.isEmpty) return null;
    final source = display.source;
    final rawTitle = chapter.title;
    final hasTitle = _spokenTitleLength > 0;
    final body = source.readingBody(rawTitle);
    var sourceStart = rawTitle.isEmpty ? 0 : rawTitle.length + 1;
    var spokenStart = hasTitle
        ? (_fullSpeechLength > _spokenTitleLength
              ? _spokenTitleLength + 1
              : _fullSpeechLength)
        : 0;
    var sourceOffset = sourceStart;
    var found = false;
    final absolute = physicalSpokenOffset;
    if (hasTitle && absolute <= _spokenTitleLength) {
      sourceOffset = absolute >= _spokenTitleLength
          ? rawTitle.length
          : absolute.clamp(0, rawTitle.length);
      found = true;
    }
    for (final (index, block) in body.blocks.indexed) {
      sourceStart += body.sourceGapBefore(index);
      final sourceLength = block.readerText.length;
      if (block is ChapterParagraph) {
        final originalIndex = body.sourceIndex(index);
        if (originalIndex >= display.content.blocks.length) {
          sourceStart += sourceLength + 1;
          continue;
        }
        final shown = display.content.blocks[originalIndex] as ChapterParagraph;
        final end = spokenStart + shown.text.length;
        if (!found && absolute <= end) {
          final local = (absolute - spokenStart).clamp(0, shown.text.length);
          sourceOffset =
              sourceStart +
              (display.paragraphMaps[originalIndex]?.toSource(
                    local,
                    bias: TextBoundaryBias.start,
                  ) ??
                  local);
          found = true;
        }
        spokenStart = end + 1;
      }
      sourceStart += sourceLength + 1;
    }
    final length = (sourceStart - 1).clamp(0, 0x7fffffff);
    return (
      offset: (found ? sourceOffset : length).clamp(0, length),
      length: length,
    );
  }

  Future<void> _persistProgress() {
    final position = _readingPosition();
    if (position == null || loading || _chapters.isEmpty) return _historyWrites;
    final snapshot = <String, dynamic>{
      'id': book.bookId,
      'bookId': book.bookId,
      'kind': 'book',
      'title': book.title,
      'cover': book.coverUrl,
      'chapterId': chapter.itemId,
      'episode': index,
      'chapterCount': _chapters.length,
      if (_logical != null) ..._outline!.history(_logical!),
      'positionVersion': 2,
      'textOffset': position.offset,
      'sourceTextLength': position.length,
      'position': 0.0,
      'maxScroll': 0.0,
      'progress': _logical != null
          ? _outline!.progress(
              _logical!,
              chapter.itemId,
              position.offset,
              position.length,
            )
          : (index +
                    (position.length > 0
                        ? position.offset / position.length
                        : 0)) /
                _chapters.length,
      'time': DateTime.now().millisecondsSinceEpoch,
    };
    final operation = _historyWrites.then((_) async {
      final previous = await _history.load(book.bookId);
      // A paragraph timestamp from the visual reader belongs to its old
      // anchor, not necessarily to the sentence currently being spoken.
      final entry = {if (previous?['kind'] == 'book') ...previous!, ...snapshot}
        ..remove('readingStartMs');
      if (!snapshot.containsKey('epubEpisode')) {
        entry
          ..remove('epubEpisode')
          ..remove('epubChapterCount');
      }
      await _history.save(entry, createHistory: true);
    });
    _historyWrites = operation.catchError((Object _) {});
    return _historyWrites;
  }

  ({int start, int end})? _sourceRangeForSpoken(
    ({int start, int end})? spoken,
  ) {
    final display = _displayContent;
    if (spoken == null || display == null || _text.isEmpty) return null;
    final source = display.source;
    final rawTitle = chapter.title;
    final hasTitle = _spokenTitleLength > 0;
    final titleSpokenEnd = !hasTitle
        ? 0
        : (_fullSpeechLength > _spokenTitleLength
              ? _spokenTitleLength + 1
              : _spokenTitleLength);
    int? mappedStart;
    int? mappedEnd;
    if (hasTitle && spoken.end > 0 && spoken.start <= _spokenTitleLength) {
      mappedStart = spoken.start.clamp(0, rawTitle.length);
      if (spoken.end <= _spokenTitleLength) {
        mappedEnd = spoken.end.clamp(0, rawTitle.length);
      } else if (spoken.end <= titleSpokenEnd) {
        mappedEnd = rawTitle.length;
      }
    }
    final body = source.readingBody(rawTitle);
    var sourceStart = rawTitle.isEmpty ? 0 : rawTitle.length + 1;
    var spokenStart = hasTitle ? titleSpokenEnd : 0;
    for (final (index, block) in body.blocks.indexed) {
      sourceStart += body.sourceGapBefore(index);
      final sourceLength = block.readerText.length;
      if (block is ChapterParagraph) {
        final originalIndex = body.sourceIndex(index);
        if (originalIndex >= display.content.blocks.length) {
          sourceStart += sourceLength + 1;
          continue;
        }
        final shown = display.content.blocks[originalIndex] as ChapterParagraph;
        final end = spokenStart + shown.text.length;
        if (mappedStart == null &&
            spoken.start >= spokenStart &&
            spoken.start <= end) {
          final local = (spoken.start - spokenStart).clamp(
            0,
            shown.text.length,
          );
          mappedStart =
              sourceStart +
              (display.paragraphMaps[originalIndex]?.toSource(
                    local,
                    bias: TextBoundaryBias.start,
                  ) ??
                  local);
        }
        if (mappedEnd == null && spoken.end <= end) {
          final local = (spoken.end - spokenStart).clamp(0, shown.text.length);
          mappedEnd =
              sourceStart +
              (display.paragraphMaps[originalIndex]?.toSource(
                    local,
                    bias: TextBoundaryBias.end,
                  ) ??
                  local);
        }
        spokenStart = end + 1;
      }
      sourceStart += sourceLength + 1;
    }
    if (mappedStart == null || mappedEnd == null || mappedEnd <= mappedStart) {
      return null;
    }
    return (start: mappedStart, end: mappedEnd);
  }

  void _publish({bool notification = true, bool seeked = false}) {
    if (closed) return;
    if (!wantPlay && !loading) _preparedPlayback();
    final spokenRange = sentenceHighlightRange(
      _text,
      offset: _offset,
      pieceStart: _pieceStart,
      pieceEnd: _pieceEnd,
      precise: _rangeCapable || _rangeSeen,
    );
    final absoluteRange = spokenRange == null
        ? null
        : (
            start: spokenRange.start + _spokenBase,
            end: spokenRange.end + _spokenBase,
          );
    ListeningSession.instance.update(
      bookId: book.bookId,
      chapterId: chapter.itemId,
      chapterTitle: chapterTitle,
      position: Duration.zero,
      duration: Duration.zero,
      playing: wantPlay && !loading && error == null,
      seeked: seeked,
      textProgress: progress,
      textReplacementRevision: book.replacementSnapshot.revision,
      sentenceRange: absoluteRange,
      spokenTitleLength: _spokenTitleLength,
      sentenceSourceRange: _sourceRangeForSpoken(absoluteRange),
    );
    if (completed) ListeningSession.instance.markCompleted();
    notifyListeners();
    if (notification) {
      _syncNotification();
    } else if ((isAndroidPlatform || isIOSPlatform) &&
        (_textPercent != _publishedPercent ||
            _remainingBucketSeconds != _publishedBucketSeconds)) {
      // Range callbacks can arrive on every word. Coalesce them and send the
      // latest offset unless a pause, chapter or sentence update gets there first.
      _progressNotification ??= Timer(
        Duration(seconds: _estimatedDurationMs > 0 ? 1 : 5),
        _syncNotification,
      );
    }
  }

  int? get _textPercent => _text.isEmpty
      ? null
      : _offset.clamp(0, _text.length) * 100 ~/ _text.length;

  int get _estimatedPositionMs => (progress * _estimatedDurationMs).round();

  String get _notificationChapter {
    final title = chapterTitle.trim();
    if (title.isEmpty && chapter.hasKnownIndex) return '第${index + 1}章';
    return title;
  }

  int? get _remainingBucketSeconds {
    if (_estimatedDurationMs == 0) return null;
    // Android passes the rate to ListenProgress as a Float. Rounding it the
    // same way matters at exact minute boundaries (e.g. 1.3x).
    _androidRate[0] = _rate;
    final remaining = _estimatedDurationMs - _estimatedPositionMs;
    // Keep the last two label changes in sync with ListenProgress on Android.
    if (remaining <= 0) return 0;
    if (remaining <= 10000 * _androidRate[0]) return 10;
    if (remaining < 60000 * _androidRate[0]) return 59;
    return (remaining / (60000 * _androidRate[0])).ceil() * 60;
  }

  void _syncNotification() {
    _progressNotification?.cancel();
    _progressNotification = null;
    _publishedPercent = _textPercent;
    _publishedBucketSeconds = _remainingBucketSeconds;
    final token = _generation;
    _notificationQueue = _notificationQueue
        .then((_) async {
          if (closed || token != _generation) return;
          if (_preparationAborted) {
            await NativePlayer.stopListenForeground(owner: _mediaOwner);
            return;
          }
          if (!isLinuxDesktop &&
              !AudioPreferences.instance.backgroundPlayback.value &&
              (!isIOSPlatform || !_appActive)) {
            await NativePlayer.stopListenForeground(owner: _mediaOwner);
          } else {
            await NativePlayer.startListenForeground(
              owner: _mediaOwner,
              requireReady: isAndroidPlatform && wantPlay,
              linuxTts: !_currentUsesFile,
              linuxPlayerId: _httpPlayer?.playerId,
              linuxVolumeFallback: DesktopListeningVolume.level.value,
              minimumRate: 0.25,
              maximumRate: 4,
              title: book.title,
              episode: isAndroidPlatform
                  ? _notificationChapter
                  : '系统朗读 · $chapterTitle',
              positionMs: _estimatedPositionMs,
              seekEnabled: isIOSPlatform
                  ? !loading && _canSeekSpeech
                  : !isAndroidPlatform || isHttpTts || _canSeekSpeech,
              durationMs: _estimatedDurationMs,
              speed: _estimatedDurationMs > 0 ? _rate : 1.0,
              chapterId: speechId,
              textProgressPercent: _textPercent,
              coverUrl: book.coverUrl,
              isBookCover: true,
              playing: wantPlay && !loading && error == null,
              playWhenReady: wantPlay && error == null && !completed,
              hasPrev: directoryIndex > 0,
              hasNext: directoryIndex + 1 < directory.length,
            );
          }
        })
        .catchError((Object failure) {
          if (!closed && token == _generation && wantPlay) {
            _preparationFailed(failure);
          }
        });
  }

  void _httpRuleChanged() {
    // The session owns a snapshot. Never send the next paragraph after the
    // user deletes, replaces or deselects the service that was authorized.
    final current = LegadoHttpTtsStore.instance;
    if (_httpPrewarmSources.any(
      (id) => !identical(
        _httpSourceSnapshots.where((source) => source.id == id).firstOrNull,
        current.rules.where((source) => source.id == id).firstOrNull,
      ),
    )) {
      _cancelHttpPrewarm();
    }
    final used = <String>{if (httpRule != null) httpRule!.id};
    for (final voice in _roles?.voices.values ?? <String>[]) {
      try {
        used.add(HttpTtsVoiceBinding.decode(voice).sourceId);
      } catch (_) {}
    }
    final unchanged = used.every(
      (id) => identical(
        _httpSourceSnapshots.where((source) => source.id == id).firstOrNull,
        current.rules.where((source) => source.id == id).firstOrNull,
      ),
    );
    if (closed ||
        (unchanged &&
            (!isHttpTts || identical(httpRule, current.selectedRule)))) {
      return;
    }
    unawaited(close());
    onStop();
  }

  void _replacementChanged() {
    if (closed ||
        book.replacementStore.snapshot.revision ==
            book.replacementSnapshot.revision) {
      return;
    }
    // The owner also closes this session; close() is idempotent.
    unawaited(close());
    onStop();
  }

  void _preferencesChanged() {
    if (closed) return;
    if (!_allowed) {
      unawaited(pause());
    } else {
      _publish();
    }
  }

  void _systemSessionChanged() {
    if (DesktopSystemSession.instance.suspended) {
      _ready = false;
      _nativeReady = false;
    }
    didChangeAppLifecycleState(DesktopSystemSession.instance.lifecycle);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _appActive = playbackAppIsActive(state);
    if (!_appActive) unawaited(stopRoleSample());
    if (isLinuxDesktop && state == AppLifecycleState.detached) {
      _visibilityResumeGeneration = null;
      unawaited(close());
      return;
    }
    if (isLinuxDesktop) {
      if (!_allowed && wantPlay) {
        _visibilityPause = _pauseForInterruption();
        _visibilityResumeGeneration = _generation;
      } else if (_allowed && _visibilityResumeGeneration != null) {
        unawaited(_resumeAfterVisibility());
      }
      return;
    }
    if (!_allowed) {
      // 切后台不是用户想停朗读（电话期间几乎必然走这一条）：按系统打断
      // 处理，等回到前台时若有欠下的 focus_resume 就补上续播。
      unawaited(_pauseForInterruption());
    } else if (_pendingFocusResume) {
      _focusGained();
    }
  }

  Future<void> _resumeAfterVisibility() async {
    final generation = _visibilityResumeGeneration;
    await _visibilityPause;
    if (closed ||
        !_allowed ||
        !NativePlayer.ownsRemoteOwner(_mediaOwner) ||
        generation == null ||
        generation != _generation ||
        _visibilityResumeGeneration != generation) {
      return;
    }
    _visibilityResumeGeneration = null;
    await resume();
  }

  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    _preparedPlayback();
    // Retire queued updates before waiting for any native teardown.
    _notificationQueue = Future<void>.value();
    unawaited(NativePlayer.stopListenForeground(owner: _mediaOwner));
    _syncMix(playing: false);
    final saved = _persistProgress();
    _unsubscribeOrder?.call();
    _unsubscribeOrder = null;
    _historyTimer?.cancel();
    _cancelSleepTimers();
    _sleepDeadline = null;
    _sleepChoice = const SleepTimerChoice.off();
    closed = true;
    LegadoHttpTtsStore.instance.removeListener(_httpRuleChanged);
    _progressNotification?.cancel();
    _replacementCancellation?.cancel();
    book.replacementStore.changes.removeListener(_replacementChanged);
    BookCoverPreferences.instance.removeListener(_syncNotification);
    ++_generation;
    _loadRequest?.cancel();
    _resetQueue(_offset);
    wantPlay = false;
    DesktopSystemSession.instance.removeListener(_systemSessionChanged);
    WidgetsBinding.instance.removeObserver(this);
    AudioPreferences.instance.backgroundPlayback.removeListener(
      _preferencesChanged,
    );
    NativePlayer.clearRemoteCommandHandler(owner: _mediaOwner);
    if (_androidSessionFocus) {
      await NativePlayer.releaseNarrationFocus(_mediaOwner);
    }
    ListeningSession.instance.clear();
    notifyListeners();
    // Do not await the EventChannel cancel: awaiting a platform-stream
    // subscription cancel stalls every later await in this zone (widget
    // tests hang in shutdown below), so fire it and forget it. Late events
    // are already ignored because `closed` is set above.
    unawaited(_subscription?.cancel());
    _subscription = null;
    if (_usesAudioFiles) {
      _cancelHttpPrefetch();
      _httpRequest?.cancel();
      _httpRequest = null;
      await _disposeHttpPlayer();
    }
    try {
      await _engineCall<void>(() => SystemTts.shutdown());
    } catch (_) {}
    await saved;
    await _notificationQueue;
    await NativePlayer.stopListenForeground(owner: _mediaOwner);
    dispose();
  }
}
