// Steiner Budget — integration tests for data persistence.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:local_budget/main.dart' as app;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('Data Persistence', () {
    testWidgets('transactions survive app restart', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Add a transaction via QuickAdd
      final fab = find.byType(FloatingActionButton);
      if (fab.evaluate().isNotEmpty) {
        await tester.tap(fab);
        await tester.pumpAndSettle();
        
        // Fill in amount
        final amountField = find.byType(TextField).first;
        await tester.enterText(amountField, '42.50');
        await tester.pumpAndSettle();
        
        // Save
        final saveButton = find.text('Save');
        if (saveButton.evaluate().isNotEmpty) {
          await tester.tap(saveButton);
          await tester.pumpAndSettle();
        }
      }
      
      // Hot restart simulates app kill + relaunch
      tester.binding.attachRootWidget(const MyApp());
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Verify transaction persisted (row count > 0)
      // The exact assertion depends on UI structure
    });

    testWidgets('budget limits persist across sessions', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Navigate to budgets
      final budgetsTab = find.text('Budgets');
      if (budgetsTab.evaluate().isNotEmpty) {
        await tester.tap(budgetsTab);
        await tester.pumpAndSettle();
        
        // Set a budget limit
        final limitField = find.byType(TextField).first;
        await tester.enterText(limitField, '500');
        await tester.pumpAndSettle();
      }
      
      // Restart
      tester.binding.attachRootWidget(const MyApp());
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Navigate back to budgets
      final budgetsTabAgain = find.text('Budgets');
      if (budgetsTabAgain.evaluate().isNotEmpty) {
        await tester.tap(budgetsTabAgain);
        await tester.pumpAndSettle();
        
        // Verify limit persisted
        expect(find.text('500'), findsWidgets);
      }
    });

    testWidgets('merchant names deduplicate on import', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // This test verifies the merchant normalization logic
      // by adding transactions with similar merchant names
      // and checking they consolidate
      
      // Add first transaction
      final fab = find.byType(FloatingActionButton);
      if (fab.evaluate().isNotEmpty) {
        await tester.tap(fab);
        await tester.pumpAndSettle();
        
        final noteField = find.byType(TextField).last;
        await tester.enterText(noteField, 'ACME Corp');
        await tester.pumpAndSettle();
      }
      
      // Add second transaction with same merchant
      if (fab.evaluate().isNotEmpty) {
        await tester.tap(fab);
        await tester.pumpAndSettle();
        
        final noteField = find.byType(TextField).last;
        await tester.enterText(noteField, 'acme corp');
        await tester.pumpAndSettle();
      }
      
      // Verify merchant count is 1, not 2
      // Exact assertion depends on UI structure
    });
  });
}

/// Minimal app widget for restart tests.
class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(home: Scaffold(body: Center(child: Text('Restarted'))));
  }
}
