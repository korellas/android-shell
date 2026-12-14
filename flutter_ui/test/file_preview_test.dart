// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0
import 'dart:convert';
import 'dart:typed_data';
import 'package:android_shell_ui/files/file_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:android_shell_ui/l10n/strings.dart';

void main() {
  testWidgets('create empty file once, then save only edits', (t) async {
    final writes = <Uint8List>[];
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        locale: const Locale('ko'),
        home: FilePreview(
          path: '/new',
          newFile: true,
          load: () async => Uint8List(0),
          save: (bytes) async => writes.add(bytes),
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(find.text('저장 안 한 변경'), findsOneWidget);
    await t.tap(find.text('만들기'));
    await t.pumpAndSettle();
    expect(writes.single, isEmpty);
    expect(find.text('만들기'), findsNothing);
    await t.enterText(find.byType(TextField), 'x');
    await t.pumpAndSettle();
    expect(find.text('저장'), findsOneWidget);
    await t.tap(find.text('저장'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '');
    await t.pumpAndSettle();
    await t.tap(find.text('저장'));
    await t.pumpAndSettle();
    expect(writes.last, isEmpty);
    expect(writes, hasLength(3));
  });
  testWidgets(
    'text starts read only, edits preserve BOM and failed save retains edits',
    (tester) async {
      Uint8List? saved;
      var fail = true;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('ko'),
          home: Scaffold(
            body: FilePreview(
              path: '/test.txt',
              load: () async =>
                  Uint8List.fromList([239, 187, 191, ...utf8.encode('hello')]),
              save: (bytes) async {
                if (fail) throw StateError('offline');
                saved = bytes;
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<TextField>(find.byType(TextField)).readOnly, isTrue);
      expect(find.text('저장'), findsNothing);
      await tester.tap(find.text('편집'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '수정');
      await tester.pumpAndSettle();
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(find.textContaining('변경 내용은 유지됩니다.'), findsOneWidget);
      await tester.tap(find.text('자세히'));
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(SelectableText, 'Bad state: offline'),
        findsOneWidget,
      );
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        '수정',
      );
      fail = false;
      await tester.tap(find.text('저장'));
      await tester.pumpAndSettle();
      expect(saved, [239, 187, 191, ...utf8.encode('수정')]);
      expect(find.textContaining('저장했습니다.'), findsOneWidget);
    },
  );
}
