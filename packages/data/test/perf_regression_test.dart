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

import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart' show NativeDatabase;
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

/// Hardening #23: perf regression floor for the ledger month page. A
/// local-first budget app never prunes history, so the month query must
/// stay index-backed as the table grows — this test is the tripwire if a
/// future change drops the index or rewrites watchMonth into a scan+sort.
void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );
  late AppDatabase db;
  late LedgerRepository repo;

  setUp(() {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
  });
  tearDown(() => db.close());

  test('upgrade from schema v2 adds tx_date (dev installs survive)', () async {
    final path =
        '${Directory.systemTemp.createTempSync('budget_v2').path}/ledger.db';
    // A v3 database, forcibly rewound to the v2 state (index gone,
    // user_version 2 — every other v2 element already matches).
    final db1 = AppDatabase.openFile(path);
    await db1.customStatement('DROP INDEX tx_date');
    await db1.customStatement('PRAGMA user_version = 2');
    await db1.close();

    // Reopen exactly like the app after an app update: onUpgrade must fire.
    final db2 = AppDatabase(NativeDatabase(File(path)));
    addTearDown(db2.close);
    final indexes = await db2
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'tx_date'",
        )
        .get();
    expect(indexes, hasLength(1));
  });

  test('EXPLAIN: month range query uses the tx_date index', () async {
    // Mirrors the SQL drift issues for watchMonth's WHERE/ORDER BY (join
    // omitted — the plan for the driving table is what matters here).
    final rows = await db
        .customSelect(
          'EXPLAIN QUERY PLAN SELECT * FROM transactions '
          'WHERE date_days BETWEEN ? AND ? ORDER BY date_days DESC, id DESC',
          variables: [Variable.withInt(20400), Variable.withInt(20431)],
        )
        .get();
    final plan = rows.map((r) => '${r.data['detail']}').join('\n');
    expect(plan, contains('tx_date'));
    expect(plan, isNot(contains('USE TEMP B-TABLE')));
  });

  test(
    '5,000-transaction month page: seed + first emission within budget',
    () async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();

      // 5k rows spread over Jan–Jun 2026 (~28/day), March fully covered.
      final day0 = DateTime.utc(2026);
      final watch = Stopwatch()..start();
      await db.batch((b) {
        b.insertAll(
          db.transactions,
          List.generate(5000, (i) {
            final day = day0.add(Duration(days: i % 181));
            return TransactionsCompanion.insert(
              accountId: account.id,
              dateDays: epochDayOf(day),
              amountMinor: 100 + (i % 9000),
              currencyCode: 'USD',
              source: TransactionSource.manual,
            );
          }),
        );
      });
      watch.stop();
      // Batched insert of the whole corpus: generous 5 s CI budget.
      expect(
        watch.elapsedMilliseconds,
        lessThan(5000),
        reason: 'seeding 5k rows took ${watch.elapsedMilliseconds} ms',
      );

      // First reactive emission = full query + projection mapping.
      watch
        ..reset()
        ..start();
      final march = await repo.watchMonth('2026-03').first;
      watch.stop();
      // 5000 = 27 full 181-day cycles + 113 head days; March (day-of-range
      // 59..89) sits inside the head, so all 31 days carry 28 rows each.
      expect(march.length, 31 * 28);
      expect(
        watch.elapsedMilliseconds,
        lessThan(2000),
        reason: 'watchMonth mapped in ${watch.elapsedMilliseconds} ms',
      );
    },
  );

  // ---- Expanded performance benchmarks ----

  group('Scale benchmarks', () {
    test('50,000-transaction bulk insert within 10 s', () async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();
      final day0 = DateTime.utc(2024);

      final watch = Stopwatch()..start();
      await db.batch((b) {
        b.insertAll(
          db.transactions,
          List.generate(50000, (i) {
            final day = day0.add(Duration(days: i % 730)); // ~2 years
            return TransactionsCompanion.insert(
              accountId: account.id,
              dateDays: epochDayOf(day),
              amountMinor: 50 + (i % 50000),
              currencyCode: 'USD',
              source: TransactionSource.manual,
            );
          }),
        );
      });
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(10000),
        reason: 'seeding 50k rows took ${watch.elapsedMilliseconds} ms',
      );

      // Verify count.
      final count = await db
          .customSelect('SELECT COUNT(*) AS c FROM transactions')
          .get()
          .then((rows) => rows.first.data['c'] as int);
      expect(count, 50000);
    });

    test('month query at 50k scale stays under 3 s', () async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();
      final day0 = DateTime.utc(2024);

      // Seed 50k rows spanning 2 years.
      await db.batch((b) {
        b.insertAll(
          db.transactions,
          List.generate(50000, (i) {
            final day = day0.add(Duration(days: i % 730));
            return TransactionsCompanion.insert(
              accountId: account.id,
              dateDays: epochDayOf(day),
              amountMinor: 50 + (i % 50000),
              currencyCode: 'USD',
              source: TransactionSource.manual,
            );
          }),
        );
      });

      // Query a single month from the middle of the range.
      final watch = Stopwatch()..start();
      final rows = await repo.watchMonth('2025-01').first;
      watch.stop();
      expect(rows, isNotEmpty);
      expect(
        watch.elapsedMilliseconds,
        lessThan(3000),
        reason: 'watchMonth at 50k scale took ${watch.elapsedMilliseconds} ms',
      );
    });

    test('addTransaction latency: 1,000 sequential inserts under 2 s', () async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();
      final food = await repo.addCategory('Food');

      final watch = Stopwatch()..start();
      for (var i = 0; i < 1000; i++) {
        await repo.addTransaction(
          accountId: account.id,
          // ignore: avoid_redundant_argument_values — computed expression, not a literal default
          date: DateTime(2026, 1, 1).add(Duration(days: i % 365)),
          amount: Money(100 + i, Currency.resolve('USD')),
          source: TransactionSource.manual,
          categoryId: food,
        );
      }
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(2000),
        reason:
            '1,000 sequential addTransaction took ${watch.elapsedMilliseconds} ms',
      );
    });

    test('category listing at 500 categories under 500 ms', () async {
      await repo.ensureDefaults();
      final watch = Stopwatch()..start();
      for (var i = 0; i < 500; i++) {
        await repo.addCategory('Cat $i');
      }
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(500),
        reason: 'adding 500 categories took ${watch.elapsedMilliseconds} ms',
      );

      final cats = await repo.categories();
      expect(cats.length, greaterThanOrEqualTo(501)); // + default Food etc.

      final readWatch = Stopwatch()..start();
      await repo.categories();
      readWatch.stop();
      expect(
        readWatch.elapsedMilliseconds,
        lessThan(500),
        reason:
            'reading 500 categories took ${readWatch.elapsedMilliseconds} ms',
      );
    });

    test('EXPLAIN at 50k: month query still uses tx_date index', () async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();
      final day0 = DateTime.utc(2024);

      await db.batch((b) {
        b.insertAll(
          db.transactions,
          List.generate(50000, (i) {
            final day = day0.add(Duration(days: i % 730));
            return TransactionsCompanion.insert(
              accountId: account.id,
              dateDays: epochDayOf(day),
              amountMinor: 50 + (i % 50000),
              currencyCode: 'USD',
              source: TransactionSource.manual,
            );
          }),
        );
      });

      final rows = await db
          .customSelect(
            'EXPLAIN QUERY PLAN SELECT * FROM transactions '
            'WHERE date_days BETWEEN ? AND ? ORDER BY date_days DESC, id DESC',
            variables: [Variable.withInt(20400), Variable.withInt(20431)],
          )
          .get();
      final plan = rows.map((r) => '${r.data['detail']}').join('\n');
      expect(plan, contains('tx_date'));
      expect(plan, isNot(contains('USE TEMP B-TABLE')));
    });
  });

  group('Write amplification benchmarks', () {
    test('100 concurrent-style batched inserts complete under 1 s', () async {
      await repo.ensureDefaults();
      final account = await repo.defaultAccount();

      // Simulate the pattern the app uses: rapid-fire adds from the keypad.
      final watch = Stopwatch()..start();
      await db.batch((b) {
        for (var i = 0; i < 100; i++) {
          b.insert(
            db.transactions,
            TransactionsCompanion.insert(
              accountId: account.id,
              dateDays: epochDayOf(DateTime(2026, 6, 15)),
              amountMinor: 1000 + i,
              currencyCode: 'USD',
              source: TransactionSource.manual,
            ),
          );
        }
      });
      watch.stop();
      expect(
        watch.elapsedMilliseconds,
        lessThan(1000),
        reason: 'batched 100 inserts took ${watch.elapsedMilliseconds} ms',
      );
    });

    test('budget set + read round-trip under 200 ms', () async {
      await repo.ensureDefaults();
      final food = await repo.addCategory('Food');
      const ym = '2026-06';

      final watch = Stopwatch()..start();
      await repo.setBudget(
        categoryId: food,
        yearMonth: ym,
        limitMinor: 50000,
        currencyCode: 'USD',
      );
      // Read it back via the snapshot path.
      final rows = await db
          .customSelect(
            'SELECT * FROM budgets WHERE year_month = ? AND category_id = ?',
            variables: [Variable.withString(ym), Variable.withInt(food)],
          )
          .get();
      watch.stop();
      expect(rows, hasLength(1));
      expect(
        watch.elapsedMilliseconds,
        lessThan(200),
        reason: 'budget set+read took ${watch.elapsedMilliseconds} ms',
      );
    });
  });
}
