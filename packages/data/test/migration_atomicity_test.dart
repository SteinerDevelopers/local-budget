// Steiner Budget — migration atomicity test.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart' as raw_sqlite3;
import 'package:test/test.dart';

/// v7 is the repair pass: it DELETES user rows before it can build the
/// indexes that make those rows impossible. Until the upgrade was wrapped,
/// every statement autocommitted, so a failure halfway left the deletes on
/// disk while `user_version` still said 6 — and the next launch re-ran the
/// block against data the failed attempt had already cut up.
///
/// This test aborts the upgrade on purpose, in the middle, and asks the one
/// question that matters: is the store still what it was before we tried?
void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_mig_atomic');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// A v6-shaped store holding everything the v7 pass touches: two total
  /// budgets for one month, an orphan line item, and a payee split by case.
  Future<void> seedV6() async {
    final db = AppDatabase.openFile(path);
    final repo = LedgerRepository(db);
    final accountId = await repo.createAccount(
      name: 'Checking',
      currencyCode: 'USD',
    );
    await db.customStatement('DROP INDEX IF EXISTS budget_total_month_period');
    // The v7 expression index is what stops two spellings of one payee
    // coexisting, so it is the one to drop. It is an explicit index —
    // `merchant_name_key`, created at database.dart:78 over
    // `LOWER(TRIM(name))` — so DROP INDEX reaches it, which is exactly what the
    // next line does. (`migration_v7_test` dropped a `merchant_name_normalized`
    // for the opposite reason: a name invented in the test, invisible because
    // the statement was `IF EXISTS`. Corrected under #99; the implicit
    // autoindex behind `merchants.name`'s column-level UNIQUE is a different
    // object that no DROP INDEX reaches — measured, SQLite answers
    // `DROP INDEX sqlite_autoindex_merchants_1` with "index associated with
    // UNIQUE or PRIMARY KEY constraint cannot be dropped" — and that is not a
    // defect, it is what byte-for-byte uniqueness on the column is for.)
    await db.customStatement('DROP INDEX IF EXISTS merchant_name_key');
    for (final limit in [50000, 60000]) {
      await db.customStatement(
        'INSERT INTO budgets (year_month, limit_minor, currency_code, '
        'period_type) VALUES (?, ?, ?, ?)',
        ['2026-10', limit, 'USD', 'monthly'],
      );
    }
    final txId = await repo.addTransaction(
      accountId: accountId,
      date: DateTime.utc(2026, 10, 15),
      amount: Money(2500, Currency.resolve('USD')),
      source: TransactionSource.manual,
    );
    await db.customStatement(
      'INSERT INTO line_items (transaction_id, position, name, currency_code) '
      'VALUES (?, ?, ?, ?)',
      [txId, 0, 'Coffee', 'USD'],
    );
    await db.customStatement('DELETE FROM transactions WHERE id = ?', [txId]);
    // Two payees who are really one payee, each with a transaction of its
    // own. Raw SQL because `addTransaction` looks a merchant up by its
    // NORMALISED name and would silently reuse a single row — which is how a
    // fixture can end up claiming a case-duplicate it never created.
    for (final name in ['ACME Corp', 'acme corp']) {
      final tx = await repo.addTransaction(
        accountId: accountId,
        date: DateTime.utc(2026, 10, 2),
        amount: Money(2000, Currency.resolve('USD')),
        source: TransactionSource.manual,
      );
      await db.customStatement(
        'INSERT INTO merchants (name) VALUES (?)',
        [name],
      );
      await db.customStatement(
        'UPDATE transactions SET merchant_id = '
        '(SELECT id FROM merchants WHERE name = ?) WHERE id = ?',
        [name, tx],
      );
    }
    await db.close();

    // Rewind to the v6 shape and pin the version, as migration_v7_test does,
    // so the next open runs the v7 block again.
    final raw = raw_sqlite3.sqlite3.open(path);
    raw.execute('DROP INDEX IF EXISTS budget_total_month_period');
    raw.execute('DROP INDEX IF EXISTS merchant_name_key');
    raw.execute('PRAGMA user_version = 6');
    raw.dispose();
  }

  /// Read the store from OUTSIDE drift: after a failed open, the drift
  /// instance cannot be trusted to answer at all.
  Future<Map<String, int>> snapshot() async {
    final raw = raw_sqlite3.sqlite3.open(path);
    try {
      int count(String sql) => (raw.select(sql).first[0] as num).toInt();
      return {
        'version': count('PRAGMA user_version'),
        'totalBudgets': count(
          'SELECT COUNT(*) FROM budgets WHERE category_id IS NULL '
          "AND year_month = '2026-10'",
        ),
        'orphans': count(
          'SELECT COUNT(*) FROM line_items WHERE transaction_id NOT IN '
          '(SELECT id FROM transactions)',
        ),
        'merchants': count('SELECT COUNT(*) FROM merchants'),
        // Both payee transactions survive the merge — it repoints, it does
        // not discard. Counted so a future "cleanup" that deletes the loser's
        // transaction shows up here instead of quietly redefining what
        // `repointed` means.
        'transactions': count('SELECT COUNT(*) FROM transactions'),
        // How many transactions already sit on the payee the merge keeps:
        // one before it, both after. The repoint UPDATE is the statement
        // immediately before the DELETE this test blocks, so a half-committed
        // upgrade cannot hide behind a version number that was never written.
        'repointed': count(
          'SELECT COUNT(*) FROM transactions WHERE merchant_id = '
          '(SELECT MIN(id) FROM merchants)',
        ),
      };
    } finally {
      raw.dispose();
    }
  }

  test(
    'an upgrade aborted halfway leaves the store exactly as it was',
    () async {
      await seedV6();

      final before = await snapshot();
      expect(before, {
        'version': 6,
        'totalBudgets': 2,
        'orphans': 1,
        'merchants': 2,
        'transactions': 2,
        'repointed': 1,
      }, reason: 'the fixture is the broken v6 shape v7 repairs');

      // Sabotage step 3. The payee merge repoints transactions and THEN drops
      // the twins, so blocking that DELETE aborts the upgrade after the budget
      // dedupe (step 1) and the orphan sweep (step 2) have already run.
      var raw = raw_sqlite3.sqlite3.open(path);
      raw.execute(
        'CREATE TRIGGER test_sabotage BEFORE DELETE ON merchants BEGIN '
        "SELECT RAISE(ABORT, 'mid-migration failure'); END",
      );
      raw.dispose();

      final db = AppDatabase.openFile(path);
      Object? failure;
      try {
        await db.customSelect('SELECT 1').get();
      } catch (e) {
        failure = e;
      }
      try {
        await db.close();
      } catch (_) {
        // A database that never opened has nothing to close.
      }
      expect(
        '$failure',
        contains('mid-migration failure'),
        reason: 'the abort must happen where the test put it, not elsewhere',
      );

      // The claim under test: nothing the upgrade did before the abort
      // survived. Measured against the unwrapped migration, the same abort
      // reported {version: 6, totalBudgets: 1, orphans: 0, repointed: 2} —
      // the duplicate budget deleted, the orphan sweep applied and the payee
      // repoint committed, by an upgrade that then still called itself v6.
      expect(
        await snapshot(),
        before,
        reason: 'the abort rolls back all of it',
      );

      // And the same store still migrates cleanly once the blocker is gone:
      // rolling back is not the same as wedging the file.
      raw = raw_sqlite3.sqlite3.open(path);
      raw.execute('DROP TRIGGER test_sabotage');
      raw.dispose();

      final reopened = AppDatabase.openFile(path);
      addTearDown(reopened.close);
      expect(
        (await reopened.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        AppDatabase.kSchemaVersion,
      );
      expect(await snapshot(), {
        'version': AppDatabase.kSchemaVersion,
        'totalBudgets': 1,
        'orphans': 0,
        'merchants': 1,
        'transactions': 2,
        'repointed': 2,
      }, reason: 'the retry completes the repair it did not half-apply');
    },
  );

  test(
    'a create that dies halfway leaves no half-built store either',
    () async {
      // The other wrapped callback. Until now the onCreate wrap was verified by
      // reading it: every sabotage this file holds aims at onUpgrade, so
      // "a fresh install cannot be half-written" was a claim about a line of
      // source rather than a measured property of the store.
      //
      // Where the sabotage lands matters. onCreate is createAll() followed by
      // three raw indexes — tx_account_external, merchant_name_key,
      // budget_total_month_period (database.dart:96-103). Failing it on the
      // first object would leave an empty store whether or not the transaction
      // works, which proves nothing, so the collision is placed on the LAST
      // statement: a plain table squatting the index name means every table has
      // been created by the time the final statement hits a name that is taken.
      final planter = raw_sqlite3.sqlite3.open(path);
      planter.execute('CREATE TABLE budget_total_month_period (x INTEGER)');
      planter.dispose();

      final db = AppDatabase.openFile(path);
      // A failed first statement is what runs the migration; the handle it
      // leaves behind is not usable, and close on it is not part of this claim.
      addTearDown(() async {
        try {
          await db.close();
        } catch (_) {
          // expected shape of a database whose create never completed
        }
      });

      await expectLater(
        db.customSelect('SELECT * FROM transactions').get(),
        throwsA(
          predicate<Object>(
            (e) => '$e'.contains('budget_total_month_period'),
            'fails on the planted index name',
          ),
        ),
        reason:
            'the failure has to be the collision at the last statement. '
            'Measured shape: SqliteException(1) "there is already a table '
            'named budget_total_month_period". A bare `anything` matcher is '
            'also satisfied by an unrelated refusal to open the file, which '
            'would grade this test green while it tested nothing.',
      );

      // The store after a failed create: nothing of the ledger is there. Not
      // "most of it", and not tables-with-no-indexes — the tables, the two
      // indexes that ran before the collision, and the version pin all go
      // together or none of them is on disk.
      //
      // Which half does which work, because neither assertion is the claim on
      // its own: the pinned error above says the create died at the LAST
      // statement, this one says everything before it was undone. "Only the
      // planted table is on disk" does not by itself prove the wrap did it —
      // any failure early in createAll rolls back to the same empty picture —
      // so this test leans on its mutation probe rather than on its own shape.
      // With the `transaction(` wrapper removed from onCreate the expectation
      // below fails holding [accounts, budget_total_month_period, budgets,
      // categories, goals, line_items, merchants, recurring_rules, settings,
      // sqlite_sequence, transactions]: every table committed, the last index
      // missing. sqlite_sequence is the tell inside that list — the
      // AUTOINCREMENT tables create it implicitly, so seeing it means creates
      // actually ran and committed, not that they never happened.
      final after = raw_sqlite3.sqlite3.open(path);
      addTearDown(after.dispose);
      final surviving =
          after
              .select("SELECT name FROM sqlite_master WHERE type = 'table'")
              .map((r) => r['name'] as String)
              .toList()
            ..sort();
      expect(
        surviving,
        ['budget_total_month_period'],
        reason:
            'only the planted table may survive a create that was rolled '
            'back; what was on disk: $surviving',
      );

      // And the file is not wedged: remove the squatter and the very same path
      // installs cleanly, which is the difference between a rollback and a
      // store the user can never open again.
      final raw = raw_sqlite3.sqlite3.open(path);
      raw.execute('DROP TABLE budget_total_month_period');
      raw.dispose();
      final reopened = AppDatabase.openFile(path);
      addTearDown(reopened.close);
      expect(
        (await reopened.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        AppDatabase.kSchemaVersion,
      );
      expect(
        await reopened.customSelect('SELECT * FROM transactions').get(),
        isEmpty,
        reason: 'a clean install, not a resurrected half one',
      );
    },
  );
}
