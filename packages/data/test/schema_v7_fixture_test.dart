// Steiner Budget — v7 fixture fidelity test (#99).
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ffi';
import 'dart:io';

import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart' as sql3;
import 'package:test/test.dart';

import 'utils/schema_v7.dart';

/// The fixture in `utils/schema_v7.dart` is text we checked in, so it needs the
/// thing every checked-in claim needs: a test that could say no.
///
/// Two questions, and they are different. One: does the seed function really build
/// the store the pinned statements describe — nothing more, nothing less? Two: does
/// the migration this repo actually ships turn that store into the same database a
/// fresh install builds today? The second is the one that makes a pinned fixture
/// worth having. A fixture that only ever agrees with the migration that consumes it
/// proves nothing; a fixture whose post-migration shape is the same shape a new phone
/// gets is a statement about every user who upgrades through v7.
void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_v7_fixture');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Everything a schema comparison can honestly compare: the version, the tables
  /// with their column names, every object's definition text, and the columns in
  /// declaration order.
  ///
  /// `tables` sorts column names because of a measured difference that is not a
  /// defect: a store that arrives through the migration has `base_currency_code` and
  /// `base_amount_prev` **last** (an `ALTER TABLE … ADD COLUMN` appends), while a
  /// fresh install declares them right after `fx_rate`. Both carry the same 17
  /// columns. Rather than ignore that, `columnsByCid` keeps declaration order so the
  /// test can pin which side is which — see the order assertions below — and the
  /// set comparison stays the part that says "same schema". Measured 2026-12-25 by
  /// dumping both sides.
  ///
  /// Why that difference cannot bite, stated as precisely as the evidence allows — a
  /// grep is a coverage statement, not a proof. Across `app/lib` and `packages/*/lib`,
  /// `getByIndex`, `row[<int>]` and `.elementAt(<int>)` return nothing, and a sweep for
  /// `first[0]` returns exactly one hit in library code: `check.first[0]` over
  /// `PRAGMA integrity_check` (`backup.dart:509`), a result with one column, where
  /// there is no second column to reorder. The only `SELECT *` is over
  /// `pragma_foreign_key_check` (`integrity.dart:133`), whose rows drift hands back by
  /// name. Nothing anywhere reads a `transactions` column by position, which is the
  /// only case this ordering difference could reach.
  Map<String, Object?> shape(String dbPath) {
    final db = sql3.sqlite3.open(dbPath);
    try {
      final version = db.select('PRAGMA user_version').first[0] as int;
      final tables = <String, List<String>>{};
      final columnsByCid = <String, List<String>>{};
      for (final t in db.select(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name NOT LIKE 'sqlite_%' ORDER BY name",
      )) {
        final name = t['name'] as String;
        final cols = [
          for (final c in db.select('PRAGMA table_info("$name")'))
            c['name'] as String,
        ];
        tables[name] = [...cols]..sort();
        columnsByCid[name] = cols;
      }
      final indexes = <String, String>{};
      final sql = <String, String>{};
      for (final i in db.select(
        "SELECT name, sql FROM sqlite_master WHERE type = 'index' "
        'AND sql IS NOT NULL ORDER BY name',
      )) {
        indexes[i['name'] as String] = i['sql'] as String;
      }
      for (final o in db.select(
        'SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL '
        "AND name NOT LIKE 'sqlite_%' ORDER BY name",
      )) {
        sql[o['name'] as String] = o['sql'] as String;
      }
      return {
        'version': version,
        'tables': tables,
        'indexes': indexes,
        'sql': sql,
        'columnsByCid': columnsByCid,
      };
    } finally {
      db.dispose();
    }
  }

  /// The pinned statements indexed by the object they create, so a seeded store can
  /// be compared to the pin object for object, definition text included.
  Map<String, String> pinnedSql() {
    final namePattern = RegExp(
      r'^CREATE (?:UNIQUE )?INDEX (\S+)|^CREATE TABLE "([^"]+)"',
    );
    final out = <String, String>{};
    for (final ddl in kV7SchemaDdl) {
      final m = namePattern.firstMatch(ddl);
      if (m == null) {
        throw StateError('pinned statement names no object: $ddl');
      }
      out[m.group(1) ?? m.group(2)!] = ddl;
    }
    // A duplicate name here would silently shrink the pin, and the comparison below
    // would then check fewer objects than the list claims to hold.
    expect(out.length, kV7SchemaDdl.length);
    return out;
  }

  test('the seed builds exactly the pinned v7 store, and nothing newer', () async {
    await seedV7Store(path);
    final s = shape(path);

    expect(s['version'], 7, reason: 'a v7 file says 7 and nothing else');
    final tables = s['tables']! as Map<String, List<String>>;
    final indexes = s['indexes']! as Map<String, String>;

    // The nine tables v7 created, by name — not the eight or ten another version
    // has. Spelled out rather than derived from kV7SchemaDdl so that a statement
    // quietly deleted from the list fails HERE instead of narrowing the fixture in
    // silence.
    expect(tables.keys.toList()..sort(), [
      'accounts',
      'budgets',
      'categories',
      'goals',
      'line_items',
      'merchants',
      'recurring_rules',
      'settings',
      'transactions',
    ]);

    // The six v7 indexes. `line_item_transaction` is the point of listing this
    // explicitly: it is v9's (#91), and it was the extra object in the rewind this
    // fixture replaced — that rewind dropped both era columns and set
    // `user_version = 7`, and dumped 16 objects where real v7 dumps 15. That is the
    // difference measured on that one rewind, which is what is being claimed; not a
    // claim that every conceivable fake v7 would differ by exactly this object.
    expect(indexes.keys.toList()..sort(), [
      'budget_month_period',
      'budget_total_month_period',
      'merchant_name_key',
      'tx_account_date',
      'tx_account_external',
      'tx_date',
    ]);
    expect(indexes.containsKey('line_item_transaction'), isFalse);

    // The whole store, object for object: what SQLite holds as the definition of each
    // of the 15 is the pinned statement, byte for byte. Checking only the index text
    // would let a dropped CHECK, a changed DEFAULT or a quietly deleted column inside
    // a table pass here while narrowing every fixture built from it.
    expect(s['sql']! as Map<String, String>, pinnedSql());
  });

  test('the shipped migration turns a v7 store into a fresh install', () async {
    await seedV7Store(path);
    final seeded = shape(path);

    final db = AppDatabase.openFile(path);
    await LedgerRepository(db).baseCurrency(); // force beforeOpen → migrations
    await db.close();
    final migrated = shape(path);

    final freshPath = '${tmp.path}/fresh.sqlite';
    final fresh = AppDatabase.openFile(freshPath);
    await LedgerRepository(fresh).baseCurrency();
    await fresh.close();
    final target = shape(freshPath);

    // The upgrade path and the fresh path have to land on the same database. If a
    // migration step is deleted, renamed, or quietly stops firing, this is where it
    // shows: an index present in one and not the other, or a table whose columns
    // differ.
    expect(migrated['version'], target['version']);
    expect(migrated['version'], AppDatabase.kSchemaVersion);
    expect(migrated['tables'], target['tables']);
    expect(migrated['indexes'], target['indexes']);

    // And the fixture genuinely moved: it did not start there. Asserting the counts
    // as well as the equality is what makes "both sides equal" mean something — if
    // the seed already were the target, the comparison above would prove nothing.
    expect(seeded['version'], 7);
    expect(seeded['indexes'], isNot(target['indexes']));
    final seededCount = (seeded['sql']! as Map<String, String>).length;
    final migratedCount = (migrated['sql']! as Map<String, String>).length;
    final targetCount = (target['sql']! as Map<String, String>).length;
    expect(seededCount, 15);
    expect(migratedCount, targetCount);
    expect(migratedCount, greaterThan(seededCount));

    // Column order is pinned, not waved away. The two paths really do differ, and the
    // difference is worth having on the record: the migrated store carries the two era
    // columns last because `ALTER TABLE … ADD COLUMN` appends, while a fresh install
    // declares them where the table was written. If either side ever changes shape,
    // this names which one moved.
    final migratedCols =
        (migrated['columnsByCid']!
            as Map<String, List<String>>)['transactions']!;
    final freshCols =
        (target['columnsByCid']! as Map<String, List<String>>)['transactions']!;
    expect(migratedCols.sublist(migratedCols.length - 2), [
      'base_currency_code',
      'base_amount_prev',
    ]);
    expect(
      freshCols.sublist(
        freshCols.indexOf('fx_rate') + 1,
        freshCols.indexOf('fx_rate') + 3,
      ),
      ['base_currency_code', 'base_amount_prev'],
    );
  });

  test(
    'the v9 index arrives through the migration, not through the fixture',
    () async {
      await seedV7Store(path);
      final before = shape(path)['indexes']! as Map<String, String>;
      expect(before.containsKey('line_item_transaction'), isFalse);

      final db = AppDatabase.openFile(path);
      await LedgerRepository(db).baseCurrency();
      await db.close();

      final after = shape(path)['indexes']! as Map<String, String>;
      expect(after.containsKey('line_item_transaction'), isTrue);

      // Same definition the fresh install gets, or the upgrade leaves users on a
      // different index than new installs have. The presence check comes first on
      // purpose: comparing two absent keys is equal, and a future change that removes
      // the index from `onCreate` would otherwise leave this test green while it
      // compared nothing.
      final freshPath = '${tmp.path}/fresh.sqlite';
      final fresh = AppDatabase.openFile(freshPath);
      await LedgerRepository(fresh).baseCurrency();
      await fresh.close();
      final freshIndexes = shape(freshPath)['indexes']! as Map<String, String>;
      expect(
        freshIndexes.containsKey('line_item_transaction'),
        isTrue,
        reason:
            'a fresh install must carry it, or the comparison below is two nulls',
      );
      expect(
        freshIndexes['line_item_transaction'],
        after['line_item_transaction'],
      );
    },
  );

  test(
    'the pinned rows are still there after the upgrade, figure for figure',
    () async {
      await seedV7Store(path);
      final db = AppDatabase.openFile(path);
      await LedgerRepository(db).baseCurrency();
      await db.close();

      final store = sql3.sqlite3.open(path);
      try {
        final rows = store.select(
          'SELECT id, date_days, amount_minor, '
          'COALESCE(base_amount_minor, -1) AS base_minor, '
          'COALESCE(fx_rate, -1) AS rate, base_currency_code, base_amount_prev '
          'FROM transactions ORDER BY id',
        );
        // The priced row keeps its 930 and is still told nothing about its era (v8
        // must not invent one); the unpriced row keeps its NULLs. This is the same
        // safety property fx_era_stamp_test pins; here it pins the fixture that lets
        // that test say it. `date_days` is in the expectation because the comment in
        // utils/schema_v7.dart claims 20807 is 2026-12-20, and a claim about a date
        // belongs in an assertion rather than in prose.
        expect(
          [
            for (final r in rows)
              [
                r['id'],
                r['date_days'],
                r['amount_minor'],
                r['base_minor'],
                r['rate'],
                r['base_currency_code'],
                r['base_amount_prev'],
              ],
          ],
          [
            [1, 20807, 1000, 930, 0.93, null, null],
            [2, 20807, 700, -1, -1, null, null],
          ],
        );
        expect(
          store
              .select("SELECT value FROM settings WHERE key = 'base_currency'")
              .single['value'],
          'USD',
        );
      } finally {
        store.dispose();
      }
    },
  );

  test(
    'the upgrade touches no v7 row: every record comes out the other side',
    () async {
      await seedV7Store(path);
      final db = AppDatabase.openFile(path);
      await LedgerRepository(db).baseCurrency();
      await db.close();

      final store = sql3.sqlite3.open(path);
      try {
        // v8 adds two columns and v9 adds an index; neither moves, merges or deletes
        // a row. The expectation is a full record dump rather than a count because
        // the damage worth catching is a row that is still there with something
        // changed about it — and this item line is the row v9's index covers, so the
        // index gets real data behind it here.
        expect(
          [
            for (final i in store.select(
              'SELECT id, transaction_id, name FROM line_items ORDER BY id',
            ))
              [i['id'], i['transaction_id'], i['name']],
          ],
          [
            [1, 1, 'Espresso'],
          ],
        );

        // The payees and budgets are here for the same reason the item line is: the
        // v7 step's two dedupes are unreachable from a v7 starting point (the block
        // is `if (from < 7)`, database.dart:213 — reaching v7 is what ran it), so
        // every step that does run must leave these rows byte-identical. A cleanup
        // firing where it has nothing to do is exactly what this catches.
        expect(
          [
            for (final m in store.select(
              'SELECT id, name FROM merchants ORDER BY id',
            ))
              [m['id'], m['name']],
          ],
          [
            [1, 'Café Nord'],
            [2, 'BLUE BOTTLE'],
          ],
        );
        expect(
          store
              .select('SELECT merchant_id FROM transactions WHERE id = 1')
              .single['merchant_id'],
          1,
          reason:
              'the payee merge must not orphan a reference it had nothing to do with',
        );
        expect(
          [
            for (final b in store.select(
              'SELECT id, category_id, limit_minor FROM budgets ORDER BY id',
            ))
              [b['id'], b['category_id'], b['limit_minor']],
          ],
          [
            [1, null, 150000],
            [2, 1, 40000],
          ],
        );
      } finally {
        store.dispose();
      }
    },
  );
}
