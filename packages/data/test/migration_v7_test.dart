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

      // The chain this test closes, link by link: the indexes exist on a fresh
      // install, they are genuinely gone before the upgrade runs, and the v7
      // step puts them back. Only the middle link was missing, and its absence
      // is what let a wrong identifier survive (#99): this second drop named
      // `merchant_name_normalized`, which is not an index this schema defines —
      // the real name is `merchant_name_key` (`database.dart:78`) — and
      // `IF EXISTS` turns a wrong name into a silent no-op instead of an error.
      // The "v7 recreates the merchant index" expectation at the end of this
      // test had been passing on an index that never left.
      Future<Set<String>> v7Indexes() async =>
          (await db1
                  .customSelect(
                    "SELECT name FROM sqlite_master WHERE type = 'index' "
                    "AND name IN ('budget_total_month_period', "
                    "'merchant_name_key')",
                  )
                  .get())
              .map((r) => r.data['name'] as String)
              .toSet();

      expect(
        await v7Indexes(),
        {'budget_total_month_period', 'merchant_name_key'},
        reason:
            'a fresh v8 install defines both indexes, so the drops below '
            'have something to remove',
      );

      // Drop them so we can insert v6-shape data. This rewind is not the v6
      // fixture (`test/utils/schema_v6.dart` + `schema_v6_fixture_test.dart`)
      // duplicated: dropping the indexes proves the v7 step *recreates* them,
      // which is a claim about the migration's plumbing, and the pinned store
      // proves a real v6 file reaches a current install with the right rows per
      // record, which is a claim about its data. Consolidating one into the
      // other silently loses whichever proof is not restated here.
      await db1.customStatement(
        'DROP INDEX IF EXISTS budget_total_month_period',
      );
      await db1.customStatement('DROP INDEX IF EXISTS merchant_name_key');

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
      //
      // Built with raw SQL, and this is the reason it has to be: both rows go
      // through `findOrCreateMerchant`, which matches on the NORMALISED name,
      // so calling `addTransaction` with 'ACME Corp' and then 'acme corp' — as
      // this fixture used to — reuses one row and leaves the test claiming a
      // case-duplicate it never created. The merge expectation at the end was
      // satisfied by a store that had held a single payee from the start (#99).
      for (final name in ['ACME Corp', 'acme corp']) {
        final twinTx = await repo1.addTransaction(
          accountId: accountId,
          date: DateTime.utc(2026, 10, 2),
          amount: Money(1000, Currency.resolve('USD')),
          source: TransactionSource.manual,
        );
        await db1.customStatement(
          'INSERT INTO merchants (name) VALUES (?)',
          [name],
        );
        await db1.customStatement(
          'UPDATE transactions SET merchant_id = '
          '(SELECT id FROM merchants WHERE name = ?) WHERE id = ?',
          [name, twinTx],
        );
      }

      await db1.close();

      // Rewind to v6 shape: drop indexes, pin user_version.
      final raw = raw_sqlite3.sqlite3.open(path);
      raw.execute('DROP INDEX IF EXISTS budget_total_month_period');
      raw.execute('DROP INDEX IF EXISTS merchant_name_key');
      raw.execute('PRAGMA user_version = 6');
      // The rewind has to be observed, not just performed. The two "v7
      // recreated the index" expectations further down are worth nothing unless
      // the indexes were genuinely absent at this point, and that is precisely
      // the check whose absence let the wrong identifier survive (#99): a
      // `DROP ... IF EXISTS` against a name the schema never had is
      // indistinguishable, in output and in effect, from a drop that worked.
      expect(
        raw
            .select(
              "SELECT name FROM sqlite_master WHERE type = 'index' "
              "AND name IN ('budget_total_month_period', 'merchant_name_key')",
            )
            .map((r) => r['name'])
            .toList(),
        isEmpty,
        reason:
            'both v7 indexes must be gone before the migration runs, or '
            'the recreate assertions below pass on an untouched store',
      );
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

      // Case-duplicate payees merged — and merged in the direction the step
      // promises, not merely reduced to one row by luck.
      final merchants = await db2.select(db2.merchants).get();
      final acmeMerchants = merchants.where(
        (m) => LedgerRepository.merchantKey(m.name) == 'acme corp',
      );
      expect(acmeMerchants, hasLength(1));
      final survivor = acmeMerchants.single;
      expect(
        survivor.name,
        'ACME Corp',
        reason:
            'the step keeps the oldest row of a case group and drops the '
            'twins, so the row that survives is the one written first',
      );
      final repointed = await db2
          .customSelect(
            'SELECT * FROM transactions WHERE merchant_id = ?',
            variables: [Variable<int>(survivor.id)],
          )
          .get();
      expect(
        repointed,
        hasLength(2),
        reason:
            'merging payees must not lose either purchase: both rows have '
            'to arrive on the surviving payee, not be deleted with the twin',
      );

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
