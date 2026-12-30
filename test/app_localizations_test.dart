import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// issue #79：搜索框粘贴时系统文本菜单显示英文。
void main() {
  test('main.dart keeps the Chinese localization wiring (#79)', () {
    // 源码扫描只关心接线是否还在，不关心 dart format 怎么折行：先归一化空白。
    final source = File(
      'lib/main.dart',
    ).readAsStringSync().replaceAll(RegExp(r'\s+'), ' ');
    expect(
      source,
      contains('package:material_ui/material_ui.dart'),
      reason: '缺少 material_ui 导入',
    );
    expect(
      source,
      contains('AppLocalizations.delegate'),
      reason: '缺少 AppLocalizations.delegate',
    );
    expect(
      source,
      contains('...GlobalMaterialLocalizations.delegates'),
      reason: '缺少 GlobalMaterialLocalizations.delegates，Material 文案会回退英文',
    );
    expect(
      source,
      contains('supportedLocales: AppLocalizations.supportedLocales'),
      reason: '缺少 supportedLocales，无法解析中文与英文界面资源',
    );
    expect(
      source,
      contains('locale: AppLocaleService.instance.materialLocale'),
      reason: '缺少 locale 绑定（默认简体中文，并支持切换英语/跟随系统）',
    );
  });
}
