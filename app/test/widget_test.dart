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

// End-to-end widget test of the #17 slice: drift (in-memory) → Ledger (§2.1)
// → QuickAdd (§2.2) → row + totals → swipe delete → Undo.
//
// drift runs SQLite synchronously on the same isolate, so plain awaits settle
// inside fake async. One caveat: AppDatabase.close() must run INSIDE the test
// body — closing in tearDown deadlocks on zone-bound stream controllers and
// wedges flutter_tester at exit (no output, no timeout).
import 'dart:ffi';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/ledger/ledger_screen.dart';
import 'package:local_budget/features/ledger/transaction_row.dart';
import 'package:local_budget/main.dart';
import 'package:local_budget/undo_window.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  // CI images carry libsqlite3.so.0 (SONAME); the -dev symlink is absent
  // (same override as packages/data tests).
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  /// Opens a fresh database + repository for one test; the caller closes it
  /// inside the test body (see header note).
  ({AppDatabase db, LedgerRepository repo}) freshRepo() {
    final db = AppDatabase.inMemory();
    return (db: db, repo: LedgerRepository(db));
  }

  Future<void> pumpApp(WidgetTester tester, LedgerRepository repo) async {
    await tester.pumpWidget(LocalBudgetApp(repository: repo));
    await tester.pumpAndSettle();
  }

  Future<void> pressKeys(WidgetTester tester, String keys) async {
    for (final k in keys.split('')) {
      final key = k == '.' ? 'dot' : k;
      await tester.tap(find.byKey(Key('keypad-$key')));
      await tester.pump();
    }
  }

  Future<void> quickAdd(
    WidgetTester tester,
    LedgerRepository repo,
    String keys,
    String chip,
  ) async {
    await tester.tap(find.byKey(const ValueKey('expense-add')));
    await tester.pumpAndSettle(); // categories() lands synchronously
    await pressKeys(tester, keys);
    // The landscape split keeps chip row and Save inside the left pane's
    // scroll views — a finger scrolls first, so does the test.
    final chipFinder = find.widgetWithText(FilterChip, chip);
    await tester.ensureVisible(chipFinder);
    await tester.pumpAndSettle();
    await tester.tap(chipFinder);
    await tester.pump();
    final saveBtn = find.widgetWithText(FilledButton, 'Save');
    await tester.ensureVisible(saveBtn);
    await tester.pumpAndSettle();
    await tester.tap(saveBtn);
    await tester.pumpAndSettle(); // addEntry + stream re-emission + close
  }

  Future<void> dismissSheet(WidgetTester tester) async {
    await tester.tapAt(const Offset(5, 5)); // above the sheet → barrier
    await tester.pumpAndSettle();
  }

  final title = monthTitle(monthIndexOf(DateTime.now()));
  final usd = Currency.resolve('USD');

  testWidgets('cold month: header, zero strip, empty state (§2.1)', (
    tester,
  ) async {
    final (db: db, repo: repo) = freshRepo();
    try {
      await repo.ensureDefaults();
      await pumpApp(tester, repo);

      expect(find.text(title), findsOneWidget);
      expect(find.text('No transactions yet'), findsOneWidget);
      // Income / expenses / net all zero in the device base currency.
      expect(find.text(r'$0.00'), findsNWidgets(3));
      // Newest month opens first; a future month is one tap away.
      expect(find.byTooltip('Next month'), findsOneWidget);
    } finally {
      await db.close();
    }
  });

  testWidgets('QuickAdd saves a row, the strip updates, warm reopen (§2.2)', (
    tester,
  ) async {
    final (db: db, repo: repo) = freshRepo();
    try {
      await repo.ensureDefaults();
      await pumpApp(tester, repo);
      await quickAdd(tester, repo, '12.40', 'Food');

      // Row landed: category title, day header, signed amount (§2.1 sort puts
      // it on top; expense renders U+2212 on onSurface).
      expect(find.text('Today'), findsOneWidget);
      expect(find.text('Food'), findsOneWidget);
      // Strip expenses unsigned; the signed string appears twice — row + net.
      expect(find.text(r'$12.40'), findsOneWidget);
      expect(find.text('\u2212\$12.40'), findsNWidgets(2));

      // Warm reopen: same kind, same chip preselected (§2.2 rule 5).
      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilterChip>(find.widgetWithText(FilterChip, 'Food'))
            .selected,
        isTrue,
      );
      await dismissSheet(tester);
      expect(find.text('Food'), findsOneWidget);
    } finally {
      await db.close();
    }
  });

  testWidgets('swipe deletes with SnackBar Undo that restores (§2.1)', (
    tester,
  ) async {
    final (db: db, repo: repo) = freshRepo();
    try {
      await repo.ensureDefaults();
      await pumpApp(tester, repo);
      await quickAdd(tester, repo, '6.40', 'Transport');
      expect(find.byType(TransactionRow), findsOneWidget);

      // 600 px in 100 ms ≈ 6000 px/s: a fling past Dismissible's velocity
      // gate; confirmDismiss awaits deleteEntry before returning true.
      await tester.timedDrag(
        find.byType(TransactionRow),
        const Offset(-600, 0),
        const Duration(milliseconds: 100),
      );
      await tester.pumpAndSettle();

      expect(find.byType(TransactionRow), findsNothing);
      expect(find.text('No transactions yet'), findsOneWidget); // month empty
      expect(find.text('Deleted'), findsOneWidget);
      // #72: this bar was the app's five-second outlier. It now carries
      // the shared window, and the sentence in Help is generated from it.
      expect(
        tester
            .widget<SnackBar>(find.byKey(const Key('entry-deleted')))
            .duration,
        undoWindow,
      );

      await tester.tap(find.text('Undo'));
      await tester.pumpAndSettle(); // restoreEntry + stream re-emission

      expect(find.byType(TransactionRow), findsOneWidget);
      expect(find.text('Transport'), findsOneWidget);
      // Row and net strip both render −$6.40 after the restore.
      expect(find.text('\u2212\$6.40'), findsNWidgets(2));
    } finally {
      await db.close();
    }
  });

  testWidgets('a failed Undo says so and puts the offer back (#72, #75)', (
    tester,
  ) async {
    final (db: db, repo: repo) = freshRepo();
    try {
      await repo.ensureDefaults();
      await pumpApp(tester, repo);
      await quickAdd(tester, repo, '6.40', 'Transport');
      await tester.timedDrag(
        find.byType(TransactionRow),
        const Offset(-600, 0),
        const Duration(milliseconds: 100),
      );
      await tester.pumpAndSettle();
      expect(find.text('Deleted'), findsOneWidget);

      // A store that will not take the write. `PRAGMA query_only` makes every
      // INSERT on this connection fail the way SQLite says it does, which is
      // the real shape of "busy store" rather than an error the test composes;
      // `restoreEntry` is an extension method, so no subclass could stand in
      // for it even if one wanted to. The tap dismissed the bar: this is the
      // moment the row would vanish with no word and no button if the callback
      // just returned a failed future nobody awaited.
      await db.customStatement('PRAGMA query_only = ON');
      await tester.tap(find.byKey(const Key('entry-undo')));
      await tester.pumpAndSettle();

      expect(
        find.text('Could not undo — nothing was restored.'),
        findsOneWidget,
      );
      expect(find.text('Deleted'), findsNothing);
      expect(
        tester
            .widget<SnackBar>(find.byKey(const Key('entry-restore-failed')))
            .duration,
        undoWindow,
      );

      // The point of re-offering: a second tap on a store that recovered
      // lands, and the row is home again.
      await db.customStatement('PRAGMA query_only = OFF');
      await tester.tap(find.byKey(const Key('entry-restore-retry')));
      await tester.pumpAndSettle();

      expect(find.byType(TransactionRow), findsOneWidget);
      expect(find.text('Could not undo — nothing was restored.'), findsNothing);
    } finally {
      await db.close();
    }
  });

  testWidgets('a raced second tap is not called a failure (#75)', (
    tester,
  ) async {
    final (db: db, repo: repo) = freshRepo();
    try {
      await repo.ensureDefaults();
      await pumpApp(tester, repo);
      await quickAdd(tester, repo, '6.40', 'Transport');
      final row = (await db.select(db.transactions).get()).single;
      await tester.timedDrag(
        find.byType(TransactionRow),
        const Offset(-600, 0),
        const Duration(milliseconds: 100),
      );
      await tester.pumpAndSettle();

      // The row is home by the time the tap's insert runs — the state a second
      // tap races the first one's insert into, produced here by landing the
      // restore for real so SQLite raises its OWN conflict rather than an error
      // composed for the test. The repository classifies that conflict one
      // layer below (`ledger_repository.dart:1695`) and absorbs it, so the UI
      // has to stay silent: "nothing was restored" about a row on the screen is
      // a false statement about someone's money. This pins the contract from
      // the user's side. It does not exercise a branch in the widget, because
      // the widget has none — an earlier draft of this MR added one, and it was
      // dead code wearing a protection.
      // #80: restoreEntry now takes the delete's payload, not a bare row. This
      // test manufactures the raced state directly, so it builds the payload the
      // way `deleteEntry` would have: the row plus whatever lines it had (none).
      await repo.restoreEntry(EntryDeletion(entry: row, lineItems: const []));
      await tester.tap(find.byKey(const Key('entry-undo')));
      await tester.pumpAndSettle();

      expect(find.byType(TransactionRow), findsOneWidget);
      expect(find.text('Could not undo — nothing was restored.'), findsNothing);
      expect(find.byKey(const Key('entry-restore-failed')), findsNothing);
      // The conflict neither duplicated the row nor disarmed anything: one copy,
      // bank id included.
      expect((await db.select(db.transactions).get()).length, 1);
    } finally {
      await db.close();
    }
  });

  testWidgets('income entries sum apart from expenses (§2.1 strip)', (
    tester,
  ) async {
    final (db: db, repo: repo) = freshRepo();
    try {
      await repo.ensureDefaults();
      final foodId = (await repo.categories(income: false)).first.id;
      final salaryId = (await repo.categories(income: true)).first.id;
      await repo.addEntry(
        date: DateTime.now(),
        amount: Money(240000, usd),
        isIncome: true,
        categoryId: salaryId,
      );
      await repo.addEntry(
        date: DateTime.now(),
        amount: Money(5000, usd),
        isIncome: false,
        categoryId: foodId,
      );
      await pumpApp(tester, repo);

      expect(find.text(r'$2,400.00'), findsOneWidget); // income
      expect(find.text(r'$50.00'), findsOneWidget); // expenses
      expect(find.text(r'$2,350.00'), findsOneWidget); // net stays positive
      // Signed amounts on the rows: +income primary, −expense onSurface.
      expect(find.text('+\$2,400.00'), findsOneWidget);
      expect(find.text('\u2212\$50.00'), findsOneWidget);
    } finally {
      await db.close();
    }
  });
}
