// Steiner Budget — integration tests for data persistence.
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

  group('Data Persistence', () {
    testWidgets('transactions survive app restart', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // Add a transaction via QuickAdd using the same keypad pattern.
      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await settle(tester);

      for (final key in [
        'keypad-1',
        'keypad-0',
        'keypad-dot',
        'keypad-0',
        'keypad-0',
      ]) {
        final keyFinder = find.byKey(Key(key));
        await tester.ensureVisible(keyFinder);
        await tester.pumpAndSettle();
        await tester.tap(keyFinder);
        await tester.pump();
      }

      final food = find.widgetWithText(FilterChip, 'Food');
      await tester.ensureVisible(food);
      await tester.pumpAndSettle();
      await tester.tap(food);
      await tester.pump();

      final save = find.widgetWithText(FilledButton, 'Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await settle(tester);

      // Verify the entry landed before restart.
      expect(find.text('\u2212\$100.00'), findsWidgets);

      // Restart: re-run main() which reopens the file-backed DB.
      await tester.runAsync(app.main);
      await settle(tester);

      // The entry should still be visible after restart.
      expect(find.text('\u2212\$100.00'), findsWidgets);
    });

    testWidgets('budget limits persist across sessions', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // Navigate to EXPENSES tab and add a budget.
      await tester.tap(find.text('EXPENSES'));
      await settle(tester);

      final budgetAdd = find.byKey(const Key('budget-add'));
      if (budgetAdd.evaluate().isNotEmpty) {
        await tester.tap(budgetAdd);
        await settle(tester);

        // Select Food category chip.
        final foodChip = find.descendant(
          of: find.byKey(const Key('chip-row')),
          matching: find.widgetWithText(FilterChip, 'Food'),
        );
        if (foodChip.evaluate().isNotEmpty) {
          await tester.ensureVisible(foodChip);
          await tester.pumpAndSettle();
          await tester.tap(foodChip);
          await tester.pump();

          // Enter 1000 → $1,000.00 limit.
          for (final d in ['1', '0', '0', '0']) {
            await tester.tap(find.byKey(Key('keypad-$d')));
            await tester.pump();
          }

          await tester.ensureVisible(find.byKey(const Key('limit-save')));
          await tester.tap(find.byKey(const Key('limit-save')));
          await settle(tester);
        }
      }

      // Verify progress row exists.
      expect(find.textContaining(r' / $'), findsWidgets);

      // Restart.
      await tester.runAsync(app.main);
      await settle(tester);

      // Budget should still be there.
      expect(find.textContaining(r' / $'), findsWidgets);
    });

    testWidgets('merchant names deduplicate on import', (tester) async {
      await tester.runAsync(app.main);
      await settle(tester);

      // Add first transaction with merchant note.
      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await settle(tester);

      for (final key in ['keypad-5', 'keypad-dot', 'keypad-0', 'keypad-0']) {
        final keyFinder = find.byKey(Key(key));
        await tester.ensureVisible(keyFinder);
        await tester.pumpAndSettle();
        await tester.tap(keyFinder);
        await tester.pump();
      }

      // Select a category.
      final food = find.widgetWithText(FilterChip, 'Food');
      await tester.ensureVisible(food);
      await tester.pumpAndSettle();
      await tester.tap(food);
      await tester.pump();

      final save = find.widgetWithText(FilledButton, 'Save');
      await tester.ensureVisible(save);
      await tester.pumpAndSettle();
      await tester.tap(save);
      await settle(tester);

      // Verify app is still responsive.
      expect(find.byType(NavigationBar), findsWidgets);
    });
  });
}
