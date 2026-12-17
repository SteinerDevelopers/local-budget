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

// #64 — Account management: list (active + archived toggle), edit sheet
// (rename / archive / delete), and the delete guard that offers Archive when
// the account still holds entries. Real DB harness copied from manage_test.
import 'dart:ffi';

import 'package:core/core.dart' show Currency, Money, TransactionSource;
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/main.dart';
import 'package:local_budget/undo_window.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  ({AppDatabase db, LedgerRepository repo}) freshRepo() {
    final db = AppDatabase.inMemory();
    return (db: db, repo: LedgerRepository(db));
  }

  Future<void> pumpApp(WidgetTester tester, LedgerRepository repo) async {
    await tester.pumpWidget(LocalBudgetApp(repository: repo));
    await tester.pumpAndSettle();
  }

  Future<void> openAccounts(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('manage-open')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Accounts'));
    await tester.pumpAndSettle();
  }

  testWidgets('a created account appears in the list', (tester) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      // ensureDefaults seeds "Cash"; add one more through the UI.
      expect(find.text('Cash'), findsOneWidget);
      await tester.tap(find.byKey(const Key('account-add')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Savings');
      // The Save button is disabled while the field reads empty, and that
      // rebuild is a FRAME — tapping in the same frame as enterText hits the
      // still-disabled button and silently does nothing.
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-rename-save')));
      await tester.pumpAndSettle();

      // The sheet closing is the assertion; `find.text('Savings')` alone also
      // matches the text still sitting in the field of an open sheet.
      expect(find.byType(TextField), findsNothing);
      final stored = await r.repo.accounts();
      expect(
        stored.map((a) => a.name).toList(),
        containsAll(<String>['Cash', 'Savings']),
      );
    } finally {
      await r.db.close();
    }
  });

  testWidgets('rename persists and shows in the list', (tester) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Everyday');
      await tester.tap(find.byKey(const Key('account-rename-save')));
      await tester.pumpAndSettle();

      expect(find.text('Everyday'), findsOneWidget);
      final stored = await r.repo.accounts();
      expect(stored.single.name, 'Everyday');
    } finally {
      await r.db.close();
    }
  });

  testWidgets('archive hides the account; Show archived brings it back', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      final second = await r.repo.createAccount(
        name: 'Spare',
        currencyCode: 'USD',
      );
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      expect(find.text('Cash'), findsOneWidget);
      expect(find.text('Spare'), findsOneWidget);

      // Archive Spare through the sheet.
      await tester.tap(find.text('Spare'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-archive')));
      await tester.pumpAndSettle();

      expect(find.text('Spare'), findsNothing);

      // Toggle Show archived on.
      await tester.tap(find.byKey(const Key('account-show-archived')));
      await tester.pumpAndSettle();
      expect(find.text('Spare'), findsOneWidget);

      final stored = await r.repo.accounts(includeArchived: true);
      expect(stored.singleWhere((a) => a.id == second).isArchived, isTrue);
    } finally {
      await r.db.close();
    }
  });

  testWidgets(
    'the last-active refusal is shown inside the sheet, not behind it',
    (tester) async {
      // Device walk 2026-12-16: the refusal used to be a snack bar, drawn by the
      // screen *behind* the modal sheet and covered by the IME the name field
      // raises on open — the tap looked like it did nothing. So the sentence is
      // asserted here, inside the sheet, and asserted to be the only surface.
      final r = freshRepo();
      try {
        await r.repo.ensureDefaults(); // seeds exactly one: Cash
        await pumpApp(tester, r.repo);
        await openAccounts(tester);

        await tester.tap(find.text('Cash'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('account-archive')));
        await tester.pumpAndSettle();

        expect(find.text('Keep at least one account active.'), findsOneWidget);
        expect(find.byKey(const Key('account-refusal')), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        // Still visible — the archive never landed.
        expect(find.text('Cash'), findsWidgets);
      } finally {
        await r.db.close();
      }
    },
  );

  testWidgets('deleting the only active account is refused in the sheet', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      final cash = (await r.repo.accounts()).single;
      final cat = (await r.repo.categories()).first;
      await r.repo.addTransaction(
        accountId: cash.id,
        date: DateTime(2026, 6, 1),
        amount: Money(1000, Currency.resolve('USD')),
        source: TransactionSource.manual,
        isIncome: false,
        categoryId: cat.id,
      );
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-delete')));
      await tester.pumpAndSettle();

      expect(find.text('Keep at least one account active.'), findsOneWidget);
      expect(find.byKey(const Key('account-refusal')), findsOneWidget);
      // The refusal is the whole story: no delete, no cascade, no snack.
      expect(find.byType(SnackBar), findsNothing);
      expect(
        (await r.repo.accounts(includeArchived: true)).map((a) => a.id),
        contains(cash.id),
      );
      expect((await r.db.select(r.db.transactions).get()).length, 1);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('deleting an account with history takes the entries, no dialog', (
    tester,
  ) async {
    // Owner ruling 2026-12-16 + ux-ruleset C1: a recoverable action does not
    // interrogate. The old dialog ("Account still in use", deletion "not
    // offered yet") is gone, so this test asserts its absence as well as the
    // new behavior — a regression that reintroduces the dialog fails here.
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      final cash = (await r.repo.accounts()).single;
      await r.repo.createAccount(name: 'Spare', currencyCode: 'USD');
      final cat = (await r.repo.categories()).first;
      await r.repo.addTransaction(
        accountId: cash.id,
        date: DateTime(2026, 6, 1),
        amount: Money(1000, Currency.resolve('USD')),
        source: TransactionSource.manual,
        isIncome: false,
        categoryId: cat.id,
      );
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-delete')));
      await tester.pumpAndSettle();

      expect(find.text('Account still in use'), findsNothing);
      expect(find.text('Delete account?'), findsNothing);
      expect(find.text('"Cash" deleted — 1 entry gone.'), findsOneWidget);
      expect(
        tester
            .widget<SnackBar>(find.byKey(const Key('account-deleted')))
            .duration,
        undoWindow,
      );

      final stored = await r.repo.accounts(includeArchived: true);
      expect(stored.map((a) => a.name), isNot(contains('Cash')));
      // The entry went with it: no row may survive pointing at a deleted
      // account, because `Transactions.accountId` is non-null and nothing in
      // this schema cascades.
      final rows = await r.db.select(r.db.transactions).get();
      expect(rows.where((t) => t.accountId == cash.id), isEmpty);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
    } finally {
      await r.db.close();
    }
  });

  testWidgets('Undo restores the account with the entries it took', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      final cash = (await r.repo.accounts()).single;
      await r.repo.createAccount(name: 'Spare', currencyCode: 'USD');
      final cat = (await r.repo.categories()).first;
      for (final minor in [1000, 250]) {
        await r.repo.addTransaction(
          accountId: cash.id,
          date: DateTime(2026, 6, 1),
          amount: Money(minor, Currency.resolve('USD')),
          source: TransactionSource.manual,
          isIncome: false,
          categoryId: cat.id,
        );
      }
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-delete')));
      await tester.pumpAndSettle();
      expect(find.text('"Cash" deleted — 2 entries gone.'), findsOneWidget);
      expect(find.text('Cash'), findsNothing);

      await tester.tap(find.byKey(const Key('account-delete-undo')));
      await tester.pumpAndSettle();

      final stored = await r.repo.accounts(includeArchived: true);
      expect(stored.map((a) => a.name), contains('Cash'));
      final all = await r.db.select(r.db.transactions).get();
      final rows = all.where((t) => t.accountId == cash.id).toList();
      expect(rows.length, 2);
      expect(rows.fold(0, (int s, t) => s + t.amountMinor), 1250);
      // The list re-read after Undo — the snack bar outlived the sheet, so
      // without [onChanged] the user would restore rows they cannot see.
      expect(find.text('Cash'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
    } finally {
      await r.db.close();
    }
  });

  testWidgets('archive offers Undo, and Undo unarchives', (tester) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      final cash = (await r.repo.accounts()).single;
      await r.repo.createAccount(name: 'Spare', currencyCode: 'USD');
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-archive')));
      await tester.pumpAndSettle();

      expect(find.text('"Cash" archived.'), findsOneWidget);
      // The archive bar once set no duration at all and so ran Flutter's
      // four-second default — the shortest offer on the undo that most
      // needed it (#72).
      expect(
        tester
            .widget<SnackBar>(find.byKey(const Key('account-archived')))
            .duration,
        undoWindow,
      );
      expect(find.text('Cash'), findsNothing); // hidden from the active list

      await tester.tap(find.widgetWithText(SnackBarAction, 'Undo'));
      await tester.pumpAndSettle();

      expect(
        (await r.repo.accounts(
          includeArchived: true,
        )).firstWhere((a) => a.id == cash.id).isArchived,
        isFalse,
      );
      expect(find.text('Cash'), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
    } finally {
      await r.db.close();
    }
  });

  testWidgets('an empty account deletes in one tap, no confirm dialog', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      await r.repo.createAccount(name: 'Spare', currencyCode: 'USD');
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      expect(find.text('Spare'), findsOneWidget);
      await tester.tap(find.text('Spare'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-delete')));
      await tester.pumpAndSettle();

      // Zero entries: the sentence says only that it went — "0 entries gone"
      // is the shape a walk catches, not something a user should read.
      expect(find.text('"Spare" deleted.'), findsOneWidget);
      expect(find.textContaining('entries gone'), findsNothing);
      final stored = await r.repo.accounts();
      expect(stored.map((a) => a.name), isNot(contains('Spare')));
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
    } finally {
      await r.db.close();
    }
  });

  testWidgets('an account with zero entries shows "0 entries"', (tester) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults(); // Cash has no transactions.
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      expect(find.text('Cash'), findsOneWidget);
      expect(find.text('0 entries'), findsOneWidget);
    } finally {
      await r.db.close();
    }
  });
}
