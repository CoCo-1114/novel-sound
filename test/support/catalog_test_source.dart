import 'package:fqapp/services/novel_plugins.dart';

import '../novel_plugins_test.dart' show frame, metadata;

NovelPluginRegistry catalogTestSource({
  String sourceId = 'catalog',
  List<Map<String, String>>? chapters,
}) => NovelPluginRegistry(
  supportsZipPackages: true,
  bridge: (action, arguments, _) async {
    if (action == 'list') {
      return metadata([
        {
          'sourceId': sourceId,
          'name': '测试书源',
          'version': '1.0.0',
          'publisher': 'test-publisher',
          'protocol': 'json-v1',
          'capabilities': {'audioProvider': 1},
        },
      ]);
    }
    final path = arguments['path'] ?? '';
    final detail = RegExp(r'^/v1/books/([^/]+)$').firstMatch(path);
    if (detail != null) {
      final id = detail.group(1)!;
      return frame({'bookId': id, 'title': id});
    }
    if (chapters != null && path.endsWith('/chapters')) {
      return frame({'items': chapters});
    }
    return frame({'error': '测试目录暂不可用'}, status: 502);
  },
);
