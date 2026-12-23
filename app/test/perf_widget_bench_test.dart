// Steiner Budget — local-first budgeting, https://steinerdevelopers.dev
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Widget-level performance benchmarks: build-time budgets for the hot-path
// widgets that render on every frame of normal use. These are tripwires, not
// micro-benchmarks — they catch regressions like a new InheritedWidget lookup
// in TransactionRow.build or an unnecessary rebuild cascade in LedgerScreen.

import 'dart:ffi' show DynamicLibrary;

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/design/theme.dart';
import 'package:local_budget/features/ledger/balance_strip.dart';
import 'package:local_budget/features/ledger/transaction_row.dart';
import 'package:local_budget/features/ledger/view_models.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

Money _usd(int cents) => Money(cents, Currency.resolve('USD'));

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  Widget host(Widget child) => MaterialApp(
    theme: AppTheme.light(),
    home: Scaffold(body: child),
  );

  group('TransactionRow build budget', () {
    final tile = EntryTile(
      id: 1,
      icon: Icons.local_cafe,
      title: 'Coffee Shop',
      memo: 'Morning latte',
      amount: _usd(475),
      kind: EntryKind.expense,
      day: DateTime(2026, 6, 15),
    );

    testWidgets('single row builds under 50 ms', (tester) async {
      final watch = Stopwatch()..start();
      await tester.pumpWidget(host(TransactionRow(tile: tile)));
      await tester.pumpAndSettle();
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(50),
        reason: 'TransactionRow build took ${watch.elapsedMilliseconds} ms',
      );
    });

    testWidgets('100 rows in a ListView build under 500 ms', (tester) async {
      final tiles = List.generate(
        100,
        (i) => EntryTile(
          id: i,
          icon: Icons.category,
          title: 'Transaction $i',
          amount: _usd(100 + i * 37),
          kind: i.isEven ? EntryKind.expense : EntryKind.income,
          day: DateTime(2026, 6, 15 + (i % 14)),
        ),
      );

      final watch = Stopwatch()..start();
      await tester.pumpWidget(
        host(
          ListView.builder(
            itemCount: tiles.length,
            itemBuilder: (_, i) => TransactionRow(tile: tiles[i]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(500),
        reason: '100 TransactionRows built in ${watch.elapsedMilliseconds} ms',
      );
    });
  });

  group('BalanceStrip build budget', () {
    testWidgets('strip builds under 30 ms', (tester) async {
      final summary = BalanceSummary(
        income: _usd(240000),
        expenses: _usd(155042),
      );

      final watch = Stopwatch()..start();
      await tester.pumpWidget(host(BalanceStrip(summary: summary)));
      await tester.pumpAndSettle();
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(30),
        reason: 'BalanceStrip build took ${watch.elapsedMilliseconds} ms',
      );
    });
  });

  group('LedgerRepository query budgets', () {
    late AppDatabase db;
    late LedgerRepository repo;

    setUp(() {
      db = AppDatabase.inMemory();
      repo = LedgerRepository(db);
    });
    tearDown(() => db.close());

    testWidgets('watchMonth first emission at 10k rows under 1 s', (
      tester,
    ) async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();
      final day0 = DateTime.utc(2025);

      await db.batch((b) {
        b.insertAll(
          db.transactions,
          List.generate(10000, (i) {
            final day = day0.add(Duration(days: i % 365));
            return TransactionsCompanion.insert(
              accountId: account.id,
              dateDays: epochDayOf(day),
              amountMinor: 50 + (i % 10000),
              currencyCode: 'USD',
              source: TransactionSource.manual,
            );
          }),
        );
      });

      final watch = Stopwatch()..start();
      final rows = await repo.watchMonth('2025-06').first;
      watch.stop();
      expect(rows, isNotEmpty);
      expect(
        watch.elapsedMilliseconds,
        lessThan(1000),
        reason: 'watchMonth at 10k took ${watch.elapsedMilliseconds} ms',
      );
    });

    testWidgets('defaultAccount lookup under 100 ms', (tester) async {
      await repo.ensureDefaults();

      final watch = Stopwatch()..start();
      await repo.defaultAccount();
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(100),
        reason: 'defaultAccount took ${watch.elapsedMilliseconds} ms',
      );
    });
  });
}
