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

// The v7 repair pass (review 2026-12-12, findings C, E, O, P). Each case here
// builds the *damaged* database first — raw inserts, then `PRAGMA
// user_version = 6`, then a normal open — because a test that only exercises
// the new code path says nothing about the rows a real device is holding
// today. Owner ruling 2026-12-12: a few users right now, so a repair
// migration that rewrites history is acceptable.
import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  // SQLite resolves as `libsqlite3.so.0` in the CI image and not as the default
  // `libsqlite3.so`; every file that opens a database has to set this in its own
  // isolate. Pipeline 1154 job data-test: five files did not, and the whole tier
  // went red on the runner while the same suite was green on a box that happens
  // to ship both names — which is the kind of bug that only CI can catch, and
  // the reason the fix is the stanza and not an excuse.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final usd = Currency.resolve('USD');
  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('repo_repair');
    path = '${tmp.path}/ledger.db';
  });
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  AppDatabase open() => AppDatabase.openFile(path);

  Future<int> accountOf(LedgerRepository repo) =>
      repo.createAccount(name: 'Cash', currencyCode: 'USD');

  /// drift migrates lazily on first access; this forces it.
  Future<void> forceMigration(AppDatabase db) async {
    await db.customSelect('SELECT COUNT(*) AS n FROM transactions').get();
  }

  /// Rewinds the file to v6 so the next open runs the v7 repair step, exactly
  /// as an upgrade does on a device.
  void rewindToV6(void Function(Database raw) damage) {
    final raw = sqlite3.open(path);
    damage(raw);
    raw.execute('PRAGMA user_version = 6');
    raw.dispose();
  }

  group('undo keeps bank provenance (finding C)', () {
    test(
      'restoreEntry re-inserts external_id so re-import is still refused',
      () async {
        final db = open();
        final repo = LedgerRepository(db);
        addTearDown(db.close);
        final account = await accountOf(repo);

        final id = await repo.addTransaction(
          accountId: account,
          date: DateTime.utc(2026, 10, 9),
          amount: Money(-1250, usd),
          source: TransactionSource.statementImport,
          externalId: 'FITID-1',
        );

        final deleted = await repo.deleteEntry(id);
        expect(deleted?.entry.externalId, 'FITID-1');
        await repo.restoreEntry(deleted!);

        // The whole point of the FITID: an undo must not silently disarm the
        // partial unique index that makes the next import of the same statement
        // idempotent. Before this fix the column came back NULL, so importing
        // that statement again added a second copy of a row the user could see.
        final row = await (db.select(
          db.transactions,
        )..where((t) => t.id.equals(id))).getSingle();
        expect(row.externalId, 'FITID-1');

        final copies = await db
            .customSelect(
              'SELECT COUNT(*) AS n FROM transactions WHERE external_id = ?',
              variables: [const Variable<String>('FITID-1')],
            )
            .get();
        expect(copies.first.data['n'], 1);
      },
    );
  });

  group('one payee per name (finding O)', () {
    test('lookups match whatever the typing was', () async {
      final db = open();
      final repo = LedgerRepository(db);
      addTearDown(db.close);
      final first = await repo.findOrCreateMerchant("Trader Joe's");
      expect(await repo.findOrCreateMerchant("trader joe's"), first);
      expect(await repo.findOrCreateMerchant("  TRADER JOE'S  "), first);

      final rows = await db.select(db.merchants).get();
      expect(rows, hasLength(1));
      // The first spelling the user typed is the one the autocomplete keeps.
      expect(rows.single.name, "Trader Joe's");
    });

    test('v7 merges the case twins the old uniqueness allowed', () async {
      final db = open();
      final repo = LedgerRepository(db);
      final account = await accountOf(repo);
      final kept = await repo.findOrCreateMerchant('Acme');
      await repo.addTransaction(
        accountId: account,
        date: DateTime.utc(2026, 10, 9),
        amount: Money(-100, usd),
        source: TransactionSource.manual,
        merchant: 'Acme',
      );
      await db.close();

      // The pre-fix shape, built by hand — the repository can no longer make
      // it, which is the fix. Importers passed the payee text through
      // findOrCreateMerchant, whose match was exact bytes, so 'ACME' from a
      // second statement became a second payee carrying its own transactions.
      rewindToV6((raw) {
        // A pre-v7 file has no normalised-name index; without dropping it the
        // damage cannot even be created.
        raw.execute('DROP INDEX IF EXISTS merchant_name_key');
        raw.execute("INSERT INTO merchants (name) VALUES ('ACME')");
        final twin = raw.lastInsertRowId;
        raw.execute(
          'INSERT INTO transactions (account_id, date_days, amount_minor, '
          'currency_code, source, merchant_id) VALUES (?, 20600, -100, '
          "'USD', 'manual', ?)",
          [account, twin],
        );
      });

      final back = open();
      addTearDown(back.close);
      await forceMigration(back);

      final merchants = await back.select(back.merchants).get();
      expect(merchants.map((m) => m.name), ['Acme']);
      final refs = await back
          .customSelect(
            'SELECT COUNT(*) AS n FROM transactions WHERE merchant_id = ?',
            variables: [Variable<int>(kept)],
          )
          .get();
      expect(refs.first.data['n'], 2, reason: 'both rows repointed, none lost');

      // And the shape is now impossible, not merely discouraged.
      expect(
        () => back.customStatement(
          "INSERT INTO merchants (name) VALUES ('acme')",
        ),
        throwsA(isA<SqliteException>()),
      );
    });
  });

  group('the payee fold matches the store (review lane BLOCK)', () {
    test('a shouting non-ASCII payee is found, not conflicted', () async {
      // The measured repro: Dart's toLowerCase() folded 'MÜLLER GMBH' to
      // 'müller gmbh' while SQLite's LOWER keeps the capital umlaut, so the
      // lookup missed its own index, the INSERT hit the UNIQUE conflict, the
      // recovery lookup missed the same way, and the save threw.
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      final first = await repo.findOrCreateMerchant('MÜLLER GMBH');
      final again = await repo.findOrCreateMerchant('MÜLLER GMBH');
      expect(again, first);
      expect(await db.select(db.merchants).get(), hasLength(1));
    });

    test('two purchases at the same non-ASCII payee both import', () async {
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      final account = await accountOf(repo);
      for (final day in [2, 5]) {
        await repo.addTransaction(
          accountId: account,
          date: DateTime.utc(2026, 11, day),
          amount: Money(-100 - day, usd),
          source: TransactionSource.statementImport,
          merchant: 'MÜLLER GMBH',
        );
      }
      expect(await db.select(db.transactions).get(), hasLength(2));
    });

    test('ASCII case twins are one payee, non-ASCII ones are not', () async {
      // Documents the limit as behaviour rather than letting it be a surprise:
      // the store's collation folds A–Z only, and the helper, the index and
      // the migration all fold exactly that way.
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      expect(
        await repo.findOrCreateMerchant('acme'),
        await repo.findOrCreateMerchant('ACME'),
      );
      final a = await repo.findOrCreateMerchant('MÜLLER GMBH');
      final b = await repo.findOrCreateMerchant('Müller GmbH');
      expect(a, isNot(b));
    });
  });

  group('deletes stop manufacturing orphans (review lane MAJOR)', () {
    test('deleting a transaction takes its item lines', () async {
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      final account = await accountOf(repo);
      final id = await repo.addTransaction(
        accountId: account,
        date: DateTime.utc(2026, 10, 9),
        amount: Money(-300, usd),
        source: TransactionSource.manual,
      );
      await db
          .into(db.lineItems)
          .insert(
            LineItemsCompanion.insert(
              transactionId: id,
              name: 'Milk',
              position: const Value(0),
              currencyCode: 'USD',
            ),
          );

      await repo.deleteEntry(id);

      // The point is not just tidiness: the integrity probe reports orphans,
      // and a delete that left them behind would have the app flagging its own
      // behaviour on the next boot.
      expect(await db.select(db.lineItems).get(), isEmpty);
      final report = await DbIntegrity.check(db);
      expect(
        report.problems.any(
          (p) => p.contains('line items with no transaction'),
        ),
        isFalse,
      );
    });
  });

  group('undo behind a SnackBar cannot throw (review lane MINOR)', () {
    test('undo after a re-import is a no-op, not a UNIQUE crash', () async {
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      final account = await accountOf(repo);
      final id = await repo.addTransaction(
        accountId: account,
        date: DateTime.utc(2026, 10, 9),
        amount: Money(-1250, usd),
        source: TransactionSource.statementImport,
        externalId: 'FIT-77',
      );
      final deleted = await repo.deleteEntry(id);
      // The statement arrives again while the SnackBar is still open.
      await repo.addTransaction(
        accountId: account,
        date: DateTime.utc(2026, 10, 9),
        amount: Money(-1250, usd),
        source: TransactionSource.statementImport,
        externalId: 'FIT-77',
      );

      await expectLater(repo.restoreEntry(deleted!), completes);
      expect(await db.select(db.transactions).get(), hasLength(1));
    });
  });

  group('orphan line items are swept (finding P)', () {
    test('v7 removes items whose transaction no longer exists', () async {
      final db = open();
      final repo = LedgerRepository(db);
      final account = await accountOf(repo);
      final id = await repo.addTransaction(
        accountId: account,
        date: DateTime.utc(2026, 10, 9),
        amount: Money(-100, usd),
        source: TransactionSource.manual,
      );
      // `deleteEntry` removes the transaction and nothing cascades — drift
      // declares no foreign keys — so the item outlived its own row and kept
      // being counted by every per-item aggregate.
      await db.customStatement(
        'INSERT INTO line_items (transaction_id, position, name, '
        "quantity, unit_price_minor, currency_code) VALUES (?, 0, 'Milk', "
        '1.0, 100, ?)',
        [id, 'USD'],
      );
      // `deleteEntry` cascades now, so the orphan the migration is for cannot
      // be manufactured through the repository any more — it is planted the way
      // an old store holds it: the row gone, the item left behind.
      await db.customStatement('DELETE FROM transactions WHERE id = ?', [id]);
      final before = await db.select(db.lineItems).get();
      expect(before, hasLength(1), reason: 'the damage exists pre-repair');
      await db.close();

      rewindToV6((raw) {
        raw.execute(
          'INSERT INTO line_items (transaction_id, position, name, quantity, '
          "unit_price_minor, currency_code) VALUES (9999, 0, 'Ghost', 1.0, "
          "100, 'USD')",
        );
      });

      final back = open();
      addTearDown(back.close);
      await forceMigration(back);
      expect(await back.select(back.lineItems).get(), isEmpty);
    });
  });

  group('one total budget per month (finding E)', () {
    test(
      'v7 collapses duplicates and the index keeps them collapsed',
      () async {
        final db = open();
        await forceMigration(db);
        await db.close();

        // The damaged shape: two total budgets for one month. The v4 index
        // listed category_id and SQLite treats NULL as distinct, so nothing
        // ever stopped this, and `budgetFor`'s getSingleOrNull threw StateError
        // — blanking the whole budget sheet on open.
        rewindToV6((raw) {
          raw.execute('DROP INDEX IF EXISTS budget_total_month_period');
          for (final limit in [1000, 2000]) {
            raw.execute(
              'INSERT INTO budgets (category_id, year_month, limit_minor, '
              "currency_code, period_type) VALUES (NULL, '2026-11', ?, "
              "'USD', 'monthly')",
              [limit],
            );
          }
        });

        final back = open();
        addTearDown(back.close);
        final repo = LedgerRepository(back);

        final budget = await repo.budgetFor(yearMonth: '2026-11');
        expect(budget, isNotNull);
        // The newest write is what the user last asked for.
        expect(budget!.limitMinor, 2000);
        final rows = await back.select(back.budgets).get();
        expect(rows, hasLength(1));

        expect(
          () => back.customStatement(
            'INSERT INTO budgets (category_id, year_month, limit_minor, '
            "currency_code, period_type) VALUES (NULL, '2026-11', 500, 'USD', "
            "'monthly')",
          ),
          throwsA(isA<SqliteException>()),
        );
      },
    );

    test('two concurrent saves produce one row, not two', () async {
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      // The pre-fix read-then-write had no transaction; both saves saw "no
      // row" and both inserted.
      await Future.wait([
        repo.setBudget(
          yearMonth: '2026-12',
          limitMinor: 111,
          currencyCode: 'USD',
        ),
        repo.setBudget(
          yearMonth: '2026-12',
          limitMinor: 222,
          currencyCode: 'USD',
        ),
      ]);
      expect(await db.select(db.budgets).get(), hasLength(1));
      final saved = await repo.budgetFor(yearMonth: '2026-12');
      expect(saved!.limitMinor, anyOf(111, 222));
    });
  });

  group('integrity report sees the orphans the pragma cannot (finding E16)', () {
    test('a line item with no transaction is reported', () async {
      final db = open();
      addTearDown(db.close);
      await forceMigration(db);
      await db.customStatement(
        'INSERT INTO line_items (transaction_id, position, name, quantity, '
        "unit_price_minor, currency_code) VALUES (4242, 0, 'Ghost', 1.0, 100, "
        "'USD')",
      );

      final report = await DbIntegrity.check(db);
      expect(report.ok, isFalse);
      expect(
        report.problems.any(
          (p) => p.contains('line items with no transaction'),
        ),
        isTrue,
        reason: 'no FK constraint exists to report this; the probe must',
      );
      expect(report.problems.join(' | '), contains('4242'));
    });

    test('a healthy store still answers ok', () async {
      final db = open();
      addTearDown(db.close);
      final repo = LedgerRepository(db);
      final account = await accountOf(repo);
      await repo.addTransaction(
        accountId: account,
        date: DateTime.utc(2026, 10, 9),
        amount: Money(-100, usd),
        source: TransactionSource.manual,
      );
      final report = await DbIntegrity.check(db);
      expect(report.problems, isEmpty);
      expect(report.ok, isTrue);
    });

    // There is deliberately no "imported rows without a bank id" check here.
    // One shipped in the first cut of this report and the review lane measured
    // it firing on an ordinary CSV import — CSV statement rows have no FITID
    // by design, so the banner would have gone amber on every boot with a
    // duplicate warning CSV dedupe does not warrant. Provenance belongs to the
    // import screen's copy, not to a corruption report.
  });
}
