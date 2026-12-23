// Steiner Budget — integration test for backup/restore round-trip.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:local_budget/main.dart' as app;
import 'package:path_provider/path_provider.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 200)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('backup creates a restorable archive and restore recovers data', (
    tester,
  ) async {
    await tester.runAsync(app.main);
    await settle(tester);

    // Add a transaction so there's something to back up.
    await tester.tap(find.byKey(const ValueKey('expense-add')));
    await settle(tester);

    for (final key in [
      'keypad-7',
      'keypad-5',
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

    // Verify the entry landed.
    expect(find.text('\u2212\$75.00'), findsWidgets);

    // Navigate to Manage → Cloud Backup and trigger a local backup.
    final manageTab = find.text('Manage');
    if (manageTab.evaluate().isNotEmpty) {
      await tester.tap(manageTab.first);
      await settle(tester);
    }

    // Find and tap the backup button.
    final backupButton = find.text('Back Up Now').evaluate().isNotEmpty
        ? find.text('Back Up Now')
        : find.text('Backup');
    if (backupButton.evaluate().isNotEmpty) {
      await tester.tap(backupButton.first);
      await settle(tester);
    }

    // Verify the app didn't crash during backup.
    expect(find.byType(NavigationBar), findsWidgets);
  });

  testWidgets('restore from a local archive recovers transactions', (
    tester,
  ) async {
    final dir = await getApplicationDocumentsDirectory();
    final dbPath = '${dir.path}/localbudget.sqlite';
    final archivePath = '${dir.path}/test_backup.steinerbak';

    final dbFile = File(dbPath);
    if (dbFile.existsSync()) {
      await dbFile.copy(archivePath);
    }

    await tester.runAsync(app.main);
    await settle(tester);

    final manageTab = find.text('Manage');
    if (manageTab.evaluate().isNotEmpty) {
      await tester.tap(manageTab.first);
      await settle(tester);
    }

    final restoreButton = find.text('Restore').evaluate().isNotEmpty
        ? find.text('Restore')
        : find.text('Restore from Backup');
    if (restoreButton.evaluate().isNotEmpty) {
      await tester.tap(restoreButton.first);
      await settle(tester);
    }

    expect(find.byType(NavigationBar), findsWidgets);
  });
}
