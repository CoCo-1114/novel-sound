import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../../services/aggregated_novel_search.dart';

Future<void> showNovelSearchProgress(
  BuildContext context, {
  required Map<String, NovelSourceSearchStatus> statuses,
  required ValueListenable<int> revision,
  ValueChanged<NovelSourceSearchStatus>? onRetry,
  bool Function()? canRetry,
}) => showModalBottomSheet<void>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  builder: (_) => FractionallySizedBox(
    heightFactor: .8,
    child: _ProgressSheet(
      statuses: statuses,
      revision: revision,
      onRetry: onRetry,
      canRetry: canRetry,
    ),
  ),
);

class _ProgressSheet extends StatefulWidget {
  const _ProgressSheet({
    required this.statuses,
    required this.revision,
    this.onRetry,
    this.canRetry,
  });
  final Map<String, NovelSourceSearchStatus> statuses;
  final ValueListenable<int> revision;
  final ValueChanged<NovelSourceSearchStatus>? onRetry;
  final bool Function()? canRetry;

  @override
  State<_ProgressSheet> createState() => _ProgressSheetState();
}

class _ProgressSheetState extends State<_ProgressSheet> {
  NovelSourceSearchState? _filter;

  String _label(NovelSourceSearchState state) => switch (state) {
    NovelSourceSearchState.queued => '等待',
    NovelSourceSearchState.searching => '搜索中',
    NovelSourceSearchState.success => '有结果',
    NovelSourceSearchState.empty => '无结果',
    NovelSourceSearchState.failed => '失败',
    NovelSourceSearchState.cancelled => '已停止',
  };

  IconData _icon(NovelSourceSearchState state) => switch (state) {
    NovelSourceSearchState.queued => Icons.schedule,
    NovelSourceSearchState.searching => Icons.manage_search,
    NovelSourceSearchState.success => Icons.check_circle_outline,
    NovelSourceSearchState.empty => Icons.search_off,
    NovelSourceSearchState.failed => Icons.error_outline,
    NovelSourceSearchState.cancelled => Icons.stop_circle_outlined,
  };

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: widget.revision,
    builder: (context, _, _) {
      final all = widget.statuses.values.toList(growable: false);
      final shown = _filter == null
          ? all
          : all
                .where((status) => status.state == _filter)
                .toList(growable: false);
      return Column(
        children: [
          ListTile(
            title: Text('来源状态（${all.length}）'),
            subtitle: const Text('无结果表示请求成功但没有匹配书籍'),
            trailing: IconButton(
              tooltip: '关闭来源状态',
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close),
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                FilterChip(
                  label: Text('全部 ${all.length}'),
                  selected: _filter == null,
                  onSelected: (_) => setState(() => _filter = null),
                ),
                for (final state in NovelSourceSearchState.values) ...[
                  const SizedBox(width: 6),
                  FilterChip(
                    label: Text(
                      '${_label(state)} ${all.where((s) => s.state == state).length}',
                    ),
                    selected: _filter == state,
                    onSelected: (_) => setState(() => _filter = state),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 8),
          const Divider(height: 1),
          Expanded(
            child: shown.isEmpty
                ? const Center(child: Text('没有此状态的来源'))
                : ListView.builder(
                    itemCount: shown.length,
                    itemBuilder: (_, index) {
                      final status = shown[index];
                      return ListTile(
                        leading: Icon(_icon(status.state)),
                        title: Text(status.sourceLabel),
                        trailing:
                            status.state == NovelSourceSearchState.failed &&
                                widget.onRetry != null &&
                                (widget.canRetry?.call() ?? true)
                            ? IconButton(
                                tooltip: '重试${status.sourceLabel}',
                                onPressed: () {
                                  Navigator.pop(context);
                                  widget.onRetry!(status);
                                },
                                icon: const Icon(Icons.refresh),
                              )
                            : null,
                        subtitle: Text(
                          [
                            '${_label(status.state)} · ${status.resultCount} 条 · ${status.elapsed.inMilliseconds}ms',
                            if (status.message case final message?
                                when message.isNotEmpty)
                              message,
                          ].join('\n'),
                        ),
                      );
                    },
                  ),
          ),
        ],
      );
    },
  );
}
