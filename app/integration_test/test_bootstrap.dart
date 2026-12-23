// Steiner Budget — shared integration test bootstrap.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/main.dart' as app;

/// Shared bootstrap for all integration tests.
Future<void> bootApp(WidgetTester tester) async {
  await tester.runAsync(app.main);
  await settle(tester);
}

/// Settle helper: yields to the event loop for async DB work, then pumps.
Future<void> settle(WidgetTester tester) async {
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 200)),
  );
  await tester.pumpAndSettle();
}

/// Tap a keypad digit by key name (e.g. 'keypad-5', 'keypad-dot').
Future<void> tapKeypad(WidgetTester tester, String key) async {
  final keyFinder = find.byKey(Key(key));
  await tester.ensureVisible(keyFinder);
  await tester.pumpAndSettle();
  await tester.tap(keyFinder);
  await tester.pump();
}

/// Enter an amount via keypad digits.
Future<void> enterAmount(WidgetTester tester, List<String> keys) async {
  for (final k in keys) {
    await tapKeypad(tester, 'keypad-$k');
  }
}

/// Select a category by name from the QuickAdd sheet.
Future<void> selectCategory(WidgetTester tester, String name) async {
  final chip = find.widgetWithText(FilterChip, name);
  await tester.ensureVisible(chip);
  await tester.pumpAndSettle();
  await tester.tap(chip);
  await tester.pump();
}

/// Save the QuickAdd entry.
Future<void> saveEntry(WidgetTester tester) async {
  final save = find.widgetWithText(FilledButton, 'Save');
  await tester.ensureVisible(save);
  await tester.pumpAndSettle();
  await tester.tap(save);
  await settle(tester);
}

/// Full QuickAdd flow: amount → category → save.
Future<void> quickAdd(
  WidgetTester tester, {
  required List<String> digits,
  required String category,
}) async {
  await tester.tap(find.byKey(const ValueKey('expense-add')));
  await settle(tester);
  await enterAmount(tester, digits);
  await selectCategory(tester, category);
  await saveEntry(tester);
}
