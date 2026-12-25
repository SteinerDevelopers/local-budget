// Steiner Budget — a real v6 store, migrated: the coverage #101 says is missing.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

// The v7 repair pass is gated `if (from < 7)` (`database.dart:213`). The pinned v7
// fixture (`utils/schema_v7.dart`) proves the v8 and v9 steps and cannot reach this
// one: a store already at v7 has been through the sweeps and carries the two UNIQUE
// indexes that make their input impossible. This file drives the same shipped
// migration from a store that starts at **v6**, where that input still fits, and
// asserts the verdicts record by record rather than by count.
import 'dart:ffi';
import 'dart:io';

import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart' as sql3;
import 'package:test/test.dart';

import 'utils/schema_v6.dart';

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_v6_fixture');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Same comparison the v7 fixture makes: version, tables with columns, every
  /// object's definition text. `sqlite_%` internals are filtered out on purpose, so
  /// the counts below are *named* objects — the raw dump of a real v6 store shows 14
  /// because SQLite adds `sqlite_sequence` itself.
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

  /// One statement against a store on disk, by raw SQLite. Used after the migration
  /// so the assertions read what the file holds, not what drift cached.
  List<Map<String, Object?>> q(String dbPath, String sql) {
    final db = sql3.sqlite3.open(dbPath, mode: sql3.OpenMode.readOnly);
    try {
      return [
        for (final r in db.select(sql)) {for (final k in r.keys) k: r[k]},
      ];
    } finally {
      db.dispose();
    }
  }

  Map<String, String> pinnedSql() {
    final namePattern = RegExp(
      r'^CREATE (?:UNIQUE )?INDEX (\S+)|^CREATE TABLE "([^"]+)"',
    );
    final out = <String, String>{};
    for (final ddl in kV6SchemaDdl) {
      final m = namePattern.firstMatch(ddl);
      if (m == null) {
        throw StateError('pinned statement names no object: $ddl');
      }
      out[m.group(1) ?? m.group(2)!] = ddl;
    }
    expect(out.length, kV6SchemaDdl.length);
    return out;
  }

  /// Seeds a v6 store and runs the migration the shipped build performs.
  Future<void> migrate(String dbPath) async {
    final db = AppDatabase.openFile(dbPath);
    await LedgerRepository(db).baseCurrency(); // force beforeOpen → migrations
    await db.close();
  }

  test('the seed builds exactly the pinned v6 store, and nothing newer', () async {
    await seedV6Store(path);
    final s = shape(path);

    expect(s['version'], 6, reason: 'a v6 file says 6 and nothing else');
    final tables = s['tables']! as Map<String, List<String>>;
    final indexes = s['indexes']! as Map<String, String>;

    // Spelled out rather than derived from kV6SchemaDdl, so a statement quietly
    // deleted from the list fails here instead of narrowing the fixture in silence.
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

    // Four indexes. The two UNIQUE ones v7 adds are absent — that absence is the
    // fixture's whole purpose — and `line_item_transaction` is v9's.
    expect(indexes.keys.toList()..sort(), [
      'budget_month_period',
      'tx_account_date',
      'tx_account_external',
      'tx_date',
    ]);
    expect(indexes.containsKey('merchant_name_key'), isFalse);
    expect(indexes.containsKey('budget_total_month_period'), isFalse);

    // Object for object, byte for byte: what SQLite holds as each definition is the
    // pinned statement. Checking index text alone would let a dropped CHECK or a
    // changed DEFAULT inside a table pass here.
    expect(s['sql']! as Map<String, String>, pinnedSql());
    expect((s['sql']! as Map<String, String>).length, 13);
  });

  test('the seed really holds the input the v7 repair pass consumes', () async {
    // The anti-vacuity guard. Every assertion below could pass on an empty store;
    // this one says the rows the repair acts on are actually present before it runs.
    await seedV6Store(path);

    expect(
      q(
        path,
        'SELECT id FROM merchants WHERE LOWER(TRIM(name)) = '
        "'café nord' ORDER BY id",
      ),
      [
        {'id': 1},
        {'id': 2},
      ],
      reason: 'the case-group the merge must fold',
    );
    expect(
      q(
        path,
        'SELECT id FROM budgets WHERE category_id IS NULL '
        "AND year_month = '2026-05' AND period_type = 'monthly' ORDER BY id",
      ),
      [
        {'id': 1},
        {'id': 2},
      ],
      reason: 'the total-budget duplicate the dedupe must fold',
    );
    expect(
      q(
        path,
        'SELECT id FROM line_items WHERE transaction_id NOT IN '
        '(SELECT id FROM transactions)',
      ),
      [
        {'id': 2},
      ],
      reason: 'the orphan the sweep must remove',
    );
  });

  test('the shipped migration turns a v6 store into a fresh install', () async {
    await seedV6Store(path);
    final seeded = shape(path);

    await migrate(path);
    final migrated = shape(path);

    final freshPath = '${tmp.path}/fresh.sqlite';
    final fresh = AppDatabase.openFile(freshPath);
    await LedgerRepository(fresh).baseCurrency();
    await fresh.close();
    final target = shape(freshPath);

    expect(migrated['version'], AppDatabase.kSchemaVersion);
    expect(migrated['version'], target['version']);
    expect(migrated['tables'], target['tables']);
    expect(migrated['indexes'], target['indexes']);

    // And the fixture genuinely moved: three steps ran (v7, v8, v9), so the seed
    // could not already have been the target.
    expect(seeded['version'], 6);
    expect(seeded['indexes'], isNot(target['indexes']));
    final seededCount = (seeded['sql']! as Map<String, String>).length;
    final migratedCount = (migrated['sql']! as Map<String, String>).length;
    expect(seededCount, 13);
    expect(migratedCount, (target['sql']! as Map<String, String>).length);
    expect(migratedCount, greaterThan(seededCount));

    // The v8 columns arrive appended on the migration path and declared mid-table
    // on the fresh path — the same difference the v7 fixture pins, and worth
    // pinning from v6 too because three steps ran instead of two.
    final cols = migrated['columnsByCid']! as Map<String, List<String>>;
    final freshCols = target['columnsByCid']! as Map<String, List<String>>;
    final tx = cols['transactions']!;
    expect(tx.length, freshCols['transactions']!.length);
    expect(tx.sublist(tx.length - 2), [
      'base_currency_code',
      'base_amount_prev',
    ]);
    expect(
      freshCols['transactions']!.sublist(tx.length - 2),
      isNot(['base_currency_code', 'base_amount_prev']),
      reason: 'a fresh install declares them right after fx_rate',
    );
  });

  test('a v6 store without the input still lands on a fresh install', () async {
    // The shape parity must not depend on the sweeps finding something to do: an
    // upgraded empty store and a fresh install are the same database either way.
    await seedV6Store(path, withRows: false);
    await migrate(path);

    final freshPath = '${tmp.path}/fresh.sqlite';
    final fresh = AppDatabase.openFile(freshPath);
    await LedgerRepository(fresh).baseCurrency();
    await fresh.close();

    final a = shape(path);
    final b = shape(freshPath);
    expect(a['version'], b['version']);
    expect(a['tables'], b['tables']);
    expect(a['indexes'], b['indexes']);
  });

  test(
    'payee merge: the oldest row survives and the twin points at it',
    () async {
      await seedV6Store(path);
      await migrate(path);

      expect(
        q(path, 'SELECT id, name FROM merchants ORDER BY id'),
        [
          {'id': 1, 'name': 'Café Nord'},
          {'id': 3, 'name': 'MÜLLER GMBH'},
          {'id': 4, 'name': 'Müller GmbH'},
        ],
        reason:
            'MIN(id) of the fold-group keeps its id and its spelling; the '
            'non-ASCII pair is not one payee under ASCII LOWER, so both stay',
      );
      expect(
        q(path, 'SELECT id, merchant_id FROM transactions ORDER BY id'),
        [
          {'id': 1, 'merchant_id': 1},
          {'id': 2, 'merchant_id': 4},
          {'id': 3, 'merchant_id': 1},
          {'id': 4, 'merchant_id': null},
        ],
        reason:
            'transaction 1 was repointed off the twin; nothing else moved, '
            'and no transaction was deleted to make the merge fit',
      );
      expect(
        q(path, 'SELECT COUNT(*) AS c FROM transactions').single['c'],
        4,
      );
    },
  );

  test(
    'total-budget dedupe: newest row per (month, period) survives alone',
    () async {
      await seedV6Store(path);
      await migrate(path);

      expect(
        q(
          path,
          'SELECT id, category_id, year_month, period_type, limit_minor '
          'FROM budgets ORDER BY id',
        ),
        [
          {
            'id': 2,
            'category_id': null,
            'year_month': '2026-05',
            'period_type': 'monthly',
            'limit_minor': 75000,
          },
          {
            'id': 3,
            'category_id': 1,
            'year_month': '2026-05',
            'period_type': 'monthly',
            'limit_minor': 40000,
          },
          {
            'id': 4,
            'category_id': null,
            'year_month': '2026-05',
            'period_type': 'weekly',
            'limit_minor': 60000,
          },
        ],
        reason:
            'MAX(id) of the NULL-category group survives (the last write is '
            'what the user asked for); a category budget and a different '
            'period_type are not in that group and stay',
      );
      expect(
        q(
          path,
          'SELECT year_month, period_type FROM budgets '
          'WHERE category_id IS NULL GROUP BY year_month, period_type '
          'HAVING COUNT(*) > 1',
        ),
        isEmpty,
        reason: 'no fold-group survives, so the unique index can be created',
      );
    },
  );

  test(
    'orphan sweep: only the line whose transaction is gone is removed',
    () async {
      await seedV6Store(path);
      await migrate(path);

      expect(
        q(path, 'SELECT id, transaction_id, name FROM line_items ORDER BY id'),
        [
          {'id': 1, 'transaction_id': 1, 'name': 'Espresso'},
          {'id': 3, 'transaction_id': 3, 'name': 'Bean'},
        ],
        reason: 'id 2 pointed at transaction 999, which never existed',
      );
      expect(
        q(
          path,
          'SELECT id FROM line_items WHERE transaction_id NOT IN '
          '(SELECT id FROM transactions)',
        ),
        isEmpty,
      );
    },
  );

  test('the repair pass touches no other row, and v8 rewrites no amount', () async {
    await seedV6Store(path);
    await migrate(path);

    int count(String table) =>
        q(path, 'SELECT COUNT(*) AS c FROM $table').single['c']! as int;
    expect(count('accounts'), 1);
    expect(count('categories'), 2);
    expect(count('goals'), 1);
    expect(count('recurring_rules'), 1);
    expect(count('settings'), 1);

    // #87 option A: v8 adds the era columns and deliberately leaves the amounts
    // alone. A v6 row carries no era, so its stamped amount must survive migration
    // bit-for-bit and its era must stay unknown rather than be guessed.
    expect(
      q(
        path,
        'SELECT id, amount_minor, base_amount_minor, fx_rate, '
        'base_currency_code, base_amount_prev FROM transactions ORDER BY id',
      ),
      [
        {
          'id': 1,
          'amount_minor': 1000,
          'base_amount_minor': 930,
          'fx_rate': 0.93,
          'base_currency_code': null,
          'base_amount_prev': null,
        },
        {
          'id': 2,
          'amount_minor': 2500,
          'base_amount_minor': null,
          'fx_rate': null,
          'base_currency_code': null,
          'base_amount_prev': null,
        },
        {
          'id': 3,
          'amount_minor': 700,
          'base_amount_minor': null,
          'fx_rate': null,
          'base_currency_code': null,
          'base_amount_prev': null,
        },
        {
          'id': 4,
          'amount_minor': 450,
          'base_amount_minor': null,
          'fx_rate': null,
          'base_currency_code': null,
          'base_amount_prev': null,
        },
      ],
    );
  });
}
