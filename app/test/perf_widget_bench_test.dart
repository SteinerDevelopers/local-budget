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

/// Median of [iterations] measured runs of [body], after the caller has
/// done an unmeasured warm-up. One-shot medians on a loaded shared runner
/// are noise: pipeline 1647 failed the 500 ms single-row budget on the
/// first widget build of the file (one-time JIT/theme costs) while the
/// 100-row test passed. The median of repeats judges the steady state
/// the budget is about.
Future<int> _medianMs(
  Future<void> Function() body, {
  int iterations = 3,
}) async {
  final samples = <int>[];
  for (var i = 0; i < iterations; i++) {
    final watch = Stopwatch()..start();
    await body();
    watch.stop();
    samples.add(watch.elapsedMilliseconds);
  }
  samples.sort();
  return samples[samples.length ~/ 2];
}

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

    testWidgets('single row builds under 500 ms', (tester) async {
      // Warm-up first: the first build of the file pays one-time JIT and
      // theme/ink init costs (pipeline 1647 lesson).
      await tester.pumpWidget(host(TransactionRow(tile: tile)));
      await tester.pumpAndSettle();
      final ms = await _medianMs(() async {
        // Unmount so every sample is a fresh build, not an element-tree
        // diff that reuses the previous frame.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(host(TransactionRow(tile: tile)));
        await tester.pumpAndSettle();
      });
      expect(
        ms,
        lessThan(500),
        reason: 'median TransactionRow build took $ms ms',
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

      // Warm-up build (first frame of the ListView), then judge the median
      // of fresh builds (unmount inside the closure — see single-row test).
      await tester.pumpWidget(
        host(
          ListView.builder(
            itemCount: tiles.length,
            itemBuilder: (_, i) => TransactionRow(tile: tiles[i]),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final ms = await _medianMs(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          host(
            ListView.builder(
              itemCount: tiles.length,
              itemBuilder: (_, i) => TransactionRow(tile: tiles[i]),
            ),
          ),
        );
        await tester.pumpAndSettle();
      });
      expect(
        ms,
        lessThan(500),
        reason: 'median 100 TransactionRows built in $ms ms',
      );
    });
  });

  group('BalanceStrip build budget', () {
    testWidgets('strip builds under 200 ms', (tester) async {
      final summary = BalanceSummary(
        income: _usd(240000),
        expenses: _usd(155042),
      );

      // Warm-up then median of fresh builds (single-row test rationale).
      await tester.pumpWidget(host(BalanceStrip(summary: summary)));
      await tester.pumpAndSettle();
      final ms = await _medianMs(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(host(BalanceStrip(summary: summary)));
        await tester.pumpAndSettle();
      });
      expect(
        ms,
        lessThan(200),
        reason: 'median BalanceStrip build took $ms ms',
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

    test('watchMonth first emission at 10k rows under 1 s', () async {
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

      // Warm-up emission (first Drift stream + query plan), then median.
      final warmRows = await repo.watchMonth('2025-06').first;
      expect(warmRows, isNotEmpty);
      final ms = await _medianMs(() async {
        final rows = await repo.watchMonth('2025-06').first;
        expect(rows, isNotEmpty);
      });
      expect(
        ms,
        lessThan(1000),
        reason: 'median watchMonth at 10k took $ms ms',
      );
    });

    test('defaultAccount lookup under 100 ms', () async {
      await repo.ensureDefaults();

      // Warm-up lookup, then median.
      final warm = await repo.defaultAccount();
      expect(warm, isNotNull);
      final ms = await _medianMs(() async {
        final account = await repo.defaultAccount();
        expect(account, isNotNull);
      });
      expect(
        ms,
        lessThan(100),
        reason: 'median defaultAccount took $ms ms',
      );
    });
  });
}
