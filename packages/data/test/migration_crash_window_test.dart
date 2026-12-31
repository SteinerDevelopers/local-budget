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

import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart' as raw_sqlite3;
import 'package:test/test.dart';

/// The version-pin window: drift writes `PRAGMA user_version` only *after*
/// the migration transaction commits (engines.dart:526-527). A process
/// killed in between leaves the schema migrated with the old version, and
/// the next open re-runs `onUpgrade` from that old version against a store
/// that already has every step applied. The v2 `addColumn` and the v4
/// `createTable` calls used to throw "duplicate column/table" there and
/// wedge the app forever; every step must now be re-runnable.
///
/// This test opens a v1 store, migrates it, rewinds `user_version` to 1
/// (the crash window), and reopens — the second migration must be a no-op
/// that still lands at head.
void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_mig_crash_window');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('re-open after a crash in the version-pin window completes', () async {
    // A v1-shaped store: no icon column, no goals/recurring_rules tables.
    final raw = raw_sqlite3.sqlite3.open(path);
    for (final ddl in [
      'CREATE TABLE accounts (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
          'name TEXT NOT NULL, currency_code TEXT NOT NULL '
          'CHECK (length(currency_code) BETWEEN 3 AND 3), '
          'is_archived INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL)',
      'CREATE TABLE categories (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
          'name TEXT NOT NULL, parent_id INTEGER, '
          'sort_order INTEGER NOT NULL DEFAULT 0, color_hint INTEGER, '
          'is_income INTEGER NOT NULL DEFAULT 0)',
      'CREATE TABLE merchants (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
          'name TEXT NOT NULL UNIQUE)',
      'CREATE TABLE transactions (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
          'account_id INTEGER NOT NULL REFERENCES accounts (id), '
          'category_id INTEGER REFERENCES categories (id), '
          'merchant_id INTEGER REFERENCES merchants (id), '
          'date_days INTEGER NOT NULL, amount_minor INTEGER NOT NULL, '
          'currency_code TEXT NOT NULL CHECK (length(currency_code) BETWEEN 3 AND 3), '
          'base_amount_minor INTEGER, fx_rate REAL, note TEXT, image_ref TEXT, '
          'source TEXT NOT NULL, is_income INTEGER NOT NULL DEFAULT 0)',
      'CREATE TABLE budgets (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
          'category_id INTEGER REFERENCES categories (id), '
          'year_month TEXT NOT NULL CHECK (length(year_month) BETWEEN 7 AND 7), '
          'limit_minor INTEGER NOT NULL, '
          'currency_code TEXT NOT NULL CHECK (length(currency_code) BETWEEN 3 AND 3))',
      'CREATE UNIQUE INDEX budget_month ON budgets (category_id, year_month)',
      'CREATE TABLE line_items (id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
          'transaction_id INTEGER NOT NULL REFERENCES transactions (id), '
          'position INTEGER NOT NULL DEFAULT 0, name TEXT NOT NULL, '
          'quantity REAL, unit_price_minor INTEGER, '
          'currency_code TEXT NOT NULL CHECK (length(currency_code) BETWEEN 3 AND 3))',
      'CREATE TABLE settings ("key" TEXT NOT NULL PRIMARY KEY, value TEXT NOT NULL)',
      'CREATE INDEX tx_account_date ON transactions (account_id, date_days)',
      'PRAGMA user_version = 1',
    ]) {
      raw.execute(ddl);
    }
    raw.execute(
      'INSERT INTO accounts (name, currency_code, created_at_ms) '
      "VALUES ('Cash', 'USD', 1)",
    );
    raw.execute("INSERT INTO categories (name) VALUES ('Food')");
    raw.execute(
      'INSERT INTO transactions (account_id, category_id, date_days, '
      'amount_minor, currency_code, source) '
      "VALUES (1, 1, 20760, 1234, 'USD', 'manual')",
    );
    raw.dispose();

    // First open migrates 1 -> head.
    final first = AppDatabase.openFile(path);
    expect(
      (await first.customSelect('PRAGMA user_version').getSingle())
          .data['user_version'],
      AppDatabase.kSchemaVersion,
    );
    await first.close();

    // Simulate the crash: schema migrated, version pin never landed.
    final rewind = raw_sqlite3.sqlite3.open(path);
    rewind.execute('PRAGMA user_version = 1');
    rewind.dispose();

    // Second open re-runs onUpgrade from 1 against the migrated schema.
    // Before the guard fix this threw on the v2 addColumn.
    final second = AppDatabase.openFile(path);
    addTearDown(second.close);
    expect(
      (await second.customSelect('PRAGMA user_version').getSingle())
          .data['user_version'],
      AppDatabase.kSchemaVersion,
    );

    // Data and shape survived the double migration.
    final repo = LedgerRepository(second);
    expect(
      (await repo.transactionsForMonth('2026-11')).single.amountMinor,
      1234,
    );
    final cols = await second
        .customSelect("PRAGMA table_info('categories')")
        .get();
    expect(cols.map((r) => r.data['name']), contains('icon'));
    final tables = await second
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        )
        .get();
    final names = tables.map((r) => r.data['name'] as String).toSet();
    expect(names, containsAll(['goals', 'recurring_rules']));
  });

  test(
    'onCreate re-entry after a crash in the version-pin window succeeds',
    () async {
      // Fresh install: first open creates everything and pins the version.
      final first = AppDatabase.openFile(path);
      await first.close();

      // Crash before the pin: version reverts to 0, tables already exist.
      final rewind = raw_sqlite3.sqlite3.open(path);
      rewind.execute('PRAGMA user_version = 0');
      rewind.dispose();

      // Second open re-enters onCreate against existing tables.
      final second = AppDatabase.openFile(path);
      addTearDown(second.close);
      expect(
        (await second.customSelect('PRAGMA user_version').getSingle())
            .data['user_version'],
        AppDatabase.kSchemaVersion,
      );
    },
  );
}
