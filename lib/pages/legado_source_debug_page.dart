import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../services/legado_source_probe.dart';
import '../widgets/home/home_design.dart';
import '../widgets/legado_source_manager_ui.dart';

enum _Entry {
  domain('域名', LegadoCheckStep.domain),
  search('搜索', LegadoCheckStep.search),
  explore('发现', LegadoCheckStep.explore),
  info('详情地址', LegadoCheckStep.info),
  toc('目录地址', LegadoCheckStep.toc),
  content('正文地址', LegadoCheckStep.content);

  const _Entry(this.label, this.step);
  final String label;
  final LegadoCheckStep step;
}

class LegadoSourceDebugPage extends StatefulWidget {
  const LegadoSourceDebugPage({
    super.key,
    required this.source,
    this.initialStep,
    this.onEditStep,
  });
  final LegadoBookSource source;
  final LegadoCheckStep? initialStep;
  final ValueChanged<LegadoCheckStep>? onEditStep;

  @override
  State<LegadoSourceDebugPage> createState() => _LegadoSourceDebugPageState();
}

class _LegadoSourceDebugPageState extends State<LegadoSourceDebugPage> {
  late _Entry _entry;
  final _input = TextEditingController();
  final _log = <({String stage, String message, bool ok, int elapsedMs})>[];
  String? _inputError;
  LegadoSourceProbe? _running;
  LegadoSourceCheckResult? _result;
  String _stage = '';
  bool _follow = true;
  bool _failuresOnly = false;

  @override
  void initState() {
    super.initState();
    _select(
      _Entry.values
              .where((entry) => entry.step == widget.initialStep)
              .firstOrNull ??
          (!widget.source.supportsSearch && widget.source.supportsExplore
              ? _Entry.explore
              : _Entry.search),
    );
  }

  void _select(_Entry entry) {
    _entry = entry;
    _input.text = entry == _Entry.search ? widget.source.checkKeyword() : '';
    _clearResult();
  }

  void _clearResult() {
    _inputError = null;
    _stage = '';
    _result = null;
    _failuresOnly = false;
    _log.clear();
  }

  @override
  void dispose() {
    _running?.close();
    _input.dispose();
    super.dispose();
  }

  void _cancel() {
    _running?.close();
  }

  Future<void> _run() async {
    if (_running != null) return;
    final value = _input.text.trim();
    final direct = _entry.step.index >= LegadoCheckStep.info.index;
    if (direct && value.isEmpty) {
      setState(() => _inputError = '请输入${_entry.label}');
      return;
    }
    FocusScope.of(context).unfocus();
    final probe = LegadoSourceProbe();
    final watch = Stopwatch()..start();
    final step = _entry.step;
    final steps = {
      step,
      if (_follow && _entry != _Entry.domain)
        for (final s in LegadoCheckStep.values)
          if (s.index > step.index && s.index >= LegadoCheckStep.info.index) s,
    };
    setState(() {
      _running = probe;
      _clearResult();
    });
    final result = await probe.run(
      widget.source,
      LegadoCheckOptions(
        steps: steps,
        keyword: direct ? '' : value,
        markGroups: false,
      ),
      interactive: true,
      bookUrl: direct && _entry != _Entry.content ? value : '',
      chapterUrl: _entry == _Entry.content ? value : '',
      onStage: (stage) {
        if (!mounted || _running != probe) return;
        setState(() => _stage = stage);
      },
      onLog: (stage, message, ok) {
        if (!mounted || _running != probe) return;
        setState(
          () => _log.add((
            stage: stage,
            elapsedMs: watch.elapsedMilliseconds,
            message: message,
            ok: ok,
          )),
        );
      },
    );
    if (!mounted || _running != probe) return;
    setState(() {
      _running = null;
      _result = result;
      if (_log.isEmpty && result.issue != LegadoCheckIssue.cancelled) {
        _log.add((
          stage: result.stage,
          elapsedMs: result.elapsedMs,
          message: result.message,
          ok: result.ok,
        ));
      }
    });
  }

