import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../services/legado_login.dart';
import '../services/legado_webview_client.dart';

class LegadoLoginPage extends StatefulWidget {
  const LegadoLoginPage({super.key, required this.source});
  final LegadoBookSource source;

  @override
  State<LegadoLoginPage> createState() => _LegadoLoginPageState();
}

class _LegadoLoginPageState extends State<LegadoLoginPage> {
  late final _login = LegadoLogin(widget.source);
  List<LegadoLoginField>? _fields;
  Map<String, String> _values = {};
  String? _status;
  bool _busy = false;
  bool _remember = false;

  @override
  void initState() {
    super.initState();
    if (!_login.dynamicForm) _load();
  }

  @override
  void dispose() {
    _login.close();
    _values.clear();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      final form = await _login.load();
      if (!mounted) return;
      _fields = form.fields;
      _values = form.values;
      _remember = _login.remembered;
    } on FormatException catch (error) {
      _status = switch (error.message) {
        '登录网页与书源不同站，无法保存登录状态' || '请先在书源设置中启用独立 Cookie' => error.message,
        _ => '书源登录表单或页面地址无效',
      };
    } catch (_) {
      _status = '无法载入登录设置，请检查书源规则和本机安全存储。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit([String? action]) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = null;
    });
    try {
      await _login.submit(_values, remember: _remember, action: action);
      if (!mounted) return;
      if (action == null) {
        Navigator.pop(context, true);
      } else {
        _status = '操作已提交';
      }
    } on LegadoWebViewUnavailableException catch (e) {
      _status = e.cancelled ? '已取消网页登录' : '当前环境无法打开登录页，请在移动端重试。';
    } catch (_) {
      // Source exceptions and response text may contain form data.
      _status = '未完成登录，请核对输入、登录规则和独立 Cookie 设置。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(LegadoLoginField field) {
    final name = field.name;
    final value = _values[name] ?? '';
    if (field.button) {
      return OutlinedButton(
        onPressed: _busy ? null : () => _submit(field.action),
        child: Text(name),
      );
    }
    if (field.type == 'toggle') {
      return SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(name),
        value: value == field.on,
        onChanged: _busy
            ? null
            : (flag) =>
                  setState(() => _values[name] = flag ? field.on : field.off),
      );
    }
    if (field.type == 'select' && field.options.isNotEmpty) {
      return DropdownButtonFormField<String>(
        initialValue: field.options.contains(value) ? value : null,
        isExpanded: true,
        decoration: InputDecoration(labelText: name),
        items: [
          for (final option in field.options)
            DropdownMenuItem(
              value: option,
              child: Text(option, overflow: TextOverflow.ellipsis),
            ),
        ],
        onChanged: _busy ? null : (v) => _values[name] = v ?? '',
      );
    }
    final password = field.type == 'password';
    return TextFormField(
      initialValue: value,
      decoration: InputDecoration(labelText: name),
      obscureText: password,
      autocorrect: false,
      enableSuggestions: !password,
      enabled: !_busy,
      onChanged: (v) => _values[name] = v,
    );
  }

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final host = Uri.tryParse(source.bookSourceUrl)?.authority ?? '';
    final hasFields = source.loginUi.isNotEmpty;
    return PopScope(
      canPop: !_busy || _fields == null,
      child: Scaffold(
        appBar: AppBar(title: const Text('书源登录')),
        body: SafeArea(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Text(
                source.bookSourceName,
                style: Theme.of(context).textTheme.titleLarge,
              ),
              Text(host),
              const SizedBox(height: 16),
              Text(
                hasFields
                    ? '该书源的脚本可读取你填写的资料。请确认来源可信，避免使用其他网站的密码。'
                    : '登录状态仅供当前书源使用。请在网页中核对站点地址。',
              ),
              if (_fields != null &&
                  !_login.scripted &&
                  source.loginUrl.isNotEmpty)
                Text('登录站点  ${_login.webPage?.authority ?? host}'),
              if (_fields != null) ...[
                for (final field in _fields!)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: _field(field),
                  ),
                if (_values.isNotEmpty)
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('在本机安全存储中记住表单'),
                    subtitle: const Text('不勾选时，退出应用后需重新填写。可从书源菜单清除登录态。'),
                    value: _remember,
                    onChanged: _busy
                        ? null
                        : (v) => setState(() => _remember = v ?? false),
                  ),
              ],
              if (_status != null) Text(_status!, semanticsLabel: _status),
              const SizedBox(height: 20),
              if (_busy)
                const LinearProgressIndicator()
              else if (_fields == null)
                FilledButton(
                  onPressed: _load,
                  child: Text(_login.dynamicForm ? '运行书源脚本并加载表单' : '重试'),
                )
              else
                FilledButton(
                  onPressed: () => _submit(),
                  child: Text(hasFields || _login.scripted ? '提交登录' : '打开登录网页'),
                ),
              TextButton(
                onPressed: _busy ? null : () => Navigator.pop(context),
                child: const Text('取消'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
