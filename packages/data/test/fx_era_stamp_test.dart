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

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
// Prefixed so the library's own `sqlite3` entry point reads as
// `sql3.sqlite3.open` rather than colliding with drift's row types.
import 'package:sqlite3/sqlite3.dart' as sql3;
import 'package:test/test.dart';

/// v8 (#87 option A, owner ruling 2026-12-24): a base-currency snapshot has
/// to carry the base it was taken against. These tests pin the stamping at
/// every writer, and pin what the migration must NOT do — touch an amount.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final eur = Currency.resolve('EUR');

  late AppDatabase db;
  late LedgerRepository repo;
  late int accountId;
  final now = DateTime.now();
  final today = FxService.dayKey(now);

  setUp(() async {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
    await repo.setBaseCurrency('USD');
    accountId = await repo.createAccount(name: 'Cash', currencyCode: 'USD');
  });

  tearDown(() async => db.close());

  Future<List<Transaction>> rows() => db.select(db.transactions).get();

  FxService fxService(double quote) {
    final service = FxService(
      db,
      client: MockClient(
        (_) async => http.Response(
          '{"base":"USD","date":"$today","rates":{"EUR":$quote}}',
          200,
        ),
      ),
    );
    addTearDown(service.close);
    return service;
  }

  group('FX era stamp', () {
    test(
      'an entry with a snapshot records the base it was priced against',
      () async {
        await repo.addTransaction(
          accountId: accountId,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
          baseCurrencyCode: 'USD',
          fxRate: 0.93,
        );
        final row = (await rows()).single;
        expect(row.baseAmountMinor, isNotNull);
        expect(row.baseCurrencyCode, 'USD');
      },
    );

    test(
      'an unpriced row records no era: NULL stays unknown, never USD',
      () async {
        await repo.addTransaction(
          accountId: accountId,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
        );
        final row = (await rows()).single;
        expect(row.baseAmountMinor, isNull);
        expect(row.baseCurrencyCode, isNull);
      },
    );

    test(
      'a manual rate is a re-price: era recorded, previous value kept',
      () async {
        await repo.addTransaction(
          accountId: accountId,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
          baseCurrencyCode: 'USD',
          fxRate: 0.93,
        );
        final before = (await rows()).single;
        // `addTransaction`'s fxRate is the row rate — base units per 1 quote
        // unit — so 1000 minor EUR at 0.93 is 930 minor USD.
        expect(before.baseAmountMinor, 930);
        expect(before.baseAmountPrev, isNull); // never re-priced

        await repo.setManualRate(id: before.id, fxRate: 0.80);
        final after = (await rows()).single;
        expect(after.baseAmountMinor, 800);
        expect(after.baseAmountPrev, 930);
        expect(after.baseCurrencyCode, 'USD');
      },
    );

    test(
      'undo restores the era stamp and the undo slot with the row',
      () async {
        await repo.addTransaction(
          accountId: accountId,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
          baseCurrencyCode: 'USD',
          fxRate: 0.93,
        );
        final created = (await rows()).single;
        // Re-price first, so there is a previous value to lose.
        await repo.setManualRate(id: created.id, fxRate: 0.80);
        final original = (await rows()).single;
        expect(original.baseAmountPrev, 930);

        final deleted = await repo.deleteEntry(original.id);
        expect(deleted, isNotNull);
        await repo.restoreEntry(deleted!);
        final restored = (await rows()).single;
        expect(restored.id, original.id);
        expect(restored.baseAmountMinor, original.baseAmountMinor);
        expect(restored.baseCurrencyCode, 'USD');
        expect(restored.baseAmountPrev, 930);
      },
    );

    test('the sweep stamps the base it priced against', () async {
      await repo.addTransaction(
        accountId: accountId,
        date: now,
        amount: Money(1000, eur),
        source: TransactionSource.manual,
      );
      final service = fxService(0.93);
      await service.setLiveRatesEnabled(true);
      expect(await service.lookup('USD', 'EUR'), 0.93);

      final row = (await rows()).single;
      expect(row.baseAmountMinor, isNotNull);
      expect(row.baseCurrencyCode, 'USD');
    });

    test(
      'changing the base never rewrites the era of rows already priced',
      () async {
        // The whole of option A rests on this: once two eras can exist in one
        // store, a repair that assumed "the current base priced everything"
        // would corrupt rows that are already right.
        await repo.addTransaction(
          accountId: accountId,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
          baseCurrencyCode: 'USD',
          fxRate: 0.93,
        );
        await repo.setBaseCurrency('JPY');
        await repo.addTransaction(
          accountId: accountId,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
          baseCurrencyCode: 'JPY',
          fxRate: 171,
        );

        // Keyed by era rather than by rate: what the row must remember is the
        // base. The figures also show why the era needs a scale alongside it —
        // Money.convertTo does the minor-unit work, so €10.00 at 171 JPY/EUR
        // is 1710 yen minor (JPY has no minor unit), not 171000.
        final byEra = {
          for (final r in await rows()) r.baseCurrencyCode: r,
        };
        expect(byEra['USD']!.baseAmountMinor, 930);
        expect(byEra['JPY']!.baseAmountMinor, 1710);
      },
    );
  });

  group('v7 → v8 migration', () {
    late Directory dir;
    late String path;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('fx_era_v8');
      path = '${dir.path}/store.sqlite';
    });

    tearDown(() => dir.deleteSync(recursive: true));

    Future<Map<String, Object?>> snapshot() async {
      // Raw read: the point is what the file holds, not what drift maps.
      final store = sql3.sqlite3.open(path);
      try {
        final cols = <String>[
          for (final r in store.select(
            "SELECT name FROM pragma_table_info('transactions') "
            "WHERE name IN ('base_currency_code','base_amount_prev') "
            'ORDER BY name',
          ))
            r['name'] as String,
        ];
        // `Row` is a Map<String, dynamic>; there is no fetchMaps in this API.
        // The era column does not exist yet in the pre-upgrade snapshot, so
        // only ask for it once the table actually has it.
        final hasEra = cols.contains('base_currency_code');
        final totals = store
            .select(
              'SELECT COUNT(*) AS n, '
              'COALESCE(SUM(base_amount_minor), -1) AS sum_base'
              '${hasEra ? ', COALESCE(SUM(CASE WHEN base_currency_code IS NULL '
                        'THEN 0 ELSE 1 END), -1) AS eras' : ''} '
              'FROM transactions',
            )
            .single;
        return {
          'version': store.select('PRAGMA user_version').single['user_version'],
          'fxColumns': cols,
          'rows': totals['n'],
          'sumBase': totals['sum_base'],
          'rowsWithEra': hasEra ? totals['eras'] : null,
        };
      } finally {
        store.dispose();
      }
    }

    /// Per-row money figures, deliberately era-free so the same read works on
    /// a v7 file and a v8 one. A SUM cannot prove nothing moved — two rows
    /// can trade value and keep the total (930 → 700 plus 0 → 230 sums the
    /// same), which is exactly what a repair bug would look like. So the
    /// upgrade is judged row by row.
    Future<List<List<Object?>>> amounts() async {
      final store = sql3.sqlite3.open(path);
      try {
        return [
          for (final r in store.select(
            'SELECT id, amount_minor, '
            'COALESCE(base_amount_minor, -1) AS base_minor, '
            'COALESCE(fx_rate, -1) AS rate FROM transactions ORDER BY id',
          ))
            [r['id'], r['amount_minor'], r['base_minor'], r['rate']],
        ];
      } finally {
        store.dispose();
      }
    }

    /// Era and undo slot per row, post-upgrade only (neither column exists
    /// before v8).
    Future<List<List<Object?>>> eras() async {
      final store = sql3.sqlite3.open(path);
      try {
        return [
          for (final r in store.select(
            'SELECT id, base_currency_code, base_amount_prev '
            'FROM transactions ORDER BY id',
          ))
            [r['id'], r['base_currency_code'], r['base_amount_prev']],
        ];
      } finally {
        store.dispose();
      }
    }

    test(
      'gains both columns, keeps every amount, leaves legacy eras unknown',
      () async {
        // Build a v8 store, fill it, then rewind it to the v7 shape.
        //
        // #99 — what this fixture is, said plainly: a v8 store with two columns
        // subtracted, not a file a v7 build wrote. It therefore cannot catch
        // anything only a real v7 writer produces: a column v7 defaulted and v8
        // would not, an index v7 created that v8 no longer does, a row layout
        // from an older CREATE TABLE. What these cases do establish is narrower
        // and is worth keeping straight rather than overselling — the v8 step
        // adds its columns without moving an amount, and re-running it is a
        // no-op. A committed v7 fixture (bytes from a v7 build, or a versioned
        // schema drift can generate) is the follow-up #99 asks for, and it is
        // its own packet precisely because it means trusting a file we checked
        // in rather than one the current build just made.
        final built = AppDatabase.openFile(path);
        final builtRepo = LedgerRepository(built);
        await builtRepo.setBaseCurrency('USD');
        final acct = await builtRepo.createAccount(
          name: 'Cash',
          currencyCode: 'USD',
        );
        await builtRepo.addTransaction(
          accountId: acct,
          date: now,
          amount: Money(1000, eur),
          source: TransactionSource.manual,
          baseCurrencyCode: 'USD',
          fxRate: 0.93,
        );
        await builtRepo.addTransaction(
          accountId: acct,
          date: now,
          amount: Money(700, eur),
          source: TransactionSource.manual,
        );
        await built.customStatement('PRAGMA user_version = 7');
        // v7 had neither column; drop them so the upgrade starts from v7 bytes.
        await built.customStatement(
          'ALTER TABLE transactions DROP COLUMN base_currency_code',
        );
        await built.customStatement(
          'ALTER TABLE transactions DROP COLUMN base_amount_prev',
        );
        await built.close();

        final before = await snapshot();
        expect(before['version'], 7);
        expect(before['fxColumns'], isEmpty);
        expect(before['rows'], 2);
        expect(before['sumBase'], 930); // the one priced row

        final beforeAmounts = await amounts();
        // €10.00 priced at 0.93, plus an unpriced €7.00. -1 marks NULL.
        expect(
          [for (final r in beforeAmounts) r.sublist(1)],
          [
            [1000, 930, 0.93],
            [700, -1, -1],
          ],
        );

        final opened = AppDatabase.openFile(path);
        final openedRepo = LedgerRepository(opened);
        await openedRepo.baseCurrency(); // force beforeOpen

        // The safety property, row by row rather than by total: the bump must
        // not move a single figure on any row.
        expect(await amounts(), beforeAmounts);
        // And it must not invent an era for rows written before v8.
        expect(
          [for (final r in await eras()) r.sublist(1)],
          [
            [null, null],
            [null, null],
          ],
        );

        // A legacy row re-priced after v8 gains the era it is being priced in,
        // and the figure it replaces goes into the undo slot.
        final pricedId = beforeAmounts.first[0]! as int;
        final unpricedId = beforeAmounts.last[0]! as int;
        await openedRepo.setManualRate(id: pricedId, fxRate: 0.90);
        await opened.close();

        final after = await snapshot();
        expect(after['version'], AppDatabase.kSchemaVersion);
        expect(after['fxColumns'], ['base_amount_prev', 'base_currency_code']);
        expect(after['rows'], before['rows']);
        final afterEras = {
          for (final r in await eras()) r[0]!: r.sublist(1),
        };
        expect(afterEras[pricedId], ['USD', 930]);
        expect(afterEras[unpricedId], [null, null]);
        // €10.00 at 0.90 is 900; the untouched row is byte-identical.
        expect((await amounts()).first.sublist(1), [1000, 900, 0.90]);
        expect((await amounts()).last.sublist(1), [700, -1, -1]);
      },
    );

    test('re-running the v8 step is a no-op (table_info guard)', () async {
      final built = AppDatabase.openFile(path);
      await LedgerRepository(built).setBaseCurrency('USD');
      await built.close();

      final rewind = AppDatabase.openFile(path);
      await rewind.customStatement('PRAGMA user_version = 7');
      await rewind.close();
      final up1 = AppDatabase.openFile(path);
      await LedgerRepository(up1).baseCurrency();
      await up1.close();

      final again = AppDatabase.openFile(path);
      await LedgerRepository(again).baseCurrency();
      await again.close();

      final after = await snapshot();
      expect(after['version'], AppDatabase.kSchemaVersion);
      expect(after['fxColumns'], ['base_amount_prev', 'base_currency_code']);
    });
  });
}
