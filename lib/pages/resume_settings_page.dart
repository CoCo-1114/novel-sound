import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../models/media_item.dart';
import '../services/resume_settings.dart';
import '../services/shell_layout.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_reading_row.dart';
import '../widgets/home/resume_card.dart';
import '../widgets/settings/settings_presentation.dart';
import '../widgets/settings/settings_widgets.dart';

/// Preferences and a local, interactive preview of the home resume card.
class ResumeSettingsPage extends StatefulWidget {
  const ResumeSettingsPage({super.key});

  @override
  State<ResumeSettingsPage> createState() => _ResumeSettingsPageState();
}

class _ResumeSettingsPageState extends State<ResumeSettingsPage> {
  final _store = ResumeSettings.instance;
  final _layout = ShellLayoutStore.instance;
  late final _sample = ReadingNow(
    item: MediaItem(
      id: 'resume-preview',
      title: '山间来信',
      author: '林间客',
      cover: '',
      badge: '',
      ep: '100章',
      kind: 'book',
    ),
    verb: '继续阅读',
    detail: '读到 第十二章 · 风起时',
    progress: .36,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_run(_store.load));
  }

  Future<void> _run(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('设置未能保存，请重试')));
      }
    }
  }

  void _save(ResumeOptions value) =>
      unawaited(_run(() => _store.update(value)));

  void _select(ResumeStyle style) =>
      unawaited(_run(() => _store.select(style)));

  Future<void> _duration() async {
    final seconds = await showModalBottomSheet<int>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(title: Text('自动收起时间')),
              for (final seconds in [3, 5, 8, 10, 0])
                ListTile(
                  key: ValueKey('resume-seconds-$seconds'),
                  title: Text(seconds == 0 ? '永不' : '$seconds 秒'),
                  trailing: _store.value.seconds == seconds
                      ? const Icon(Icons.check_rounded)
                      : null,
                  onTap: () => Navigator.pop(context, seconds),
                ),
            ],
          ),
        ),
      ),
    );
    if (seconds != null && mounted) {
      _save(_store.value.copyWith(seconds: seconds));
    }
  }

  Widget _toggle(
    String title,
    String subtitle,
    bool value,
    ValueChanged<bool> onChanged,
  ) => SettingsRow(
    title: title,
    subtitle: subtitle,
    trailing: SettingsSwitch(
      semanticLabel: title,
      value: value,
      onChanged: onChanged,
    ),
    onTap: () => onChanged(!value),
  );

  @override
  Widget build(BuildContext context) => SettingsSurfaceTheme(
    child: Builder(
      builder: (context) => ListenableBuilder(
        listenable: Listenable.merge([_store, _layout]),
        builder: (context, _) {
          final options = _store.value;
          final selectedStyle = _layout.value.continueReading
              ? options.style
              : ResumeStyle.off;
          final palette = HomePalette.of(context);
          return SettingsPresentation(
            child: SettingsScaffold(
              title: '续读卡片',
              body: ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: [
                  Text('实时预览', style: TextStyle(color: palette.muted)),
                  const SizedBox(height: 10),
                  Container(
                    key: const ValueKey('resume-preview'),
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    decoration: BoxDecoration(
                      color: palette.canvas,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: palette.line),
                    ),
                    child: selectedStyle == ResumeStyle.off
                        ? const Padding(
                            padding: EdgeInsets.all(20),
                            child: Center(child: Text('已关闭续读卡片')),
                          )
                        : IgnorePointer(
                            child: selectedStyle == ResumeStyle.banner
                                ? HomeContinueRow(
                                    now: _sample,
                                    onOpen: () {},
                                    onDismiss: () {},
                                  )
                                : Align(
                                    alignment:
                                        selectedStyle == ResumeStyle.bookmark
                                        ? Alignment.centerRight
                                        : Alignment.center,
                                    child: ResumeCard(
                                      now: _sample,
                                      style: selectedStyle,
                                      onOpen: () {},
                                      onDismiss: () {},
                                    ),
                                  ),
                          ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    selectedStyle == ResumeStyle.bookmark
                        ? '书签可拖动，点击续读，长按关闭。'
                        : '预览使用示例书籍，不会打开或修改阅读记录。',
                    style: TextStyle(color: palette.muted, fontSize: 12),
                  ),
                  const SizedBox(height: 16),
                  SettingsGroupCard(
                    children: [
                      for (final style in ResumeStyle.values)
                        SettingsRow(
                          key: ValueKey('resume-style-${style.name}'),
                          title: style.label,
                          trailing: Icon(
                            selectedStyle == style
                                ? Icons.check_circle_rounded
                                : Icons.circle_outlined,
                            color: selectedStyle == style
                                ? palette.accentText
                                : palette.muted,
                          ),
                          onTap: () => _select(style),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  if (selectedStyle != ResumeStyle.off &&
                      selectedStyle != ResumeStyle.banner)
                    SettingsGroupCard(
                      children: [
                        if (selectedStyle != ResumeStyle.bookmark) ...[
                          SettingsRow(
                            title: '自动收起时间',
                            value: options.seconds == 0
                                ? '永不'
                                : '${options.seconds} 秒',
                            onTap: _duration,
                          ),
                          _toggle(
                            '收起后保留书签',
                            '自动收起后保留一个迷你阅读入口',
                            options.keepBookmark,
                            (value) =>
                                _save(options.copyWith(keepBookmark: value)),
                          ),
                          _toggle(
                            '滚动时隐藏',
                            '浏览首页内容时收起卡片',
                            options.hideOnScroll,
                            (value) =>
                                _save(options.copyWith(hideOnScroll: value)),
                          ),
                          _toggle(
                            '滑动关闭',
                            '向下滑动卡片即可关闭，长按也可关闭',
                            options.swipeToDismiss,
                            (value) =>
                                _save(options.copyWith(swipeToDismiss: value)),
                          ),
                        ],
                        _toggle(
                          '每次启动仅展示一次',
                          '返回首页时不再重复弹出',
                          options.oncePerLaunch,
                          (value) =>
                              _save(options.copyWith(oncePerLaunch: value)),
                        ),
                      ],
                    ),
                ],
              ),
            ),
          );
        },
      ),
    ),
  );
}
