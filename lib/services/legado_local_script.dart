import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:js_interpreter/js_interpreter.dart';

import '../models/legado_book_source.dart';
import 'chapter_offline_images.dart';
import 'legado_source_store.dart';

enum LegadoBookEvent {
  startRead,
  saveRead,
  endRead,
  addBookShelf,
  delBookShelf,
  clickCustomButton,
  longClickCustomButton;

  bool get manual => this == clickCustomButton || this == longClickCustomButton;
}

enum LegadoImageStyle { normal, full, single, text }

/// Optional book callbacks run without the network rule engine. Only this
/// edition's display metadata, event and (for images) source bytes are bound.
/// Never include cookies, login data, chapter text, annotations or local paths.
class LegadoLocalScript {
  LegadoLocalScript._(this.bookId, this._source);
  final String bookId;
  final LegadoBookSource _source;

  static LegadoLocalScript? forBook(String? bookId) {
    if (bookId == null || !bookId.startsWith('legado:')) return null;
    final source = LegadoSourceStore.instance.findForBook(bookId);
    if (source == null || !source.enabled || !source.isTextSource) return null;
    return LegadoLocalScript._(bookId, source);
  }

  bool get _current =>
      identical(LegadoSourceStore.instance.findForBook(bookId), _source);

  String _code(Object? value) {
    if (value is! String || value.length > 65536) return '';
    return value
        .trim()
        .replaceFirst(RegExp('^@js:', caseSensitive: false), '')
        .trim();
  }

  String get _callback => _source.extraFields['eventListener'] == true
      ? _code(_source.ruleContent?.extraFields['callBackJs'])
      : '';

  bool get hasButton =>
      _source.extraFields['customButton'] == true && _callback.isNotEmpty;

  LegadoImageStyle get style =>
      switch (_source.ruleContent?.imageStyle.trim().toUpperCase()) {
        'FULL' => LegadoImageStyle.full,
        'SINGLE' => LegadoImageStyle.single,
        'TEXT' => LegadoImageStyle.text,
        _ => LegadoImageStyle.normal,
      };

  static final _saving = <String>{};

  Future<String?> dispatch(
    LegadoBookEvent event, {
    required String title,
    String author = '',
    String? chapterTitle,
    int? chapterIndex,
  }) async {
    final script = _callback;
    if (script.isEmpty || !_current || event.manual && !hasButton) return null;
    final saving = event == LegadoBookEvent.saveRead;
    if (saving && !_saving.add(bookId)) return null;
    try {
      final value = await _run(script, {
        'event': event.name,
        'result': null,
        'book': {
          'name': title,
          'author': author,
          'origin': _source.bookSourceUrl,
        },
        'chapter': chapterTitle == null
            ? null
            : {'title': chapterTitle, 'index': chapterIndex},
      });
      if (!_current) return null;
      if (value is String && value.isNotEmpty) return value;
      return event.manual ? '书源操作已执行' : null;
    } catch (_) {
      return event.manual ? '书源操作失败，仅支持本地回调脚本' : null;
    } finally {
      if (saving) _saving.remove(bookId);
    }
  }

  LegadoImageScript? image(String url, {required bool cover}) {
    final script = _code(
      cover
          ? _source.extraFields['coverDecodeJs']
          : _source.ruleContent?.extraFields['imageDecode'],
    );
    if (script.isEmpty || !_current || url.length > 8192) return null;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !const {'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.port < 1 ||
        uri.port > 65535) {
      return null;
    }
    return LegadoImageScript._(this, url, script, cover);
  }
}

class LegadoImageScript {
  LegadoImageScript._(this._owner, this.url, this._code, this.cover);
  final LegadoLocalScript _owner;
  final String url;
  final String _code;
  final bool cover;

  bool get isCurrent => _owner._current;

  /// The decoded pixels belong to one edition and version of its script.
  /// PosterCache and offline storage retain the original bytes.
  late final String cacheKey =
      'legado-image:${_owner.bookId}:$cover:${sha256.convert(utf8.encode(jsonEncode([url, _code])))}';

  /// Verify the exact same bytes the reader will display. An unavailable
  /// optional transform still allows an ordinary, decodable image.
  Future<Uint8List> displayBytes(Uint8List bytes) async {
    try {
      return await apply(bytes);
    } on FormatException {
      return bytes;
    } on TimeoutException {
      return bytes;
    }
  }

  Future<Uint8List> apply(Uint8List bytes) async {
    if (bytes.isEmpty || bytes.length > ChapterOfflineImages.maxImageBytes) {
      throw const FormatException('书源图片为空或过大');
    }
    if (!_owner._current) return bytes;
    final decoded = await _run(_code, {
      'src': url,
      'book': {'origin': _owner._source.bookSourceUrl},
    }, bytes: bytes);
    if (decoded is! Uint8List ||
        decoded.isEmpty ||
        decoded.length > ChapterOfflineImages.maxImageBytes) {
      throw const FormatException('书源图片脚本需要返回字节数组');
    }
    return _owner._current ? decoded : bytes;
  }
}

typedef _Job = ({
  SendPort reply,
  String code,
  Map<String, Object?> globals,
  Uint8List? bytes,
});

/// A stuck source script must not block scrolling or outlive its time budget.
Future<Object?> _run(
  String code,
  Map<String, Object?> globals, {
  Uint8List? bytes,
}) async {
  final port = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn<_Job>(
      _evaluate,
      (reply: port.sendPort, code: code, globals: globals, bytes: bytes),
      onExit: port.sendPort,
      onError: port.sendPort,
    );
    final response = await port.first.timeout(const Duration(seconds: 3));
    if (response is String || response is Uint8List) return response;
    throw const FormatException('本地书源脚本执行失败');
  } finally {
    worker?.kill(priority: Isolate.immediate);
    port.close();
  }
}

void _evaluate(_Job job) {
  try {
    final js = JSInterpreter();
    job.globals.forEach(js.setGlobal);
    js.eval('''
      var __notice = "";
      var java = {
        toast: function(value) { __notice = String(value); },
        toastLong: function(value) { __notice = String(value); }
      };
    ''');
    final bytes = job.bytes;
    if (bytes != null) {
      js.registerGlobal(
        'result',
        JSInt8Array(
          buffer: JSArrayBuffer.fromData(bytes),
          byteOffset: 0,
          length: bytes.length,
        ),
      );
    }
    final result = js.eval(job.code);
    if (bytes != null) {
      job.reply.send(_imageBytes(result));
      return;
    }
    final toast = js.getGlobal('__notice');
    final message = toast is String && toast.isNotEmpty
        ? toast
        : result.isString
        ? result.primitiveValue as String
        : '';
    job.reply.send(message.substring(0, message.length.clamp(0, 240)));
  } catch (_) {
    // Do not pass JavaScript exceptions, image URLs or scripts to the UI.
    job.reply.send(null);
  }
}

Uint8List? _imageBytes(JSValue result) {
  const max = ChapterOfflineImages.maxImageBytes;
  if (result is JSTypedArray &&
      result.bytesPerElement == 1 &&
      result.length <= max) {
    return result.buffer.data.sublist(
      result.byteOffset,
      result.byteOffset + result.length,
    );
  }
  if (result is! JSArray || result.elements.length > max) return null;
  final bytes = Uint8List(result.elements.length);
  for (var i = 0; i < bytes.length; i++) {
    final element = result.elements[i];
    if (!element.isNumber) return null;
    final value = element.toNumber();
    if (!value.isFinite ||
        value < -128 ||
        value > 255 ||
        value != value.truncate()) {
      return null;
    }
    bytes[i] = value.toInt();
  }
  return bytes;
}
