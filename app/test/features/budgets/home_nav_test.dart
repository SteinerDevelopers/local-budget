// Steiner Budget — local-first budgeting, https://steinerdevelopers.dev
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU Affero General Public License as published
// by the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the
// GNU Affero General Public License for more details.
//
// You should have received a copy of the GNU Affero General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.

// Owner IA pass, 2026-11-05: Receipts / Bills / Budgets / Goals switch from
// a bottom bar on the home screen. These tests pin the contract the sheet
// tests can't see: the nav drives the embedded panel, the add bar belongs
// to Receipts only (it wears the same PanelAddBar the Bills panel uses),
// and the Expenses stat is a panel switch now.
import 'dart:ffi' show DynamicLibrary;

import 'package:core/core.dart' show Currency;
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/design/theme.dart';
import 'package:local_budget/features/budgets/home_panel.dart';
import 'package:local_budget/features/ledger/ledger_screen.dart'
    show LedgerScreen, monthIndexOf, monthTitle;
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final now = DateTime.now();
  final thisMonth = monthIndexOf(now);

  ({AppDatabase db, LedgerRepository repo}) freshRepo() {
    final db = AppDatabase.inMemory();
    return (db: db, repo: LedgerRepository(db));
  }

  /// Drift hands results back on the real event loop (same ceiling as
  /// reports_b4_test); one pump would leave the balance strip on its
  /// placeholder summary.
  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
  }

  Future<void> openHome(WidgetTester tester, LedgerRepository repo) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: LedgerScreen(repository: repo),
      ),
    );
    await settle(tester);
  }

  testWidgets('the bottom nav carries the four destinations, in order', (
    tester,
  ) async {
    final (:db, :repo) = freshRepo();
    await openHome(tester, repo);
    // The owner set the order 2026-11-05: Receipts · Bills · Budgets ·
    // Goals. Left-to-right geometry pins it — a rename can't sneak past.
    final byX =
        ['Receipts', 'Bills', 'Budgets', 'Goals']
            .map((label) => (label, tester.getCenter(find.text(label)).dx))
            .toList()
          ..sort((a, b) => a.$2.compareTo(b.$2));
    expect(byX.map((e) => e.$1), ['Receipts', 'Bills', 'Budgets', 'Goals']);
    // Receipts is the ledger, and it adds through the shared bar. Without
    // capture services the scanner half is *hidden*, never a dead end.
    expect(find.byKey(const ValueKey('expense-add')), findsOneWidget);
    expect(find.byKey(const ValueKey('receipt-add-document')), findsNothing);
    await db.close();
  });

  testWidgets('nav switches panels; the add bar stays on Receipts', (
    tester,
  ) async {
    final (:db, :repo) = freshRepo();
    await openHome(tester, repo);

    await tester.tap(find.text('Bills'));
    await settle(tester);
    expect(find.text('No bills yet'), findsOneWidget);
    expect(find.byKey(const Key('home-tab-bills')), findsOneWidget);
    expect(find.byKey(const ValueKey('expense-add')), findsNothing);
    expect(find.byKey(const Key('bill-add-empty')), findsOneWidget);

    await tester.tap(find.text('Goals'));
    await settle(tester);
    expect(find.byKey(const Key('home-tab-goals')), findsOneWidget);
    expect(find.text('No goals yet'), findsOneWidget);

    await tester.tap(find.text('Budgets'));
    await settle(tester);
    expect(find.byKey(const Key('home-budget-prev')), findsOneWidget);
    // The panel’s own month row follows the ledger's month.
    expect(find.text(monthTitle(thisMonth)), findsOneWidget);

    await tester.tap(find.byKey(const Key('home-budget-next')));
    await settle(tester);
    expect(find.text(monthTitle(thisMonth + 1)), findsOneWidget);

    await tester.tap(find.text('Receipts'));
    await settle(tester);
    expect(find.byKey(const ValueKey('expense-add')), findsOneWidget);
    expect(find.byKey(const Key('home-budget-prev')), findsNothing);
    await db.close();
  });

  testWidgets('the Expenses stat switches panels instead of opening a sheet', (
    tester,
  ) async {
    final (:db, :repo) = freshRepo();
    await openHome(tester, repo);
    // The strip renders its caps labels (design §2.1).
    await tester.tap(find.text('EXPENSES'));
    await settle(tester);
    expect(find.byKey(const Key('home-budget-prev')), findsOneWidget);
    expect(find.byType(SegmentedButton<int>), findsNothing);
    await db.close();
  });

  // Review 2026-12-12, finding AD: the ledger keeps ONE HomePanel element
  // across Budgets/Bills/Goals (`ValueKey('home-panel')`) and hands the base
  // currency to it as a prop. `didUpdateWidget` compared only the tab and the
  // month, so changing the base currency in Manage — which leaves the panel
  // mounted — re-rendered nothing: the numbers stayed in the old domain until
  // some other event happened to reload them.
  testWidgets('a changed currency prop reloads the panel (AD)', (tester) async {
    final (:db, :repo) = freshRepo();
    final food = await repo.addCategory('Food');
    await repo.setBudget(
      categoryId: food,
      yearMonth: yearMonthOf(now),
      limitMinor: 5000,
      currencyCode: 'USD',
    );

    // The same element on both pumps, the way the ledger builds it — a fresh
    // element would remount and load the new currency by itself.
    Future<void> pumpPanel(Currency currency) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: Scaffold(
            body: HomePanel(
              key: const ValueKey('home-panel'),
              repository: repo,
              tab: 1, // Budgets
              initialMonthIndex: thisMonth,
              currency: currency,
            ),
          ),
        ),
      );
      await settle(tester);
    }

    await pumpPanel(Currency.resolve('USD'));
    expect(find.textContaining(r'$50.00'), findsOneWidget);

    await pumpPanel(Currency.resolve('JPY'));
    expect(find.textContaining(r'$50.00'), findsNothing);
    expect(find.textContaining('¥'), findsWidgets);
    await db.close();
  });
}
