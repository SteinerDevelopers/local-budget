// Steiner Budget — v9 line-item index test (#91).
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart' show TransactionSource;
import 'package:data/data.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

/// #91: `line_items.transaction_id` carried no index, so every read that reaches
/// items *through their transaction* scanned the table. v9 adds
/// `line_item_transaction`. This suite pins four links: the index exists on a
/// fresh install; the query plans that motivated it actually use it; a v8 store
/// gains it on open; and — the link that makes the first two worth reading —
/// the same plan says `SCAN` when the index is not there. An EXPLAIN assertion
/// with no negative control proves nothing, because SQLite prints `USING INDEX`
/// for whichever index it likes and an assertion that only greps for that word
/// passes on an unrelated one.
void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_line_item_index');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  Future<AppDatabase> open() async => AppDatabase.openFile(path);

  Future<Set<String>> indexesOn(AppDatabase db, String table) async =>
      (await db
              .customSelect(
                "SELECT name FROM sqlite_master WHERE type = 'index' "
                "AND tbl_name = ? AND name NOT LIKE 'sqlite_%'",
                variables: [Variable.withString(table)],
              )
              .get())
          .map((r) => r.data['name'] as String)
          .toSet();

  Future<String> planOf(
    AppDatabase db,
    String sql,
    List<int> args,
  ) async {
    final rows = await db
        .customSelect(
          'EXPLAIN QUERY PLAN $sql',
          variables: [for (final a in args) Variable.withInt(a)],
        )
        .get();
    return rows.map((r) => '${r.data['detail']}').join('\n');
  }

  /// 200 transactions with 5 item lines each — big enough that SQLite's planner
  /// has a real choice to make, small enough to seed in a millisecond. Ids come
  /// out 1..200 because the column is the autoincrement key, which is what lets
  /// the `IN (…)` test below name ids directly.
  Future<void> seed(AppDatabase db) async {
    await db
        .into(db.accounts)
        .insert(
          const AccountsCompanion(
            name: Value('Cash'),
            currencyCode: Value('USD'),
            createdAtMs: Value(1700000000000),
          ),
        );
    await db.batch((b) {
      for (var t = 1; t <= 200; t++) {
        b.insert(
          db.transactions,
          TransactionsCompanion(
            accountId: const Value(1),
            dateDays: Value(20000 + (t % 400)),
            amountMinor: Value(-1000 - t),
            currencyCode: const Value('USD'),
            source: const Value(TransactionSource.manual),
          ),
        );
      }
      for (var t = 1; t <= 200; t++) {
        for (var i = 0; i < 5; i++) {
          b.insert(
            db.lineItems,
            LineItemsCompanion(
              transactionId: Value(t),
              position: Value(i),
              name: Value('item $i'),
              currencyCode: const Value('USD'),
            ),
          );
        }
      }
    });
  }

  Future<int> count(AppDatabase db, String table) async =>
      (await db.customSelect('SELECT COUNT(*) AS n FROM $table').getSingle())
              .data['n']
          as int;

  group('v9 line_item_transaction', () {
    test(
      'a fresh install carries it, over transaction_id and not unique',
      () async {
        final db = await open();
        addTearDown(db.close);
        expect(
          await indexesOn(db, 'line_items'),
          contains('line_item_transaction'),
        );
        // Exactly one hand-written index, not merely at least one: a second
        // index over the same column — a future `@TableIndex` on the drift
        // table, say — would double the write cost of every item line while
        // still satisfying a plain `contains`.
        expect(
          await indexesOn(db, 'line_items'),
          {'line_item_transaction'},
          reason: 'line_items carries exactly the v9 index',
        );

        // Name alone is not the contract: an index on the wrong column, or a
        // unique one, would satisfy the name and break the data model. A line
        // item table with a unique transaction_id cannot hold a receipt.
        final info = await db
            .customSelect("PRAGMA index_info('line_item_transaction')")
            .get();
        expect(
          info.map((r) => r.data['name']),
          ['transaction_id'],
          reason: 'exactly one key column, the transaction link',
        );
        final lists = await db
            .customSelect("PRAGMA index_list('line_items')")
            .get();
        final self = lists.firstWhere(
          (r) => r.data['name'] == 'line_item_transaction',
        );
        expect(self.data['unique'], 0, reason: 'many items per transaction');
      },
    );

    test('the plan uses it, and says SCAN without it', () async {
      final db = await open();
      addTearDown(db.close);
      await seed(db);

      // This is `lineItemsFor(id)` and the restore path's `isIn(slice)` shape.
      const byId = 'SELECT * FROM line_items WHERE transaction_id = ?';
      final withIndex = await planOf(db, byId, [42]);
      expect(withIndex, contains('line_item_transaction'));
      expect(withIndex, isNot(contains('SCAN line_items')));

      // The negative control. Without this line the assertion above could be
      // satisfied by any index SQLite happened to pick, including one added for
      // an unrelated reason years from now.
      await db.customStatement('DROP INDEX line_item_transaction');
      final without = await planOf(db, byId, [42]);
      expect(without, contains('SCAN line_items'));
      expect(without, isNot(contains('line_item_transaction')));

      await db.customStatement(
        'CREATE INDEX IF NOT EXISTS line_item_transaction '
        'ON line_items (transaction_id)',
      );
      expect(await planOf(db, byId, [42]), contains('line_item_transaction'));
    });

    test(
      'the ledger-window join and the id-list delete both use it',
      () async {
        final db = await open();
        addTearDown(db.close);
        await seed(db);

        // The month-range read the reports make, spelled without aliases so the
        // plan text names the table rather than a letter.
        final join = await planOf(
          db,
          'SELECT line_items.* FROM line_items INNER JOIN transactions '
          'ON transactions.id = line_items.transaction_id '
          'WHERE transactions.date_days BETWEEN ? AND ?',
          [20010, 20040],
        );
        expect(
          join,
          contains('line_item_transaction'),
          reason: 'the join side must not scan; plan was:\n$join',
        );
        // Not merely "the index is mentioned": the property the issue asked for
        // is that `line_items` stops being scanned, so a plan that named the
        // index somewhere and still walked the table would fail here.
        expect(join, isNot(contains('SCAN line_items')));

        // `deleteAccount`'s subquery and the restore path's chunked `isIn`.
        final inList = await planOf(
          db,
          'SELECT * FROM line_items WHERE transaction_id IN (?, ?, ?)',
          [7, 8, 9],
        );
        expect(inList, contains('line_item_transaction'));
      },
    );

    test('a v8 store gains the index on open, with its rows intact', () async {
      // Chain, link by link, in the shape migration_v7_test set after #99
      // showed that an expectation can pass on a thing that never left: the
      // index is present, then genuinely gone with the version pinned back,
      // then back again — and the rows are the same rows.
      final db1 = await open();
      await seed(db1);
      expect(
        await indexesOn(db1, 'line_items'),
        contains('line_item_transaction'),
      );
      final itemsBefore = await count(db1, 'line_items');
      expect(itemsBefore, 1000);

      await db1.customStatement('DROP INDEX line_item_transaction');
      expect(
        await indexesOn(db1, 'line_items'),
        isNot(contains('line_item_transaction')),
      );
      await db1.customStatement('PRAGMA user_version = 8');
      await db1.close();

      final db2 = await open();
      addTearDown(db2.close);
      expect(
        await indexesOn(db2, 'line_items'),
        contains('line_item_transaction'),
        reason: 'the from < 9 step must recreate what a v8 store never had',
      );
      expect(
        (await db2.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        AppDatabase.kSchemaVersion,
      );
      expect(
        await count(db2, 'line_items'),
        itemsBefore,
        reason: 'a schema bump that touches no data must leave no row missing',
      );
    });

    test('opening an already-migrated store again adds nothing', () async {
      final db1 = await open();
      await seed(db1);
      await db1.close();

      final db2 = await open();
      addTearDown(db2.close);
      // A `Set` cannot show a duplicate and SQLite refuses two indexes with one
      // name, so the honest form of "the re-run added nothing" is the whole
      // index set: a rename, a second shape, or a re-created variant all fail
      // here where `contains` would have passed.
      expect(
        await indexesOn(db2, 'line_items'),
        {'line_item_transaction'},
        reason: 'IF NOT EXISTS keeps the re-run a no-op, not a second shape',
      );
      expect(await count(db2, 'line_items'), 1000);
      expect(await count(db2, 'transactions'), 200);
    });
  });
}
