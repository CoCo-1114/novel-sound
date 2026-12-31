import 'dart:async';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../services/android_update_check.dart';
import '../../services/android_update_preferences.dart';
import '../../services/android_update_release.dart' show androidReleases;
import '../../services/app_update_models.dart';
import '../android_update_dialog.dart';
import '../android_update_tools.dart';
import '../external_url.dart';
import '../home/home_design.dart';
import 'settings_presentation.dart';
import 'settings_widgets.dart';

enum _ManagementAction { changeChannel, restore, release, allReleases }

/// About owns manual checks. Changing preferences never starts a request.
class AndroidUpdateSettings extends StatefulWidget {
  const AndroidUpdateSettings({super.key, this.check, required this.builder});
  final Widget Function(BuildContext context, Widget group, Widget more)
  builder;
  final AndroidUpdateCheck? check;

  @override
  State<AndroidUpdateSettings> createState() => _AndroidUpdateSettingsState();
}

class _AndroidUpdateSettingsState extends State<AndroidUpdateSettings> {
  late final _check = widget.check ?? AndroidUpdatePool.instance.client();
  late bool _preview = _check.channel == 'preview';
  bool _automatic = true;
  bool _saving = true;
  bool _checking = false;
  bool _managing = false;
  // Defer only the current check while management or its external link
  // takes priority. Changing channels invalidates both the check and offer.
  bool _deferOffer = false;
  int _generation = 0;
  String? _error;
  String? _ignored;
  DateTime? _last;
  bool _direct = false;
  AndroidUpdateResult? _result;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    if (_checking) _check.cancel();
    super.dispose();
  }

  void _read(SharedPreferences prefs) {
    _preview = AndroidUpdatePreferences.selectedPreview(prefs, _check);
    _automatic = prefs.getBool(AndroidUpdatePreferences.startupKey) ?? true;
    final feed = AndroidUpdatePreferences(prefs, _preview);
    _last = feed.lastCheck;
    final ignored = feed.ignored;
    _ignored = ignored == null
        ? null
        : ignored.version == null
        ? '已忽略一个版本'
        : '已忽略 v${ignored.version}';
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await AndroidUpdatePreferences.settle();
      if (mounted) _read(prefs);
    } on Exception {
      _error = '无法读取更新设置，仍可手动检查。';
    }
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _save(Future<bool> Function(SharedPreferences) write) async {
    if (_saving) return;
    setState(() => _saving = true);
    var saved = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      saved = await write(prefs);
      if (mounted && saved) _read(prefs);
    } on Exception {
      saved = false;
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _error = saved ? null : '无法保存更新提醒设置，请重试。';
    });
  }

  void _channel(bool preview) {
    if (_saving) return;
    ++_generation;
    if (_checking) _check.cancel();
    _checking = false;
    _deferOffer = false;
    _result = null;
    unawaited(
      _save(
        (prefs) => AndroidUpdatePreferences.saveBool(
          prefs,
          AndroidUpdatePreferences.previewKey,
          preview,
        ),
      ),
    );
  }

  Future<void> _run({bool direct = false}) async {
    if (_checking || _saving) return;
    if (_deferOffer) return _showOffer();
    final id = ++_generation;
    final preview = _preview;
    setState(() {
      _checking = true;
      _result = null;
    });
    final result = await _check.check(preview, direct: direct);
    if (!mounted || id != _generation) return;
    setState(() {
      _checking = false;
      _result = result;
      _direct = direct;
      if (result.status != UpdateStatus.unsupported) _last = DateTime.now();
    });
    unawaited(AndroidUpdatePreferences.recordManual(preview, result));
    if (result.status != UpdateStatus.available || result.apk == null) {
      _deferOffer = false;
      return;
    }
    if (_managing) _deferOffer = true;
    if (!_deferOffer) await _showOffer();
  }

  Future<void> _showOffer() async {
    final result = _result;
    if (result == null ||
        ModalRoute.of(context)?.isCurrent != true ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    _deferOffer = false;
    final id = _generation;
    await showAndroidUpdate(
      context,
      check: _check,
      offer: (preview: _preview, result: result),
      direct: _direct,
      onRechecked: (updated) {
        if (mounted && id == _generation) {
          setState(() {
            _result = updated;
            _direct = true;
            _last = DateTime.now();
          });
        }
      },
    );
  }

  Widget _toggle(
    IconData icon,
    String title,
    String subtitle,
    bool value,
    ValueChanged<bool> change,
  ) => SettingsRow(
    icon: icon,
    title: title,
    subtitle: subtitle,
    enabled: !_saving,
    showChevron: false,
    trailing: SizedBox(
      width: 52,
      height: 39,
      child: FittedBox(
        child: SettingsSwitch(
          value: value,
          onChanged: _saving ? null : change,
          semanticLabel: title,
        ),
      ),
    ),
    onTap: () => change(!value),
  );

  String? get _lastCheckLabel {
    final last = _last?.toLocal().toString().substring(0, 16);
    return last == null ? null : '上次检查 $last';
  }

  Future<void> _manage() async {
    if (_managing || _saving) return;
    final checkingOnOpen = _checking;
    _managing = true;
    try {
      final action = await _showManagementSheet();
      if (!mounted) return;
      switch (action) {
        case _ManagementAction.changeChannel:
          _channel(!_preview);
          return;
        case _ManagementAction.restore:
          await _save(
            (prefs) => AndroidUpdatePreferences(prefs, _preview).restore(),
          );
        case _ManagementAction.release:
        case _ManagementAction.allReleases:
          // The page owns the fallback SnackBar. Keep any pending download
          // available on the next tap without covering its copy action.
          if (_checking) _deferOffer = true;
          final url = action == _ManagementAction.allReleases
              ? androidReleases
              : _result?.releasePage(_preview) ??
                    AndroidUpdateCheck.releasePage(_preview);
          await launchExternalUrl(context, url);
          return;
        case null:
          break;
      }
    } finally {
      _managing = false;
    }
    if (mounted && checkingOnOpen && _deferOffer) await _showOffer();
  }

  Future<_ManagementAction?> _showManagementSheet() {
    final palette = HomePalette.of(context);
    return showModalBottomSheet<_ManagementAction>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      backgroundColor: palette.useClassicLayout(context) && !palette.dark
          ? palette.surface
          : palette.canvas,
      builder: (sheet) => SettingsPresentation(
        spliced: true,
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '更新管理',
                        style: Theme.of(sheet).textTheme.titleMedium,
                      ),
                    ),
                    CloseButton(onPressed: () => Navigator.pop(sheet)),
                  ],
                ),
                const SizedBox(height: 8),
                SettingsGroupCard(
                  children: [
                    _toggle(
                      LucideIcons.flask_conical,
                      '接收预览版',
                      _preview
                          ? '检查滚动预览版，可能不稳定'
                          : _check.channel == 'preview'
                          ? '只检查后续正式版，不会自动切换或降级。'
                          : '只检查正式版',
                      _preview,
                      (_) =>
                          Navigator.pop(sheet, _ManagementAction.changeChannel),
                    ),
                    if (_ignored != null)
                      SettingsRow(
                        icon: LucideIcons.bell,
                        title: _ignored!,
                        subtitle: '恢复更新提醒',
                        onTap: () =>
                            Navigator.pop(sheet, _ManagementAction.restore),
                      ),
                    SettingsRow(
                      icon: Icons.history_rounded,
                      title: '更新记录',
                      onTap: () async {
                        final open = await showUpdateHistory(sheet);
                        if (open &&
                            sheet.mounted &&
                            ModalRoute.of(sheet)?.isCurrent == true) {
                          Navigator.pop(sheet, _ManagementAction.allReleases);
                        }
                      },
                    ),
                    const UpdateCacheControl(),
                    SettingsRow(
                      icon: Icons.open_in_new_rounded,
                      title: '查看发布页',
                      subtitle: _lastCheckLabel,
                      onTap: () =>
                          Navigator.pop(sheet, _ManagementAction.release),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final busy = _checking || _saving;
    final status = switch ((_checking, result)) {
      (true, _) => '正在检查更新…',
      (_, final result?) => androidUpdateMessage(result),
      _ => _lastCheckLabel,
    };
    final summary =
        result != null &&
            (result.status == UpdateStatus.unverified ||
                result.status == UpdateStatus.rateLimited) &&
            result.target.isNotEmpty
        ? '$status\n待核实版本：${result.target}'
        : status;
    final checkRow = Semantics(
      liveRegion: true,
      child: SettingsRow(
        leading: const SettingsIconBadge(
          Icons.refresh_rounded,
          highlight: true,
        ),
        title: '检查更新',
        subtitle: summary,
        showChevron: false,
        enabled: !busy,
        trailing: _checking
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : null,
        onTap: _run,
      ),
    );
    final group = SettingsGroupCard(
      children: [
        if (result != null &&
            {
              UpdateStatus.unavailable,
              UpdateStatus.unverified,
              UpdateStatus.rateLimited,
            }.contains(result.status))
          Column(
            children: [
              checkRow,
              Wrap(
                alignment: WrapAlignment.center,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (result.status != UpdateStatus.rateLimited)
                    TextButton(
                      onPressed: busy ? null : () => _run(direct: true),
                      child: const Text('直连重新检查'),
                    ),
                  UpdateDiagnostics(
                    result: result,
                    preview: _preview,
                    direct: _direct,
                  ),
                  TextButton(
                    onPressed: busy
                        ? null
                        : () => launchExternalUrl(
                            context,
                            result.releasePage(_preview),
                          ),
                    child: const Text('查看发布页'),
                  ),
                ],
              ),
            ],
          )
        else
          checkRow,
        _toggle(
          Icons.sync_rounded,
          '自动检查更新',
          _preview
              ? '预览版每 6 小时检查一次'
              : _check.channel == 'preview'
              ? '只检查正式版，不会自动切换或降级。'
              : '只查有没有新版本，通常每天一次',
          _automatic,
          (value) => _save(
            (prefs) => AndroidUpdatePreferences.saveBool(
              prefs,
              AndroidUpdatePreferences.startupKey,
              value,
            ),
          ),
        ),
      ],
    );
    return widget.builder(
      context,
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          group,
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
      IconButton(
        tooltip: '更新管理',
        icon: const Icon(Icons.more_vert_rounded),
        onPressed: _saving ? null : _manage,
      ),
    );
  }
}
