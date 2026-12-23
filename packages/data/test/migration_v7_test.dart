// Steiner Budget — migration v7 repair pass test.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart' as raw_sqlite3;
import 'package:test/test.dart';

/// v7 is the repair pass: total-budget dedupe + partial unique index,
/// orphan line_items sweep, payee case-merge + normalised unique index.
void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_mig_v7');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test(
    'v6 install with duplicate total budgets, orphan line items, and case-duplicate payees upgrades cleanly to v7',
    () async {
      // Create a current install with real data...
      final db1 = AppDatabase.openFile(path);
      final repo1 = LedgerRepository(db1);
      final accountId = await repo1.createAccount(
        name: 'Checking',
        currencyCode: 'USD',
      );

      // Drop the v7 indexes so we can insert v6-shape data.
      await db1.customStatement(
        'DROP INDEX IF EXISTS budget_total_month_period',
      );
      await db1.customStatement(
        'DROP INDEX IF EXISTS merchant_name_normalized',
      );

      // Duplicate total budget (category_id IS NULL) — v6 allowed this.
      await db1.customStatement(
        'INSERT INTO budgets (year_month, limit_minor, currency_code, period_type) '
        'VALUES (?, ?, ?, ?)',
        ['2026-10', 50000, 'USD', 'monthly'],
      );
      await db1.customStatement(
        'INSERT INTO budgets (year_month, limit_minor, currency_code, period_type) '
        'VALUES (?, ?, ?, ?)',
        ['2026-10', 60000, 'USD', 'monthly'],
      );

      // Transaction with line item, then orphan it.
      final txId = await repo1.addTransaction(
        accountId: accountId,
        date: DateTime.utc(2026, 10, 15),
        amount: Money(2500, Currency.resolve('USD')),
        source: TransactionSource.manual,
      );
      await db1.customStatement(
        'INSERT INTO line_items (transaction_id, position, name, currency_code) '
        'VALUES (?, ?, ?, ?)',
        [txId, 0, 'Coffee', 'USD'],
      );
      await db1.customStatement('DELETE FROM transactions WHERE id = ?', [
        txId,
      ]);

      // Case-duplicate payees — v6 had no normalised index.
      await repo1.addTransaction(
        accountId: accountId,
        date: DateTime.utc(2026, 10),
        amount: Money(1000, Currency.resolve('USD')),
        source: TransactionSource.manual,
        merchant: 'ACME Corp',
      );
      await repo1.addTransaction(
        accountId: accountId,
        date: DateTime.utc(2026, 10, 2),
        amount: Money(2000, Currency.resolve('USD')),
        source: TransactionSource.manual,
        merchant: 'acme corp',
      );

      await db1.close();

      // Rewind to v6 shape: drop indexes, pin user_version.
      final raw = raw_sqlite3.sqlite3.open(path);
      raw.execute('DROP INDEX IF EXISTS budget_total_month_period');
      raw.execute('DROP INDEX IF EXISTS merchant_name_normalized');
      raw.execute('PRAGMA user_version = 6');
      raw.dispose();

      // Open again — triggers v7 migration.
      final db2 = AppDatabase.openFile(path);
      addTearDown(db2.close);

      expect(
        (await db2.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        AppDatabase.kSchemaVersion,
      );

      // Total budgets collapsed to one.
      final totalBudgets = await db2
          .customSelect(
            'SELECT * FROM budgets WHERE category_id IS NULL AND year_month = ? '
            'AND period_type = ?',
            variables: [
              const Variable<String>('2026-10'),
              const Variable<String>('monthly'),
            ],
          )
          .get();
      expect(totalBudgets, hasLength(1));
      // The newest row (higher id) should be kept.
      expect(totalBudgets.single.data['limit_minor'], 60000);

      // Orphan line items swept.
      final orphans = await db2
          .customSelect(
            'SELECT * FROM line_items WHERE transaction_id NOT IN '
            '(SELECT id FROM transactions)',
          )
          .get();
      expect(orphans, isEmpty);

      // Case-duplicate payees merged.
      final merchants = await db2.select(db2.merchants).get();
      final acmeMerchants = merchants.where(
        (m) => m.name.toLowerCase().trim() == 'acme corp',
      );
      expect(acmeMerchants, hasLength(1));

      // v7 indexes exist.
      final idx1 = await db2
          .customSelect(
            "SELECT sql FROM sqlite_master WHERE type = 'index' "
            "AND name = 'budget_total_month_period'",
          )
          .get();
      expect(idx1, hasLength(1));

      final idx2 = await db2
          .customSelect(
            "SELECT sql FROM sqlite_master WHERE type = 'index' "
            "AND name = 'merchant_name_key'",
          )
          .get();
      expect(idx2, hasLength(1));
    },
  );

  test('v7 migration is idempotent', () async {
    final db1 = AppDatabase.openFile(path);
    await db1.customSelect('PRAGMA user_version').getSingle();
    await db1.close();
    final raw = raw_sqlite3.sqlite3.open(path);
    raw.execute('PRAGMA user_version = 6');
    raw.dispose();
    final db2 = AppDatabase.openFile(path);
    addTearDown(db2.close);
    expect(
      (await db2.customSelect('PRAGMA user_version').getSingle())
          .data['user_version'],
      AppDatabase.kSchemaVersion,
    );
  });
}
