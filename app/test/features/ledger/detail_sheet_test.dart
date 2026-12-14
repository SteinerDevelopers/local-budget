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

// E5 §6 — the No-rate row and its detail sheet: an amber whisper on the
// row, one honest manual-rate field in the sheet, and delete still flows
// through the ledger's Undo path (the sheet never deletes by itself).
//
// Same drift rules as manage_test.dart: db.close() INSIDE the test body.
import 'dart:ffi';

import 'dart:async';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/ledger/ledger_screen.dart';
import 'package:local_budget/main.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late AppDatabase db;
  late LedgerRepository repo;

  Future<int> seed({
    required String code,
    required int minor,
    double? fxRate,
    String? baseCode,
  }) async {
    await repo.ensureDefaults();
    final account = await repo.defaultAccount();
    final cats = await repo.categories();
    return repo.addTransaction(
      accountId: account.id,
      date: DateTime.now(),
      amount: Money(minor, Currency.resolve(code)),
      source: TransactionSource.manual,
      categoryId: cats.first.id,
      baseCurrencyCode: baseCode,
      fxRate: fxRate,
    );
  }

  setUp(() {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
  });
  tearDown(() => db.close());

  Future<void> pumpLedger(WidgetTester tester) async {
    await tester.pumpWidget(LocalBudgetApp(repository: repo));
    await tester.pumpAndSettle();
  }

  Future<void> openDetail(WidgetTester tester, String rowText) async {
    await tester.tap(find.text(rowText).first);
    await tester.pumpAndSettle();
  }

  testWidgets('foreign row saved without a rate whispers No rate', (
    tester,
  ) async {
    await seed(code: 'EUR', minor: 1000);
    await pumpLedger(tester);
    expect(find.byKey(const Key('no-rate')), findsOneWidget);
    // The row is real data — it renders its own currency, untouched.
    expect(find.textContaining('10.00'), findsWidgets);
    await db.close();
  });

  testWidgets('base-currency and rated rows show no amber whisper', (
    tester,
  ) async {
    await seed(code: 'USD', minor: 500);
    await seed(code: 'EUR', minor: 1000, baseCode: 'USD', fxRate: 1.08);
    await pumpLedger(tester);
    expect(find.byKey(const Key('no-rate')), findsNothing);
    await db.close();
  });

  testWidgets('tapping a row opens the detail sheet with the snapshot line', (
    tester,
  ) async {
    await seed(code: 'EUR', minor: 1000, baseCode: 'USD', fxRate: 1.0834);
    await pumpLedger(tester);
    await openDetail(tester, 'Food');
    expect(find.text('Food'), findsWidgets); // category meta row
    // The rate, spelled out: what it became and at what rate.
    expect(find.byKey(const Key('detail-rate-line')), findsOneWidget);
    expect(find.textContaining('1 EUR = 1.0834 USD'), findsOneWidget);
    // Read-only: no rate field on a rated row, only the delete affordance.
    expect(find.byKey(const Key('manual-rate-field')), findsNothing);
    await db.close();
  });

  testWidgets('No-rate sheet takes one manual rate and restamps the row', (
    tester,
  ) async {
    await seed(code: 'EUR', minor: 1000);
    await pumpLedger(tester);
    await openDetail(tester, 'Food');
    expect(find.byKey(const Key('manual-rate-field')), findsOneWidget);

    await tester.enterText(
      find.byKey(const Key('manual-rate-field')),
      '0,9', // a comma is as human as a dot
    );
    await tester.tap(find.byKey(const Key('manual-rate-save')));
    await tester.pumpAndSettle();

    expect(find.text('Rate added'), findsOneWidget);
    expect(find.byKey(const Key('no-rate')), findsNothing); // stream refreshed

    // Reopen: the snapshot is real now, at the audited €10 → $9.
    await tester.tap(find.text('Food').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('detail-rate-line')), findsOneWidget);
    expect(find.textContaining('1 EUR = 0.9 USD'), findsOneWidget);
    await db.close();
  });

  testWidgets('a nonsense rate is refused before any write', (tester) async {
    final id = await seed(code: 'EUR', minor: 1000);
    await pumpLedger(tester);
    await openDetail(tester, 'Food');
    await tester.enterText(find.byKey(const Key('manual-rate-field')), '-3');
    await tester.tap(find.byKey(const Key('manual-rate-save')));
    await tester.pumpAndSettle();
    expect(find.text('Enter a positive number'), findsOneWidget);
    expect(find.byKey(const Key('manual-rate-field')), findsOneWidget);
    // Sheet still open, row still rate-less.
    final row = await (db.select(
      db.transactions,
    )..where((t) => t.id.equals(id))).getSingle();
    expect(row.fxRate, isNull);
    await db.close();
  });

  testWidgets('Delete in the sheet is the ledger’s delete — Undo and all', (
    tester,
  ) async {
    await seed(code: 'USD', minor: 500);
    await pumpLedger(tester);
    await openDetail(tester, 'Food');
    await tester.tap(find.byKey(const Key('detail-delete')));
    await tester.pumpAndSettle();
    expect(find.text('Deleted'), findsOneWidget);
    expect(find.text('Undo'), findsOneWidget); // §2.1 safety net intact
    await db.close();
  });

  // Review 2026-12-12, finding AB: the rate card awaited its write with an
  // enabled button and popped through a Navigator captured before the await.
  // A second completion therefore popped the ledger page underneath the
  // sheet, and a rejected write was a silent no-op.
  testWidgets(
    'double-tapping the rate save pops the sheet, not the page (AB)',
    (tester) async {
      repo = _RateRepo(db);
      await seed(code: 'EUR', minor: 1000);
      await pumpLedger(tester);
      await openDetail(tester, 'Food');
      await tester.enterText(find.byKey(const Key('manual-rate-field')), '0.9');

      final gate = Completer<void>();
      (repo as _RateRepo).parkOnce = gate;
      await tester.tap(find.byKey(const Key('manual-rate-save')));
      await tester.pump(); // the write is in flight: the window AB is about
      expect(
        tester
            .widget<TextButton>(find.byKey(const Key('manual-rate-save')))
            .onPressed,
        isNull,
      ); // inert while it runs, like every other latched button here
      await tester.tap(find.byKey(const Key('manual-rate-save')));
      gate.complete();
      await tester.pumpAndSettle();

      // Exactly one pop: the sheet is gone and the page it sat on survives.
      expect(find.byKey(const Key('manual-rate-field')), findsNothing);
      expect(find.byType(LedgerScreen), findsOneWidget);
      expect(find.text('Food'), findsWidgets);
      expect(find.text('Rate added'), findsOneWidget);
      await db.close();
    },
  );

  testWidgets('a rejected rate says so and keeps the sheet open (AB)', (
    tester,
  ) async {
    repo = _RateRepo(db);
    final id = await seed(code: 'EUR', minor: 1000);
    await pumpLedger(tester);
    await openDetail(tester, 'Food');
    await tester.enterText(find.byKey(const Key('manual-rate-field')), '0.9');
    // Armed after the render, so the refused call is the write's own.
    (repo as _RateRepo).failOnce = true;
    await tester.tap(find.byKey(const Key('manual-rate-save')));
    await tester.pumpAndSettle();

    expect(find.text('That did not work.'), findsOneWidget);
    expect(find.byKey(const Key('manual-rate-field')), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('manual-rate-save')))
          .onPressed,
      isNotNull,
    ); // re-armed for another try
    final row = await (db.select(
      db.transactions,
    )..where((t) => t.id.equals(id))).getSingle();
    expect(row.fxRate, isNull);
    await db.close();
  });
}

/// The real repository with one-shot knobs for AB's tests.
/// `setManualRate` is an extension member and cannot be overridden, but it
/// reads the device base currency through [LedgerRepository.baseCurrency]
/// between its read and its write — so arming the knob right before the tap
/// parks (or fails) exactly that one call, which is the in-flight window the
/// finding is about. Everything else stays the real drift database.
class _RateRepo extends LedgerRepository {
  _RateRepo(super.db);

  Completer<void>? parkOnce;
  bool failOnce = false;

  @override
  Future<String?> baseCurrency() async {
    final park = parkOnce;
    if (park != null) {
      parkOnce = null;
      await park.future;
    }
    if (failOnce) {
      failOnce = false;
      throw StateError('database is locked');
    }
    return super.baseCurrency();
  }
}
