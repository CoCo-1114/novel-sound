import 'package:material_ui/material_ui.dart';

import '../../services/reader_menu_settings.dart';
import '../../services/reader_preferences.dart';
import 'reader_menu_settings_sheet.dart';
import 'settings/reader_settings_widgets.dart';

Future<void> showReaderMoreConfigSheet({
  required BuildContext context,
  required ReaderThemePreset preset,
  required ReaderMenuSettings settings,
  required ValueChanged<ReaderMenuSettings> onChanged,
  required ValueChanged<ReaderBottomTool> onToolSelected,
  required VoidCallback onPageTurning,
  Widget? systemBarSettings,
}) => showReaderMenuSheet(
  context: context,
  preset: preset,
  title: '更多设置',
  builder: (context) => _ReaderMoreConfigEditor(
    preset: preset,
    settings: settings,
    onChanged: onChanged,
    onToolSelected: onToolSelected,
    onPageTurning: onPageTurning,
    systemBarSettings: systemBarSettings,
  ),
);

Future<void> showReaderPageTurningSettingsSheet({
  required BuildContext context,
  required ReaderThemePreset preset,
  required ReaderMenuSettings settings,
  required ValueChanged<ReaderMenuSettings> onChanged,
  required Widget pageSettings,
}) => showReaderMenuSheet(
  context: context,
  preset: preset,
  title: '翻页设置',
  builder: (context) => _ReaderMoreConfigEditor(
    preset: preset,
    settings: settings,
    onChanged: onChanged,
    onToolSelected: (_) {},
    onPageTurning: () {},
    pageSettings: pageSettings,
    pageTurningOnly: true,
  ),
);

class _ReaderMoreConfigEditor extends StatefulWidget {
  const _ReaderMoreConfigEditor({
    required this.preset,
    required this.settings,
    required this.onChanged,
    required this.onToolSelected,
    required this.onPageTurning,
    this.pageTurningOnly = false,
    this.pageSettings,
    this.systemBarSettings,
  });
  final ReaderThemePreset preset;
  final ReaderMenuSettings settings;
  final ValueChanged<ReaderMenuSettings> onChanged;
  final ValueChanged<ReaderBottomTool> onToolSelected;
  final VoidCallback onPageTurning;
  final bool pageTurningOnly;
  final Widget? pageSettings;
  final Widget? systemBarSettings;

  @override
  State<_ReaderMoreConfigEditor> createState() =>
      _ReaderMoreConfigEditorState();
}

class _ReaderMoreConfigEditorState extends State<_ReaderMoreConfigEditor> {
  late ReaderMenuSettings _settings = widget.settings;

  void _commit(ReaderMenuSettings next) {
    setState(() => _settings = next);
    widget.onChanged(next);
  }

  void _update(String key, dynamic value) => _commit(
    _settings.update({
      key: value,
      if (value == true && key == 'readBodyToLh')
        'paddingDisplayCutouts': false,
      if (value == true && key == 'paddingDisplayCutouts')
        'readBodyToLh': false,
    }),
  );

  void _open(ReaderBottomTool tool) {
    Navigator.pop(context);
    widget.onToolSelected(tool);
  }

  Widget _flag(String label, String key) => SwitchListTile(
    contentPadding: ReaderPanelStyle.rowPadding,
    title: Text(label),
    value: _settings.flag(key),
    onChanged: (value) => _update(key, value),
  );

  Widget _choice(String label, String key, Map<String, String> options) =>
      ReaderMenuChoice(
        title: label,
        value: _settings.text(key),
        options: options,
        onChanged: (value) => _update(key, value),
      );

