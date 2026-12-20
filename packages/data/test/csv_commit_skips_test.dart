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

// Finding D (review 2026-12-12): one colliding row used to abort an entire
// import. The user has already reviewed the batch line by line; losing 400
// reviewed rows because one bank id repeated is the worst possible outcome,
// and the error text was raw SQLite.

import 'dart:ffi';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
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
  late AppDatabase db;
  late LedgerRepository repo;
  late int account;

  setUp(() async {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
    account = await repo.createAccount(name: 'Checking', currencyCode: 'USD');
  });
  tearDown(() => db.close());

  CsvPreviewRow row(
    int i, {
    String? fitid,
    String name = 'Store',
    List<ItemLine>? items,
  }) => CsvPreviewRow(
    rowIndex: i,
    date: DateTime.utc(2026, 11, 2 + i % 5),
    minor: -1000 - i,
    isIncome: false,
    description: '$name ${i + 1}',
    externalId: fitid,
    items: items,
  );

  Future<int> ledgerRows() async =>
      (await db.select(db.transactions).get()).length;

  test('a force-included duplicate is skipped, not fatal', () async {
    final importer = CsvImport(db);
    final first = await importer.commitRows(
      accountId: account,
      currency: usd,
      rows: [
        row(0, fitid: 'FIT-1'),
        row(1, fitid: 'FIT-2'),
      ],
    );
    expect(first.written, 2);
    expect(first.skipped, isEmpty);

    // Same statement again, both rows force-included by the user.
    final again = await importer.commitRows(
      accountId: account,
      currency: usd,
      rows: [
        row(0, fitid: 'FIT-1'),
        row(1, fitid: 'FIT-2'),
      ],
    );
    expect(again.written, 0);
    expect(again.skipped, hasLength(2));
    expect(again.skipped.first, contains('FIT-1'));
    expect(await ledgerRows(), 2, reason: 'nothing double-written');
  });

  test('one collision does not take the batch with it', () async {
    final importer = CsvImport(db);
    await importer.commitRows(
      accountId: account,
      currency: usd,
      rows: [row(0, fitid: 'FIT-1')],
    );

    final result = await importer.commitRows(
      accountId: account,
      currency: usd,
      rows: [
        row(1, fitid: 'FIT-2'),
        row(2, fitid: 'FIT-1'),
        row(3),
      ],
    );
    expect(result.written, 2, reason: 'the two reviewable rows still land');
    expect(result.skipped, hasLength(1));
    expect(result.skipped.single, contains('line 3'), reason: 'named by line');
    expect(result.skipped.single, contains('FIT-1'));

    final rows = await db.select(db.transactions).get();
    expect(rows, hasLength(3), reason: '1 before + 2 landed, 0 doubled');
    final fitids = rows.map((t) => t.externalId).whereType<String>().toList();
    expect(fitids, ['FIT-1', 'FIT-2'], reason: 'the collided id appears once');
  });

  // There is deliberately no test here for "a real failure still aborts".
  // The store declares no foreign keys, so nothing but a UNIQUE conflict can
  // fail an insert on demand — an unknown account id is *accepted* (and
  // surfaces later as `transactions pointing at a missing account` in
  // DbIntegrity.check, which repo_repair_test pins). Inventing a fixture that
  // manufactures a disk error would be a test of the fake, not of the code.

  // #81: a non-uniqueness constraint failure is reported as itself and costs only
  // its own row. The store declares no CHECK of its own, so the fixture adds one by
  // raw DDL — the same route the probe that found this used — which tests the
  // classifier's behaviour rather than a manufactured disk error.
  test('a CHECK failure is named as itself, not sold as a duplicate (#81)',
      () async {
    // Fires on the middle row only. `row(i)` writes amount_minor = -1000 - i, so
    // this rejects exactly the row whose minor is -1001 — line 2 of three. The
    // merchant lands as an id, not text, so the amount is the column that can
    // name the row in a WHEN clause.
    db.customStatement(
      "CREATE TRIGGER chk_amount BEFORE INSERT ON transactions "
      "WHEN NEW.amount_minor = -1001 "
      "BEGIN SELECT RAISE(ABORT, 'CHECK constraint failed: amount_minor'); END",
    );

    final result = await CsvImport(db).commitRows(
      accountId: account,
      currency: usd,
      rows: [row(0), row(1), row(2)],
    );

    // The two ordinary rows still land: one bad line costs one line.
    expect(result.written, 2);
    expect(result.skipped, hasLength(1));
    // The sentence names the real reason and does NOT claim it was already there.
    expect(result.skipped.single, contains('line 2'));
    expect(result.skipped.single, contains('CHECK constraint failed'));
    expect(result.skipped.single, isNot(contains('already')));
  });

  test('a file the parser survived still says what it lost', () {
    // An unclosed quote silently truncates a row: the wizard used to show a
    // shorter table and no reason at all.
    final file = CsvFileData(
      'date,description,amount\n2026-11-02,"Cafe, 3.50\n',
    );
    expect(file.problems, hasLength(1));
    expect(file.problems.single, contains('unclosed quote'));
  });

  test('commit still reports just the count for existing callers', () async {
    final n = await CsvImport(db).commit(
      accountId: account,
      currency: usd,
      rows: [
        row(0),
        row(1, fitid: 'FIT-9'),
      ],
    );
    expect(n, 2);
    expect(await ledgerRows(), 2);
  });
}
