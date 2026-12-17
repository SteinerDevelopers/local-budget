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

// Issue #64 — the delete affordance on the category edit sheet. The repo
// side has its own coverage in packages/data; this file covers the SHEET:
// one pinned clock reaching BOTH previewCategoryDelete and deleteCategory,
// the real impact counts (with the budget carry-over sentence) in the
// confirm dialog, Cancel touching nothing, Confirm deleting exactly once
// with the streaming category list rebuilt right, and reserved rows
// offering no way to delete at all.
//
// Real AppDatabase.inMemory(), the manage_test.dart house harness: the
// delete methods live in `extension LedgerE1 on LedgerRepository`, and
// extensions dispatch statically — a fake subclass could never intercept
// them, so the clock assertion is seeded instead of recorded. The pinned
// instant is yesterday UTC while the "future" entry is dated today: only
// a preview/delete that received the pinned `now:` can call today's entry
// "later" and drop it (the repo's own default clock at
// ledger_repository.dart:1080 is the raw wall clock, which reads the same
// row as past). The db is closed inside each body per the drift law in
// manage_test.dart.
import 'dart:ffi';

import 'package:core/core.dart'
    show AppClock, Currency, Money, TransactionSource;
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/manage/category_edit_sheet.dart';
import 'package:local_budget/features/manage/category_list_screen.dart';
import 'package:local_budget/undo_window.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final usd = Currency.resolve('USD');

  late AppDatabase db;
  late LedgerRepository repo;
  late DateTime pinned;

  setUp(() {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
    // Near-midnight yesterday: the sheet must take AppClock.now() (pinned
    // here, as manage_screen's clock seam promises) and hand that SAME
    // instant to preview and delete.
    final today = DateTime.now().toUtc();
    pinned = DateTime.utc(today.year, today.month, today.day - 1, 23, 59, 59);
    AppClock.pinForTest(pinned);
  });

  tearDownAll(AppClock.resetForTest);

  /// Default account + the reserved General row + 'Groceries' carrying
  /// [kept] entries dated at the pinned instant and [future] entries dated
  /// today (UTC). Returns the Groceries row.
  Future<Category> seedLedger({int kept = 1, int future = 1}) async {
    await repo.generalCategory(isIncome: false);
    final account = await repo.defaultAccount();
    final id = await repo.addCategory('Groceries', sortOrder: 90);
    for (var i = 0; i < kept; i++) {
      await repo.addTransaction(
        accountId: account.id,
        date: pinned,
        amount: Money(1000, usd),
        source: TransactionSource.manual,
        categoryId: id,
      );
    }
    for (var i = 0; i < future; i++) {
      await repo.addTransaction(
        accountId: account.id,
        date: DateTime.now().toUtc(),
        amount: Money(2000, usd),
        source: TransactionSource.manual,
        categoryId: id,
      );
    }
    return (await repo.categories()).firstWhere((c) => c.id == id);
  }

  /// Bare host + the edit sheet for [existing], exactly as a list row
  /// opens it.
  Future<void> openSheet(WidgetTester tester, Category existing) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showCategoryEdit(
                context,
                repository: repo,
                income: existing.isIncome,
                existing: existing,
              ),
              child: const Text('open-sheet'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open-sheet'));
    await tester.pumpAndSettle();
  }

  Future<void> openDeleteDialog(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('category-delete')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('category-delete-confirm')), findsOneWidget);
  }

  /// The confirm snackbar is the shared undo window (#72): pump past
  /// `undoWindow` itself. This helper pumped five seconds while arguing
  /// about a 4s timer, which expired nothing on a nine-second bar.
  Future<void> dismissSnack(WidgetTester tester) async {
    await tester.pump(undoWindow + const Duration(seconds: 1));
    await tester.pumpAndSettle();
  }

  testWidgets('the pinned instant reaches BOTH preview and delete (#64)', (
    tester,
  ) async {
    final groceries = await seedLedger();
    final general = await repo.generalCategory(isIncome: false);
    await openSheet(tester, groceries);
    await openDeleteDialog(tester);
    // The dialog can only call today's entry "later" when the preview cut
    // is the pinned (yesterday) instant; a preview taking its own clock
    // would have counted it as past and said nothing about later entries.
    expect(
      find.textContaining('1 entry dated later is deleted.'),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const Key('category-delete-go')));
    await tester.pumpAndSettle();
    // The delete kept the same ruler: the today entry fell. Had delete
    // taken a fresh (real) clock, it would have survived under General.
    final rows = await db.select(db.transactions).get();
    expect(rows, hasLength(1));
    expect(rows.single.categoryId, general.id); // ruling: history is kept
    await dismissSnack(tester);
    await db.close();
  });

  testWidgets('the dialog names the real counts and the budget '
      'carry-over sentence', (tester) async {
    final groceries = await seedLedger();
    await repo.setBudget(
      categoryId: groceries.id,
      yearMonth: '2099-01',
      limitMinor: 100,
      currencyCode: 'USD',
    );
    await repo.setBudget(
      categoryId: groceries.id,
      yearMonth: '2099-02',
      limitMinor: 200,
      currencyCode: 'USD',
    );
    await openSheet(tester, groceries);
    await openDeleteDialog(tester);
    expect(find.text('Delete “Groceries”?'), findsOneWidget);
    expect(
      find.textContaining(
        '1 entry dated today or earlier keeps its amount and moves '
        'to General.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('1 entry dated later is deleted.'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        '2 budgets for this category are deleted, along with any amount '
        'they carry over into later months.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await db.close();
  });

  testWidgets('every sentence agrees with a count of one (#71)', (
    tester,
  ) async {
    // Before #71 no fixture ever reached the rule or budget line in the
    // singular, and the two singular pins that did exist asserted the
    // dialog's own grammar mistake — so agreement had no test at all.
    final groceries = await seedLedger(kept: 1, future: 1);
    await repo.addRule(
      name: 'Groceries top-up',
      amountMinor: 5000,
      currencyCode: 'USD',
      frequency: 'weekly',
      start: DateTime(2099, 1, 1),
      nextDue: DateTime(2099, 1, 8),
      dayOfWeek: 3,
      categoryId: groceries.id,
    );
    await repo.setBudget(
      categoryId: groceries.id,
      yearMonth: '2099-01',
      limitMinor: 100,
      currencyCode: 'USD',
    );
    await openSheet(tester, groceries);
    await openDeleteDialog(tester);

    expect(
      find.textContaining(
        '1 entry dated today or earlier keeps its amount and moves '
        'to General.',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('1 entry dated later is deleted.'),
      findsOneWidget,
    );
    expect(find.textContaining('1 recurring rule is deleted.'), findsOneWidget);
    expect(
      find.textContaining(
        '1 budget for this category is deleted, along with any amount it '
        'carries over into later months.',
      ),
      findsOneWidget,
    );
    // The four plural leftovers. A count of one must not borrow any of them.
    for (final stale in [
      ' are deleted',
      'keep their amounts',
      'they carry over',
      'rules recurring',
    ]) {
      expect(find.textContaining(stale), findsNothing, reason: stale);
    }

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await db.close();
  });

  testWidgets('Cancel deletes nothing (#64)', (tester) async {
    final groceries = await seedLedger();
    await openSheet(tester, groceries);
    await openDeleteDialog(tester);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('category-delete-confirm')), findsNothing);
    expect((await repo.categories()).map((c) => c.name), contains('Groceries'));
    final rows = await db.select(db.transactions).get();
    expect(rows.where((t) => t.categoryId == groceries.id), hasLength(2));
    await db.close();
  });

  testWidgets('#70 the dialog names the undo window instead of denying it', (
    tester,
  ) async {
    // Owner copy ruling 2026-12-16. The closer used to read "This cannot be
    // undone." and fired exactly when something was destroyed — the case the
    // nine-second bar reverses (proven on a kit: the store came back
    // identical after a tap on Undo). Pinned verbatim so the promise cannot
    // drift back, and so a reword has to be a ruling rather than an edit.
    const window =
        'You can undo this right after. Once the message goes away, you '
        'cannot undo it.';
    final groceries = await seedLedger();
    await openSheet(tester, groceries);
    await openDeleteDialog(tester);
    expect(find.textContaining(window), findsOneWidget);
    expect(find.textContaining('This cannot be undone.'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await db.close();
  });

  testWidgets('#70 a delete that destroys nothing claims no window', (
    tester,
  ) async {
    // movedOnly: past entries only, so nothing falls and the closer stays
    // out — the ruling replaced that sentence, it did not attach it to every
    // delete. The dialog still says what moved.
    final groceries = await seedLedger(kept: 1, future: 0);
    await openSheet(tester, groceries);
    await openDeleteDialog(tester);
    expect(find.textContaining('This cannot be undone.'), findsNothing);
    expect(find.textContaining('Once the message goes away'), findsNothing);
    expect(
      find.textContaining(
        // #71's wording, not #70's. This expectation was pinned to the text of
        // its own day and named a count of one with plural verbs — exactly the
        // sentence #71 ruled out. The branches never met: this test was written
        // on one, the agreement fix on another that predated it, and every
        // pipeline so far has run a branch, never their union. The two sibling
        // expectations above already read this way.
        '1 entry dated today or earlier keeps its amount and moves '
        'to General.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await db.close();
  });

  testWidgets('confirm deletes exactly once and the rebuilt stream loses '
      'the row', (tester) async {
    await seedLedger(kept: 1, future: 0);
    await tester.pumpWidget(
      MaterialApp(home: CategoryListScreen(repository: repo)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Groceries'), findsOneWidget);
    await tester.tap(find.text('Groceries'));
    await tester.pumpAndSettle();
    await openDeleteDialog(tester);
    await tester.tap(find.byKey(const Key('category-delete-go')));
    await tester.pumpAndSettle();
    expect(
      (await repo.categories()).map((c) => c.name),
      isNot(contains('Groceries')),
    );
    expect(find.text('Groceries'), findsNothing); // the stream rebuilt
    expect(find.text('General'), findsOneWidget); // and is still right
    final rows = await db.select(db.transactions).get();
    expect(rows, hasLength(1)); // the past entry survived under General
    await dismissSnack(tester);
    await db.close();
  });

  testWidgets('the bar offers Undo inside its window, and Undo brings the '
      'category and both entries back (#64 ruling 4)', (tester) async {
    // The ruling's whole point: the destructive default stays, so the bar
    // must offer the way back — and the offer has to be real, which means
    // asserting the rows, not just the widget.
    await seedLedger(kept: 1, future: 1);
    await tester.pumpWidget(
      MaterialApp(home: CategoryListScreen(repository: repo)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Groceries'));
    await tester.pumpAndSettle();
    await openDeleteDialog(tester);
    await tester.tap(find.byKey(const Key('category-delete-go')));
    await tester.pumpAndSettle();
    expect(find.text('Groceries'), findsNothing);
    expect(find.byKey(const Key('category-deleted')), findsOneWidget);
    expect(find.byKey(const Key('category-delete-undo')), findsOneWidget);
    expect(
      tester
          .widget<SnackBar>(find.byKey(const Key('category-deleted')))
          .duration,
      undoWindow,
    );

    await tester.tap(find.byKey(const Key('category-delete-undo')));
    // The tap returns while the restore is still in flight: `SnackBarAction`
    // hides the bar the instant it is pressed and `onPressed` is a
    // `VoidCallback`, so nothing here awaits the write. Asserting on the next
    // frame would race real SQLite and pass by luck, so the test waits on the
    // store — the arbiter of what "back" means — and pumps between looks so
    // the pending write gets the event loop it needs.
    var restored = 0;
    for (var i = 0; i < 60 && restored < 2; i++) {
      await tester.pump(const Duration(milliseconds: 20));
      final back = (await repo.categories())
          .where((c) => c.name == 'Groceries')
          .toList();
      if (back.isNotEmpty) {
        final rows = await db.select(db.transactions).get();
        restored = rows.where((t) => t.categoryId == back.single.id).length;
      }
    }
    expect(restored, 2, reason: 'both entries are back on the category');
    await tester.pumpAndSettle();
    expect(find.text('Groceries'), findsOneWidget); // the stream rebuilt
    await dismissSnack(tester);
    await db.close();
  });

  testWidgets('the reserved General row renders no delete affordance (#64)', (
    tester,
  ) async {
    await repo.generalCategory(isIncome: false);
    final general = (await repo.categories()).firstWhere(
      (c) => c.name == LedgerE1.generalCategoryName,
    );
    await openSheet(tester, general);
    expect(find.byKey(const Key('category-delete')), findsNothing);
    expect(find.text('Save'), findsOneWidget);
    await db.close();
  });
}