  Widget _number(String label, String key, int max) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: TextFormField(
      initialValue: '${_settings.integer(key)}',
      keyboardType: TextInputType.number,
      decoration: InputDecoration(
        labelText: label,
        helperText: '0 使用系统默认，范围 0–$max 像素',
      ),
      autovalidateMode: AutovalidateMode.onUserInteraction,
      validator: (text) {
        final value = int.tryParse(text ?? '');
        return value == null || value < 0 || value > max
            ? '请输入 0–$max 的整数'
            : null;
      },
      onChanged: (text) {
        final value = int.tryParse(text);
        if (value != null && value >= 0 && value <= max) _update(key, value);
      },
    ),
  );

  Widget _keys(String label, String key) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
    child: TextFormField(
      initialValue: _settings.strings(key).join(', '),
      keyboardType: TextInputType.text,
      decoration: InputDecoration(
        labelText: label,
        helperText: '键码以逗号分隔，留空使用默认按键',
      ),
      autovalidateMode: AutovalidateMode.onUserInteraction,
      validator: (text) =>
          text == null ||
              text.trim().isEmpty ||
              text
                  .split(RegExp(r'[,，\s]+'))
                  .where((value) => value.isNotEmpty)
                  .every((value) => int.tryParse(value) != null)
          ? null
          : '请输入用逗号分隔的数字键码',
      onChanged: (text) {
        final keys = text
            .split(RegExp(r'[,，\s]+'))
            .where((value) => value.isNotEmpty)
            .toSet()
            .toList();
        if (keys.every((value) => int.tryParse(value) != null)) {
          _update(key, keys);
        }
      },
    ),
  );

  List<Widget> _pageSettings() => [
    if (widget.pageSettings != null) widget.pageSettings!,
    const ReaderSettingsSectionHeader(title: '页面布局'),
    _choice('横屏与平板分栏', 'doubleHorizontalPage', const {
      '0': '始终单页',
      '1': '始终双页',
      '2': '横屏双页',
      '3': '平板或横屏双页',
    }),
    const ReaderSettingsSectionHeader(title: '按键翻页'),
    _flag('长按按键连续翻页', 'keyPageOnLongPress'),
    _keys('上一页键码', 'prevKeyCodes'),
    _keys('下一页键码', 'nextKeyCodes'),
    const ReaderSettingsSectionHeader(title: '触摸翻页'),
    _number('滑动触发距离', 'pageTouchSlop', 9999),
    _number('点击触发距离', 'pageTouchClick', 399),
  ];

  // The dedicated row above the shortcuts already opens this tool.
  List<ReaderBottomTool> get _shortcuts => _settings.hiddenShortcuts
      .where((tool) => tool != ReaderBottomTool.pageTurning)
      .toList();

  @override
  Widget build(BuildContext context) => ReaderPanelSections(
    children: widget.pageTurningOnly
        ? _pageSettings()
        : [
            ListTile(
              contentPadding: ReaderPanelStyle.rowPadding,
              title: const Text('底部工具栏'),
              subtitle: Text('已显示 ${_settings.bottomTools.length}/8 个工具'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () async {
                await showReaderMenuSettingsSheet(
                  context: context,
                  preset: widget.preset,
                  settings: _settings,
                  onChanged: _commit,
                );
              },
            ),
            ListTile(
              contentPadding: ReaderPanelStyle.rowPadding,
              title: const Text('翻页与点击区域'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {
                Navigator.pop(context);
                widget.onPageTurning();
              },
            ),
            if (widget.systemBarSettings != null) ...[
              const ReaderSettingsDivider(),
              widget.systemBarSettings!,
            ],
            if (_shortcuts.isNotEmpty) ...[
              const ReaderSettingsSectionHeader(title: '工具快捷方式'),
              for (final tool in _shortcuts)
                ListTile(
                  contentPadding: ReaderPanelStyle.rowPadding,
                  title: Text(tool.label),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => _open(tool),
                ),
            ],
            const ReaderSettingsDivider(),
            const ReaderSettingsSectionHeader(title: '界面'),
            _choice('屏幕方向', 'screenOrientation', const {
              '0': '跟随系统',
              '1': '竖屏',
              '2': '横屏',
              '3': '跟随传感器',
              '4': '反向竖屏',
              '5': '反向横屏',
            }),
            _choice('屏幕常亮', 'keep_light', const {
              '0': '跟随系统',
              '60': '1 分钟',
              '300': '5 分钟',
              '600': '10 分钟',
              '-1': '始终常亮',
            }),
            _choice('阅读主题', 'readThemeMode.v1', const {
              'follow': '跟随系统',
              'day': '日间',
              'night': '夜间',
            }),
            _flag('正文延伸到状态栏', 'readBodyToLh'),
            _flag('避开刘海与挖孔', 'paddingDisplayCutouts'),
            ..._pageSettings(),
            const ReaderSettingsDivider(),
            const ReaderSettingsSectionHeader(title: '所有书籍'),
            _choice('点击图片', 'clickImgWay', const {
              '0': '默认行为',
              '1': '预览图片',
              '2': '兼容旧版',
              '3': '关闭点击',
              '4': '双击生效',
            }),
          ],
  );
}

class ReaderSystemBarSettings extends StatelessWidget {
  const ReaderSystemBarSettings({
    super.key,
    required this.showStatus,
    required this.showNavigation,
    required this.headerReplacesStatus,
    required this.onChanged,
  });

  final bool showStatus;
  final bool showNavigation;
  final bool headerReplacesStatus;
  final void Function({bool? status, bool? navigation}) onChanged;

  @override
  Widget build(BuildContext context) {
    final statusVisible = showStatus && !headerReplacesStatus;
    final immersive = !statusVisible && !showNavigation;
    return Column(
      children: [
        ListTile(
          contentPadding: ReaderPanelStyle.rowPadding,
          title: const Text('沉浸阅读'),
          subtitle: const Text('隐藏系统状态栏和底部导航栏，保留阅读信息'),
          trailing: Icon(immersive ? Icons.check : Icons.fullscreen),
          enabled: !immersive,
          onTap: immersive
              ? null
              : () => onChanged(status: false, navigation: false),
        ),
        SwitchListTile(
          contentPadding: ReaderPanelStyle.rowPadding,
          title: const Text('系统状态栏'),
          subtitle: headerReplacesStatus
              ? const Text('关闭自定义页眉信息后可显示状态栏')
              : null,
          value: statusVisible,
          onChanged: headerReplacesStatus
              ? null
              : (on) => onChanged(status: on),
        ),
        SwitchListTile(
          contentPadding: ReaderPanelStyle.rowPadding,
          title: const Text('底部导航栏'),
          value: showNavigation,
          onChanged: (on) => onChanged(navigation: on),
        ),
      ],
    );
  }
}
