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

// Finding AE (review 2026-12-12): "Copy last month's budgets" was a loop of
// independent setBudget calls in the service layer, each its own transaction.
// A failure partway left some categories copied and the rest not, with the
// sheet's spinner already stopped — the screen could not tell a completed copy
// from a half one. The copy is now one store transaction, and these tests pin
// the contract the UI tells the user: insert-only, previous month's number,
// and nothing half-written.
import 'dart:ffi';

import 'dart:io';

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

  late Directory tmp;
  late String path;
  late AppDatabase db;
  late LedgerRepository repo;
  late int food;
  late int rent;
  late int transport;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('budget_copy');
    path = '${tmp.path}/ledger.sqlite';
    db = AppDatabase.openFile(path);
    repo = LedgerRepository(db);
    await repo.ensureDefaults();
    // Any three seeded expense categories will do; the copy does not care
    // which ones they are, so the test must not depend on their names.
    final cats = (await repo.categories(income: false)).take(3).toList();
    expect(cats, hasLength(3), reason: 'ensureDefaults seeds at least three');
    food = cats[0].id;
    rent = cats[1].id;
    transport = cats[2].id;
  });

  tearDown(() {
    db.close();
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  Future<void> limit(int cat, String ym, int minor) => repo.setBudget(
    categoryId: cat,
    yearMonth: ym,
    limitMinor: minor,
    currencyCode: 'USD',
  );

  Future<Map<int, int>> limits(String ym) async => {
    for (final b in await repo.budgetsIn(ym))
      if (b.categoryId != null && b.periodType == 'monthly')
        b.categoryId!: b.limitMinor,
  };

  test('copies each missing category and reports how many it made', () async {
    await limit(food, '2026-11', 30000);
    await limit(rent, '2026-11', 120000);

    final copied = await repo.copyMonthlyBudgets(
      fromYearMonth: '2026-11',
      toYearMonth: '2026-12',
    );

    expect(copied, 2);
    expect(await limits('2026-12'), {food: 30000, rent: 120000});
  });

  test('a category with its own limit this month keeps that number', () async {
    await limit(food, '2026-11', 30000);
    await limit(food, '2026-12', 45000); // the user already edited December

    final copied = await repo.copyMonthlyBudgets(
      fromYearMonth: '2026-11',
      toYearMonth: '2026-12',
    );

    expect(copied, 0);
    expect((await limits('2026-12'))[food], 45000);
    // Insert-only also means no second row for the key: one row per category.
    expect(
      (await repo.budgetsIn(
        '2026-12',
      )).where((b) => b.categoryId == food && b.periodType == 'monthly').length,
      1,
    );
  });

  test('the overall budget and other period types are not copied', () async {
    await limit(food, '2026-11', 30000);
    await repo.setBudget(
      yearMonth: '2026-11',
      limitMinor: 250000,
      currencyCode: 'USD',
    ); // overall: categoryId null
    await repo.setBudget(
      categoryId: transport,
      yearMonth: '2026-11',
      limitMinor: 8000,
      currencyCode: 'USD',
      periodType: 'weekly',
    );

    final copied = await repo.copyMonthlyBudgets(
      fromYearMonth: '2026-11',
      toYearMonth: '2026-12',
    );

    expect(copied, 1, reason: 'only the per-category monthly limit travels');
    expect(await limits('2026-12'), {food: 30000});
    expect(
      (await repo.budgetsIn('2026-12')).where((b) => b.categoryId == null),
      isEmpty,
      reason: 'the overall limit is not the previous month\'s to impose',
    );
  });

  test('a store that refuses mid-copy leaves no half-copied month', () async {
    // The failure this finding is about is not a validation error — with the
    // unique index in place the loop cannot be told to write a row twice — it
    // is the store itself refusing: another connection holding the write lock
    // (the sync isolate, a second window on the same file, a phone running out
    // of disk). A second connection to the same file takes the lock for real.
    await limit(food, '2026-11', 30000);
    await limit(rent, '2026-11', 120000);
    await limit(transport, '2026-11', 9000);

    final other = AppDatabase.openFile(path);
    addTearDown(other.close);
    // RESERVED is held until this connection ends its transaction.
    await other.customStatement('BEGIN IMMEDIATE');

    Object? failure;
    try {
      await repo.copyMonthlyBudgets(
        fromYearMonth: '2026-11',
        toYearMonth: '2026-12',
      );
    } on Object catch (e) {
      failure = e;
    }
    await other.customStatement('ROLLBACK');

    expect(failure, isNotNull, reason: 'the write must not silently succeed');
    // The property under test: whatever the store refused, December is not a
    // month with some of November in it. Before this change each copy was its
    // own commit, so the rows written before the refusal stayed.
    expect(await limits('2026-12'), isEmpty);
  });

  test('an invalid month key is rejected before anything is written', () async {
    await limit(food, '2026-11', 30000);
    expect(
      () => repo.copyMonthlyBudgets(
        fromYearMonth: '2026-1',
        toYearMonth: '2026-12',
      ),
      throwsA(isA<Object>()),
    );
    expect(await limits('2026-12'), isEmpty);
  });
}
