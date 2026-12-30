import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import 'home/home_design.dart';
import 'legado_source_manager_ui.dart';

enum LegadoCheckFilter {
  passed('通过'),
  failed('规则失效'),
  network('网络异常'),
  verification('需验证'),
  missed('未命中'),
  skipped('已跳过'),
  running('检测中'),
  pending('待检测');

  const LegadoCheckFilter(this.label);

  final String label;

  String get hint => switch (this) {
    passed => '查看检测通过的书源',
    failed => '查看规则失效的书源，不包括网络异常或搜索未命中',
    network => '查看网络或站点异常的书源，可稍后重试',
    verification => '查看需要登录或验证的书源',
    missed => '查看本次关键词未命中的书源',
    skipped => '查看不支持或已取消的书源',
    running => '查看正在检测的书源',
    pending => '查看尚未开始检测的书源',
  };

  bool matches(LegadoSourceCheckResult? result, bool running) => switch (this) {
    LegadoCheckFilter.running => running,
    LegadoCheckFilter.pending => result == null && !running,
    _ => result != null && _filterForResult(result) == this,
  };
}

LegadoCheckFilter _filterForResult(LegadoSourceCheckResult result) =>
    result.searchMissed
    ? LegadoCheckFilter.missed
    : result.ok
    ? LegadoCheckFilter.passed
    : switch (result.issue) {
        LegadoCheckIssue.rule => LegadoCheckFilter.failed,
        LegadoCheckIssue.network => LegadoCheckFilter.network,
        LegadoCheckIssue.verification => LegadoCheckFilter.verification,
        _ => LegadoCheckFilter.skipped,
      };

/// A compact summary for the manager's existing sliver list and progress bar.
/// The elapsed clock rebuilds independently from source statistics.
class LegadoCheckProgress extends StatelessWidget {
  const LegadoCheckProgress({
    super.key,
    required this.total,
    required this.completed,
    required this.running,
    required this.concurrency,
    required this.paused,
    required this.startedAt,
    required this.results,
    required this.onTogglePause,
    required this.onFilter,
    this.filter,
  });

  final int total;
  final int completed;
  final int running;
  final int concurrency;
  final bool paused;
  final DateTime startedAt;
  final Map<LegadoBookSource, LegadoSourceCheckResult> results;
  final VoidCallback onTogglePause;
  final ValueChanged<LegadoCheckFilter?> onFilter;
  final LegadoCheckFilter? filter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = HomePalette.of(context);
    final tokens = LegadoSourceManagerSurface.tokensOf(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(color: palette.muted);
    final count = math.max(0, total);
    final done = completed.clamp(0, count);
    final active = running.clamp(0, count - done);
    final counts = <LegadoCheckFilter, int>{
      for (final value in LegadoCheckFilter.values) value: 0,
      LegadoCheckFilter.running: active,
      LegadoCheckFilter.pending: count - done - active,
    };
    // One pass per parent update, independent of the number of chip types.
    for (final result in results.values) {
      final kind = _filterForResult(result);
      counts[kind] = counts[kind]! + 1;
    }
    Widget chip(LegadoCheckFilter? value) {
      final selected = filter == value;
      return FilterChip(
        key: ValueKey('legado-check-filter-${value?.name ?? 'all'}'),
        label: Text(
          value == null ? '全部 $count' : '${value.label} ${counts[value]}',
        ),
        tooltip: value?.hint ?? '查看本次范围内的全部书源',
        selected: selected,
        selectedColor: palette.eink
            ? palette.ink
            : palette.accentFill.withValues(alpha: .12),
        backgroundColor: palette.surface,
        checkmarkColor: palette.eink ? palette.surface : palette.accentText,
        labelStyle: TextStyle(
          color: palette.eink && selected ? palette.surface : palette.ink,
        ),
        side: BorderSide(color: palette.line),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(
            tokens.panelRadius.clamp(4.0, 16.0),
          ),
        ),
        materialTapTargetSize: MaterialTapTargetSize.padded,
        onSelected: (selected) => onFilter(selected ? value : null),
      );
    }

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: tokens.pageGutter, vertical: 6),
      child: LegadoSourceManagerSurface(
        child: Padding(
          padding: EdgeInsets.all(tokens.panelPadding),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Semantics(
                    key: const ValueKey('legado-check-run-status'),
                    container: true,
                    liveRegion: true,
                    excludeSemantics: true,
                    label: paused ? '已暂停派发，检测中的任务继续完成' : '正在检测，持续派发新任务',
                    child: Text(
                      paused ? '已暂停派发' : '正在检测',
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: palette.ink,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  Semantics(
                    key: const ValueKey('legado-check-completion'),
                    container: true,
                    label: '书源检测进度',
                    value: '已完成 $done 个，共 $count 个',
                    excludeSemantics: true,
                    child: Text(
                      '已完成 $done/$count',
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: palette.accentText,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text(
                    '检测中 $active · 并发上限 ${math.max(1, concurrency)}',
                    style: secondary,
                  ),
                  _CheckElapsed(startedAt: startedAt, style: secondary),
                ],
              ),
              if (paused) ...[
                const SizedBox(height: 4),
                Text('已暂停新任务，检测中的任务继续完成。', style: secondary),
              ],
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  key: const Key('legado-check-toggle-pause'),
                  style: TextButton.styleFrom(minimumSize: const Size(0, 48)),
                  onPressed: onTogglePause,
                  icon: Icon(
                    paused ? LucideIcons.play : LucideIcons.pause,
                    size: 18,
                  ),
                  label: Text(paused ? '继续检测' : '暂停检测'),
                ),
              ),
              Text('按检测状态筛选', style: secondary),
              Semantics(
                container: true,
                explicitChildNodes: true,
                label: '按检测状态筛选',
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      chip(null),
                      for (final value in const [
                        LegadoCheckFilter.running,
                        LegadoCheckFilter.pending,
                        LegadoCheckFilter.passed,
                        LegadoCheckFilter.failed,
                        LegadoCheckFilter.network,
                        LegadoCheckFilter.verification,
                        LegadoCheckFilter.missed,
                        LegadoCheckFilter.skipped,
                      ]) ...[const SizedBox(width: 6), chip(value)],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CheckElapsed extends StatefulWidget {
  const _CheckElapsed({required this.startedAt, this.style});

  final DateTime startedAt;
  final TextStyle? style;

  @override
  State<_CheckElapsed> createState() => _CheckElapsedState();
}

class _CheckElapsedState extends State<_CheckElapsed> {
  late final Timer _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seconds = math.max(
      0,
      DateTime.now().difference(widget.startedAt).inSeconds,
    );
    final part = (seconds % 60).toString().padLeft(2, '0');
    final elapsed = seconds >= 3600
        ? '${seconds ~/ 3600}小时${(seconds ~/ 60) % 60}分$part秒'
        : seconds >= 60
        ? '${seconds ~/ 60}分$part秒'
        : '$seconds秒';
    return Text('耗时 $elapsed', style: widget.style);
  }
}
