import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:fqapp/pages/library_backup_page.dart';

void main() {
  testWidgets(
    'legacy history import entry is replaced by plugin account import',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: LibraryBackupPage()));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('backup-source-account')),
        300,
        scrollable: find.byType(Scrollable).first,
      );

      expect(find.text('从书源账号导入'), findsOneWidget);
      expect(find.text('从番茄账号读取'), findsNothing);
      expect(find.text('从历史文件导入'), findsNothing);
    },
  );
}
