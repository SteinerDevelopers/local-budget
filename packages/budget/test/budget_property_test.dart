// Steiner Budget — property-based tests for budget engine.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:math';

import 'package:budget/budget.dart';
import 'package:test/test.dart';

void main() {
  final rng = Random.secure();

  group('Budget engine properties', () {
    test('spentIn never returns negative for expense-only transactions', () {
      for (var i = 0; i < 100; i++) {
        final period = BudgetPeriod(
          BudgetPeriodType.monthly,
          DateTime.utc(2026, 10, 15),
        );
        final txs = List.generate(
          rng.nextInt(20),
          (_) => EngineTx(
            dateDays: period.startDay + rng.nextInt(30),
            baseAmountMinor: rng.nextInt(10000),
            categoryId: 1,
          ),
        );
        final spent = BudgetEngine().spentIn(period, txs);
        expect(spent, greaterThanOrEqualTo(0));
      }
    });

    test('statusFor remaining is effectiveLimit minus spent', () {
      for (var i = 0; i < 50; i++) {
        final period = BudgetPeriod(
          BudgetPeriodType.monthly,
          DateTime.utc(2026, 10, 15),
        );
        final limit = rng.nextInt(100000);
        final row = BudgetRow(
          categoryId: 1,
          yearMonth: '2026-10',
          type: BudgetPeriodType.monthly,
          limitMinor: limit,
        );
        final txs = List.generate(
          rng.nextInt(10),
          (_) => EngineTx(
            dateDays: period.startDay + rng.nextInt(30),
            baseAmountMinor: rng.nextInt(5000),
            categoryId: 1,
          ),
        );
        final engine = BudgetEngine();
        final status = engine.statusFor(
          period: period,
          row: row,
          rowFor: (_) => row,
          transactions: txs,
        );
        expect(
          status.remainingMinor,
          status.effectiveLimitMinor - status.spentMinor,
        );
      }
    });

    test('rollover off means carry is always zero', () {
      final period = BudgetPeriod(
        BudgetPeriodType.monthly,
        DateTime.utc(2026, 10, 15),
      );
      const row = BudgetRow(
        categoryId: 1,
        yearMonth: '2026-10',
        type: BudgetPeriodType.monthly,
        limitMinor: 10000,
      );
      final engine = BudgetEngine();
      final status = engine.statusFor(
        period: period,
        row: row,
        rowFor: (_) => null,
        transactions: const [],
      );
      expect(status.carryMinor, 0);
    });

    test('isOverspent is true exactly when spent > effectiveLimit', () {
      for (var i = 0; i < 50; i++) {
        final period = BudgetPeriod(
          BudgetPeriodType.monthly,
          DateTime.utc(2026, 10, 15),
        );
        final limit = rng.nextInt(10000);
        final row = BudgetRow(
          categoryId: 1,
          yearMonth: '2026-10',
          type: BudgetPeriodType.monthly,
          limitMinor: limit,
        );
        final txs = [
          EngineTx(
            dateDays: period.startDay + 5,
            baseAmountMinor: rng.nextInt(20000),
            categoryId: 1,
          ),
        ];
        final engine = BudgetEngine();
        final status = engine.statusFor(
          period: period,
          row: row,
          rowFor: (_) => row,
          transactions: txs,
        );
        expect(
          status.isOverspent,
          status.spentMinor > status.effectiveLimitMinor,
        );
      }
    });
  });
}