  LegadoCheckStep _stepForStage(String stage) {
    if (stage.contains('正文')) return LegadoCheckStep.content;
    if (stage.contains('目录')) return LegadoCheckStep.toc;
    if (stage.contains('详情')) return LegadoCheckStep.info;
    if (stage.contains('发现')) return LegadoCheckStep.explore;
    if (stage.contains('域名')) return LegadoCheckStep.domain;
    if (stage.contains('搜索')) return LegadoCheckStep.search;
    return _entry.step;
  }

  void _edit(LegadoCheckStep step) {
    if (_running != null || widget.onEditStep == null) return;
    widget.onEditStep!(step);
    Navigator.of(context).pop();
  }

  String _resultLabel(LegadoSourceCheckResult result) => result.searchMissed
      ? '搜索未命中 · ${result.elapsedMs} ms'
      : result.ok
      ? '通过 ${_log.length} 步 · ${result.elapsedMs} ms'
      : result.failed
      ? '${result.stage}失败 · ${result.elapsedMs} ms'
      : '${result.stage} · ${result.issue?.label ?? "未完成"} · ${result.elapsedMs} ms';

  @override
  Widget build(BuildContext context) {
    final running = _running != null;
    final result = _result;
    final theme = Theme.of(context);
    final palette = HomePalette.of(context);
    final tokens = LegadoSourceManagerSurface.tokensOf(context);
    final monochrome = palette.eink || MediaQuery.highContrastOf(context);
    final errorInk = monochrome ? palette.ink : theme.colorScheme.error;
    final items = _log.where((item) => !_failuresOnly || !item.ok).toList();
    Widget panel(Widget child) => LegadoSourceManagerSurface(
      child: Padding(
        padding: EdgeInsets.all(tokens.panelPadding),
        child: child,
      ),
    );
    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        backgroundColor: palette.canvas,
        surfaceTintColor: Colors.transparent,
        title: const Text('调试书源'),
        actions: [
          if (result != null)
            IconButton(
              tooltip: '清空调试结果',
              icon: const Icon(Icons.clear_all),
              onPressed: () => setState(_clearResult),
            ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            tokens.pageGutter,
            8,
            tokens.pageGutter,
            8 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: FilledButton.icon(
            key: const Key('legado-debug-run'),
            icon: Icon(running ? Icons.stop : Icons.play_arrow),
            label: Text(
              running
                  ? '停止'
                  : result?.canRetry == true
                  ? '重新调试'
                  : '开始调试',
            ),
            onPressed: running ? _cancel : _run,
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        bottom: false,
        child: LegadoSourceManagerBackdrop(
          child: SingleChildScrollView(
            key: const Key('legado-debug-scroll'),
            padding: EdgeInsets.fromLTRB(
              tokens.pageGutter,
              8,
              tokens.pageGutter,
              24,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                panel(
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        widget.source.bookSourceName,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: palette.ink,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '使用当前规则发起真实请求。可从指定步骤开始，沿首本书与首个可读章节检查后续结果。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: palette.muted,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Semantics(
                        header: true,
                        child: Text(
                          '调试起点',
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: palette.ink,
                          ),
                        ),
                      ),
                      const SizedBox(height: 4),
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          for (final entry in _Entry.values)
                            ChoiceChip(
                              key: ValueKey(
                                'legado-debug-entry-${entry.step.name}',
                              ),
                              label: Text(entry.label),
                              selected: _entry == entry,
                              selectedColor: monochrome
                                  ? palette.ink
                                  : palette.soft,
                              checkmarkColor: monochrome
                                  ? palette.canvas
                                  : palette.ink,
                              labelStyle: TextStyle(
                                color: monochrome && _entry == entry
                                    ? palette.canvas
                                    : palette.ink,
                              ),
                              onSelected: running
                                  ? null
                                  : (_) => setState(() => _select(entry)),
                            ),
                        ],
                      ),
                      if (_entry != _Entry.explore && _entry != _Entry.domain)
                        Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: TextField(
                            controller: _input,
                            enabled: !running,
                            onChanged: (_) {
                              if (_result != null || _inputError != null) {
                                setState(_clearResult);
                              }
                            },
                            decoration: InputDecoration(
                              labelText: _entry == _Entry.search
                                  ? '关键词（默认“我的”）'
                                  : _entry.label,
                              helperText:
                                  _entry.step.index >=
                                      LegadoCheckStep.info.index
                                  ? '使用对应步骤可访问的完整地址'
                                  : null,
                              helperMaxLines: 2,
                              errorText: _inputError,
                              errorMaxLines: 2,
                            ),
                            onSubmitted: (_) => _run(),
                          ),
                        ),
                      if (_entry != _Entry.content && _entry != _Entry.domain)
                        LegadoSwitchRow(
                          title: '继续调试到正文',
                          value: _follow,
                          onChanged: running
                              ? null
                              : (value) => setState(() {
                                  _follow = value;
                                  _clearResult();
                                }),
                        ),
                    ],
                  ),
                ),
                if (running) ...[
                  const SizedBox(height: 12),
                  panel(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        LinearProgressIndicator(semanticsLabel: '正在调试$_stage'),
                        const SizedBox(height: 8),
                        Semantics(
                          liveRegion: true,
                          child: Text(
                            '正在调试 · $_stage',
                            style: TextStyle(color: palette.ink),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                if (result != null) ...[
                  const SizedBox(height: 12),
                  panel(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Icon(
                              result.searchMissed
                                  ? Icons.search_off
                                  : result.ok
                                  ? Icons.check_circle_outline
                                  : result.failed
                                  ? Icons.error_outline
                                  : Icons.info_outline,
                              color: result.failed ? errorInk : palette.ink,
                              size: 20,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Semantics(
                                liveRegion: true,
                                child: Text(
                                  _resultLabel(result),
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    color: result.failed
                                        ? errorInk
                                        : palette.ink,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (result.issue == LegadoCheckIssue.cancelled) ...[
                          const SizedBox(height: 8),
                          Text('${result.message}。'),
                        ],
                        if (result.searchMissed) ...[
                          const SizedBox(height: 8),
                          const Text('请换个关键词重试。'),
                        ],
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            if (result.canRetry && _log.any((item) => item.ok))
                              FilterChip(
                                label: const Text('只看失败'),
                                selected: _failuresOnly,
                                selectedColor: monochrome
                                    ? palette.ink
                                    : palette.soft,
                                checkmarkColor: monochrome
                                    ? palette.canvas
                                    : palette.ink,
                                labelStyle: TextStyle(
                                  color: monochrome && _failuresOnly
                                      ? palette.canvas
                                      : palette.ink,
                                ),
                                onSelected: (value) =>
                                    setState(() => _failuresOnly = value),
                              ),
                            if (widget.onEditStep != null)
                              TextButton.icon(
                                key: const Key('legado-debug-edit-result'),
                                icon: const Icon(Icons.edit_outlined, size: 18),
                                onPressed: () =>
                                    _edit(_stepForStage(result.stage)),
                                label: Text(
                                  '编辑${_stepForStage(result.stage).label}规则',
                                ),
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
                if (_log.isNotEmpty && result?.searchMissed != true) ...[
                  const SizedBox(height: 16),
                  Semantics(
                    header: true,
                    child: Text(
                      '运行记录',
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: palette.ink,
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  for (final (index, item) in items.indexed)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: panel(
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(
                                  item.ok
                                      ? Icons.check_circle_outline
                                      : Icons.error_outline,
                                  color: item.ok ? palette.ink : errorInk,
                                  size: 18,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    '${item.ok ? "通过" : "失败"} · ${item.stage} · ${item.elapsedMs} ms',
                                    style: theme.textTheme.titleSmall?.copyWith(
                                      color: item.ok ? palette.ink : errorInk,
                                    ),
                                  ),
                                ),
                                if (widget.onEditStep != null)
                                  IconButton(
                                    key: ValueKey(
                                      'legado-debug-edit-log-$index',
                                    ),
                                    tooltip:
                                        '编辑${_stepForStage(item.stage).label}规则',
                                    onPressed: running
                                        ? null
                                        : () =>
                                              _edit(_stepForStage(item.stage)),
                                    icon: const Icon(
                                      Icons.edit_outlined,
                                      size: 18,
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            SelectableText(
                              item.message,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: palette.ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
