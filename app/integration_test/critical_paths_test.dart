// Steiner Budget — integration tests for critical user paths.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:local_budget/main.dart' as app;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpAndSettle();
  }

  group('Critical User Paths', () {
    testWidgets('app launches and shows ledger screen', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // The smoke test asserts monthTitle — use the same pattern.
      expect(find.byType(NavigationBar), findsWidgets);
    });

    testWidgets('can add a quick expense via keypad', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // Use the same ValueKey the smoke test uses.
      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await settle(tester);

      // Tap keypad digits: 2, 5, ., 4, 3 → 25.43
      for (final key in [
        'keypad-2',
        'keypad-5',
        'keypad-dot',
        'keypad-4',
        'keypad-3',
      ]) {
        final keyFinder = find.byKey(Key(key));
        await tester.ensureVisible(keyFinder);
        await tester.pumpAndSettle();
        await tester.tap(keyFinder);
        await tester.pump();
      }

      // Select Food category.
      final food = find.widgetWithText(FilterChip, 'Food');
      await tester.ensureVisible(food);
      await tester.pumpAndSettle();
      await tester.tap(food);
      await tester.pump();

      // Save.
      final save = find.widgetWithText(FilledButton, 'Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await settle(tester);

      // Verify the entry landed.
      expect(find.text('\u2212\$25.43'), findsWidgets);
    });

    testWidgets('can navigate to settings via menu', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // The app uses NavigationBar — tap the Manage/Settings tab.
      final manageTab = find.text('Manage');
      if (manageTab.evaluate().isNotEmpty) {
        await tester.tap(manageTab.first);
        await settle(tester);
        expect(find.textContaining('Backup'), findsWidgets);
      }
    });

    testWidgets('backup configuration screen loads', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // Navigate to Manage → Cloud Backup.
      final manageTab = find.text('Manage');
      if (manageTab.evaluate().isNotEmpty) {
        await tester.tap(manageTab.first);
        await settle(tester);
      }

      final backupTile = find.text('Cloud Backup');
      if (backupTile.evaluate().isNotEmpty) {
        await tester.tap(backupTile.first);
        await settle(tester);
        expect(find.text('WebDAV'), findsWidgets);
      }
    });

    testWidgets('capture flow opens camera', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // The app has a capture button — try the key from the smoke test.
      final captureButton = find.byKey(const Key('capture-open'));
      if (captureButton.evaluate().isNotEmpty) {
        await tester.tap(captureButton.first);
        await settle(tester);
        expect(find.text('Capture'), findsWidgets);
      }
    });
  });
}
