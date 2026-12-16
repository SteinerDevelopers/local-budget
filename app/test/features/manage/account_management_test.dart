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

  testWidgets('last active account refuses to archive with the refusal snack', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults(); // seeds exactly one: Cash
      await pumpApp(tester, r.repo);
      await openAccounts(tester);

      await tester.tap(find.text('Cash'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('account-archive')));
      await tester.pumpAndSettle();

      expect(
        find.text('At least one account has to stay active.'),
        findsOneWidget,
      );
      // Still visible — the archive never landed.
      expect(find.text('Cash'), findsWidgets);
    } finally {
      await r.db.close();
    }
  });

  testWidgets(
    'a used account shows the not-deletable dialog and is not deleted',
    (tester) async {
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

        expect(find.text('Cash'), findsOneWidget);
        await tester.tap(find.text('Cash'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('account-delete')));
        await tester.pumpAndSettle();

        expect(find.text('Account still in use'), findsOneWidget);
        expect(find.textContaining('"Cash" has 1 entry.'), findsOneWidget);
        // No Delete button in this dialog — only Archive and Cancel.
        expect(find.widgetWithText(FilledButton, 'Archive'), findsOneWidget);
        expect(find.widgetWithText(FilledButton, 'Delete'), findsNothing);

        // Dismiss; the account is still there.
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        final stored = await r.repo.accounts();
        expect(stored.map((a) => a.name), contains('Cash'));
      } finally {
        await r.db.close();
      }
    },
  );

  testWidgets(
    'the not-deletable dialog’s Archive button archives and closes the sheet',
    (tester) async {
      final r = freshRepo();
      try {
        await r.repo.ensureDefaults();
        final cash = (await r.repo.accounts()).single;
        // Archiving is refused for the last active account, so the fixture
        // needs a second one for this path to be reachable at all.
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
        expect(find.text('Account still in use'), findsOneWidget);

        // The dialog’s own button by its own Key — it used to share
        // `account-archive` with the sheet behind it, so a test of this path
        // proves the two routes are addressable separately as well.
        await tester.tap(find.byKey(const Key('account-archive-confirm')));
        await tester.pumpAndSettle();

        expect(find.text('"Cash" archived.'), findsOneWidget);
        expect(find.byType(TextField), findsNothing); // the sheet is gone
        final all = await r.repo.accounts(includeArchived: true);
        expect(
          all.firstWhere((a) => a.name == 'Cash').isArchived,
          isTrue,
          reason: 'Archive chosen must actually archive',
        );
        expect(find.text('Cash'), findsNothing); // hidden from the default list
        expect(find.text('Spare'), findsOneWidget);
      } finally {
        await r.db.close();
      }
    },
  );

  testWidgets('an empty account deletes and shows the done snack', (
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

      // Confirm dialog appears.
      expect(find.text('Delete account?'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();

      expect(find.text('"Spare" deleted.'), findsOneWidget);
      final stored = await r.repo.accounts();
      expect(stored.map((a) => a.name), isNot(contains('Spare')));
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
