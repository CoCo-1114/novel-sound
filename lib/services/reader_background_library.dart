import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;

import 'reader_background_store.dart';
import 'reader_highlight_rules.dart';
import 'reader_preferences.dart';
import 'reader_style_store.dart';

typedef ReaderGalleryImage = ({String path, String name, bool owned});

extension ReaderBackgroundReferences on ReaderPreferences {
  Iterable<String> get backgroundPaths sync* {
    if (useCustomImage && customImagePath.isNotEmpty) yield customImagePath;
    for (final suffix in const ['', 'Night', 'EInk']) {
      if (style.integer('bgType$suffix') == 2) {
        final path = style.text('bgStr$suffix');
        if (path.isNotEmpty) yield path;
      }
    }
  }
}

class ReaderBackgroundLibrary {
  const ReaderBackgroundLibrary();

  Future<List<ReaderGalleryImage>> list(ReaderPreferences current) async {
    final paths = <String>{};
    void collect(ReaderPreferences layout) {
      paths.addAll(layout.backgroundPaths);
      // Old versions kept the last imported picture when switching to paper.
      if (layout.customImagePath.isNotEmpty) paths.add(layout.customImagePath);
    }

    collect(current);
    try {
      for (final layout
          in await ReaderStyleStore.instance.backgroundLayouts()) {
        collect(layout);
      }
    } catch (_) {
      // Keep the gallery readable. Management checks references separately.
    }
    final owned = await ReaderBackgroundStore.instance.backgrounds(paths);
    final result = [
      for (final entry in owned.entries)
        (path: entry.key, name: entry.value, owned: true),
    ];
    for (final path in paths.difference(owned.keys.toSet())) {
      if (p.isAbsolute(path) && await File(path).exists()) {
        result.add((path: path, name: p.basename(path), owned: false));
      }
    }
    return result;
  }

  Future<Set<String>> usage(ReaderPreferences current) async {
    final layouts = [
      current,
      await ReaderPreferences.load(),
      ...await ReaderStyleStore.instance.backgroundLayouts(),
    ];
    final rules = ReaderHighlightRuleStore.instance;
    await rules.load();
    return {
      for (final layout in layouts) ...[
        ...layout.backgroundPaths,
        layout.style.text('headerImage'),
        layout.style.text('footerImage'),
      ],
      for (final rule in rules.rules) rule.config.text('bgImage'),
    }..remove('');
  }

  Future<Set<String>> delete(Set<String> paths, ReaderPreferences current) =>
      ReaderBackgroundStore.instance.deleteBackgrounds(
        paths,
        () => usage(current),
      );

  Future<({String? selected, int failed})> pick() async {
    final files = await openFiles(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: '阅读背景',
          extensions: [
            'jpg',
            'jpeg',
            'png',
            'webp',
            'bmp',
            'gif',
            'heic',
            'avif',
          ],
          mimeTypes: ['image/*'],
          uniformTypeIdentifiers: ['public.image'],
        ),
      ],
    );
    return importFiles(files);
  }

  Future<({String? selected, int failed})> importFiles(
    List<XFile> files,
  ) async {
    String? selected;
    var failed = 0;
    for (final file in files) {
      try {
        final path = await ReaderBackgroundStore.instance.importBackground(
          await file.readAsBytes(),
          file.name,
        );
        selected ??= path;
      } catch (_) {
        failed++;
      }
    }
    return (selected: selected, failed: failed);
  }
}
