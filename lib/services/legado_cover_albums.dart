import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'shelf_cover_store.dart';

/// An album owns its normalized local images independently of shelf covers,
/// theme presets and history. Selection copies the bytes into the editor.
class LegadoCoverAlbums {
  LegadoCoverAlbums({Future<Directory> Function()? supportDirectory})
    : _supportDirectory = supportDirectory ?? getApplicationSupportDirectory;

  static final instance = LegadoCoverAlbums();
  static const _key = 'legado_cover_albums_v1';
  static final _imageName = RegExp(r'^[0-9a-f]{64}\.(jpg|png)$');
  final Future<Directory> Function() _supportDirectory;
  Future<void> _writes = Future.value();
  late Directory _directory;
  Map<String, List<String>> _albums = const {};
  Map<String, List<String>> get albums => _albums;

  Future<void> load() async {
    await _writes;
    final support = await _supportDirectory();
    _directory = Directory(path.join(support.path, 'legado_cover_albums'));
    final data = (await SharedPreferences.getInstance()).getString(_key);
    final raw = data == null ? const {} : jsonDecode(data);
    if (raw is! Map) throw const FormatException('封面相册索引无效');
    _albums = Map.unmodifiable({
      for (final entry in raw.entries)
        if (entry.value is List)
          entry.key.toString(): List<String>.unmodifiable(
            (entry.value as List).whereType<String>().where(
              _imageName.hasMatch,
            ),
          ),
    });
  }

  File file(String name) {
    if (!_imageName.hasMatch(name)) throw const FormatException('封面图片名称无效');
    return File(path.join(_directory.path, name));
  }

  Future<ShelfCoverDraft> select(String album, String name) async {
    if (albums[album]?.contains(name) != true) {
      throw const FormatException('图片已移除');
    }
    final image = file(name);
    if (await image.length() > ShelfCoverStore.maxCoverBytes) {
      throw const FormatException('封面图片过大');
    }
    final bytes = await image.readAsBytes();
    final extension = name.split('.').last;
    if ('${sha256.convert(bytes)}.$extension' != name) {
      throw const FormatException('封面图片已损坏');
    }
    return ShelfCoverDraft.image(bytes, extension);
  }

  Future<void> saveAlbum(String value, {String? previous}) => _update((next) {
    final name = value.trim();
    if (name.isEmpty || name.length > 48) {
      throw const FormatException('相册名称需为 1 至 48 个字符');
    }
    if (name != previous && next.containsKey(name)) {
      throw const FormatException('已有同名相册');
    }
    next[name] = previous == null
        ? const []
        : next.remove(previous) ?? (throw const FormatException('相册已移除'));
  });

  Future<void> remove(String album, {String? image}) => _update((next) {
    if (image == null) {
      next.remove(album);
    } else if (next.containsKey(album)) {
      next[album] = List.unmodifiable(
        next[album]!.where((value) => value != image),
      );
    }
  });

  Future<void> add(
    String album,
    ({Uint8List bytes, String extension}) picked,
  ) => _update((next) {
    final files = next[album];
    if (files == null) throw const FormatException('相册已移除');
    if (!const {'jpg', 'png'}.contains(picked.extension) ||
        picked.bytes.isEmpty ||
        picked.bytes.length > ShelfCoverStore.maxCoverBytes) {
      throw const FormatException('封面图片无效或超过 10 MB');
    }
    final name = '${sha256.convert(picked.bytes)}.${picked.extension}';
    if (files.contains(name)) throw const FormatException('此相册已包含该图片');
    next[album] = List.unmodifiable([...files, name]);
  }, image: picked.bytes);

  Future<void> _update(
    void Function(Map<String, List<String>>) change, {
    Uint8List? image,
  }) {
    final write = _writes.then((_) async {
      final previous = albums.values.expand((values) => values).toSet();
      final next = {...albums};
      change(next);
      final current = next.values.expand((values) => values).toSet();
      final prefs = await SharedPreferences.getInstance();
      File? created;
      try {
        if (image != null && current.length > previous.length) {
          await _directory.create(recursive: true);
          created = file(current.difference(previous).single);
          await created.writeAsBytes(image, flush: true);
        }
        if (!await prefs.setString(_key, jsonEncode(next))) {
          throw StateError('相册保存失败');
        }
      } catch (_) {
        if (created != null && await created.exists()) await created.delete();
        await prefs.reload();
        rethrow;
      }
      _albums = Map.unmodifiable(next);
      for (final name in previous.difference(current)) {
        final imageFile = file(name);
        if (await imageFile.exists()) await imageFile.delete();
      }
    });
    _writes = write.catchError((Object _) {});
    return write;
  }
}
