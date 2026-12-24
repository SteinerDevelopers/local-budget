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

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

void main() {
  // Runtimes ship libsqlite3.so.0 (SONAME); the bare libsqlite3.so symlink
  // only exists with the -dev package, which CI images don't carry.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );
  late AppDatabase db;
  late LedgerRepository repo;

  setUp(() {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
  });
  tearDown(() => db.close());

  Future<int> cashAccount() =>
      repo.createAccount(name: 'Cash', currencyCode: 'USD');

  group('month math', () {
    test('monthRange covers the calendar month exactly', () {
      final r = monthRange('2026-02'); // non-leap
      expect(dateFromEpochDay(r.fromDays), DateTime.utc(2026, 2));
      expect(dateFromEpochDay(r.toDays), DateTime.utc(2026, 2, 28));
      final leap = monthRange('2028-02');
      expect(dateFromEpochDay(leap.toDays), DateTime.utc(2028, 2, 29));
      final dec = monthRange('2026-12'); // month+1 year rollover
      expect(dateFromEpochDay(dec.toDays), DateTime.utc(2026, 12, 31));
    });

    test('monthRange rejects garbage', () {
      for (final bad in ['2026-13', '26-11', '2026-1', 'x', '']) {
        expect(() => monthRange(bad), throwsArgumentError, reason: bad);
      }
    });

    test('yearMonthOf zero-pads', () {
      expect(yearMonthOf(DateTime(2026, 3, 17)), '2026-03');
    });
  });

  group('ledger round-trips', () {
    test(
      'transaction stores money as minor units + code + source wire name',
      () async {
        final id = await repo.addTransaction(
          accountId: await cashAccount(),
          date: DateTime(2026, 11, 2),
          amount: Money.tryParse('12.34', Currency.resolve('USD'))!,
          source: TransactionSource.cameraScan,
          merchant: 'Corner Store',
        );
        expect(id, greaterThan(0));
        final tx = await (db.select(
          db.transactions,
        )..where((t) => t.id.equals(id))).getSingle();
        expect(tx.amountMinor, 1234);
        expect(tx.currencyCode, 'USD');
        expect(tx.source, TransactionSource.cameraScan);
        expect(tx.dateDays, epochDayOf(DateTime(2026, 11, 2)));
        // merchant de-duplicated by name
        final merchant = await db.select(db.merchants).getSingle();
        expect(merchant.name, 'Corner Store');
        expect(tx.merchantId, merchant.id);
      },
    );

    test('unknown source wire name is rejected on read', () async {
      await db
          .into(db.transactions)
          .insert(
            TransactionsCompanion.insert(
              accountId: await cashAccount(),
              dateDays: epochDayOf(DateTime(2026, 11)),
              amountMinor: 100,
              currencyCode: 'USD',
              source: TransactionSource.manual,
            ),
          );
      final raw = await db
          .customSelect('select source from transactions')
          .getSingle();
      expect(raw.read<String>('source'), 'manual');
      expect(
        () => TransactionSource.fromWire('carrier_pigeon'),
        throwsArgumentError,
      );
    });

    test('fx snapshot filled only when currencies differ', () async {
      final acc = await cashAccount();
      await repo.setBaseCurrency('USD');
      final jpyTx = await repo.addTransaction(
        accountId: acc,
        date: DateTime(2026, 11, 3),
        amount: Money(1000, Currency.resolve('USD')),
        source: TransactionSource.manual,
        baseCurrencyCode: 'JPY',
        fxRate: 148.5,
      );
      final usdTx = await repo.addTransaction(
        accountId: acc,
        date: DateTime(2026, 11, 3),
        amount: Money(500, Currency.resolve('USD')),
        source: TransactionSource.manual,
        baseCurrencyCode: 'USD',
        fxRate: 148.5, // same currency: must NOT create a snapshot
      );
      final j = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(jpyTx))).getSingle();
      expect(
        j.baseAmountMinor,
        1485,
      ); // $10.00 x 148.5 = ¥1,485 (JPY: 0 minor digits)
      expect(j.fxRate, 148.5);
      final u = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(usdTx))).getSingle();
      expect(u.baseAmountMinor, isNull);
      expect(u.fxRate, isNull);
    });

    test('monthSpendMinor sums original currency, refunds subtract', () async {
      final acc = await cashAccount();
      Future<void> tx(String raw, {int? categoryId}) => repo.addTransaction(
        accountId: acc,
        date: DateTime(2026, 11, 10),
        amount: Money.tryParse(raw, Currency.resolve('USD'))!,
        source: TransactionSource.manual,
        categoryId: categoryId,
      );
      await tx('12.50');
      await tx('7.25');
      await tx('-2.00'); // refund
      await repo.addTransaction(
        accountId: acc,
        date: DateTime(2026, 12),
        amount: Money.tryParse('999.00', Currency.resolve('USD'))!,
        source: TransactionSource.manual,
      );
      expect(
        await repo.monthSpendMinor(yearMonth: '2026-11', currencyCode: 'USD'),
        1775,
      );
      expect(
        await repo.monthSpendMinor(yearMonth: '2026-12', currencyCode: 'USD'),
        99900,
      );
    });

    test(
      'a movement into a goal does not consume the category behind it',
      () async {
        // Owner ruling 2026-12-14 on review finding N: money moved into a goal is a
        // transfer, so it must not eat the budget of the category it was funded
        // from. tables.dart §3.5 promises it, watchMonth and transactionsInRange
        // honoured it, and monthSpend* were the two readers that did not — which
        // made the promise depend on which read a screen happened to pick.
        final acc = await cashAccount();
        final food = await repo.addCategory('Food');
        final goal = await repo.addGoal(name: 'Holiday', currencyCode: 'USD');
        Future<void> tx(
          String raw, {
          int? toGoal,
          Currency? ccy,
          bool income = false,
        }) => repo.addTransaction(
          accountId: acc,
          date: DateTime(2026, 11, 10),
          amount: Money.tryParse(raw, ccy ?? Currency.resolve('USD'))!,
          source: TransactionSource.manual,
          categoryId: food,
          goalId: toGoal,
          isIncome: income,
        );
        await tx('40.00'); // the only row that is spend
        await tx('100.00', toGoal: goal); // deposit into a goal
        await tx('150.00', toGoal: goal, income: true); // withdrawal back out
        await tx('-20.00', toGoal: goal); // refund routed through a goal
        await tx('10.00', toGoal: goal, ccy: Currency.resolve('EUR'));

        // Goal-tagged rows are invisible to spend in either direction and in
        // either currency. The withdrawal is the case main got wrong: an
        // income row carrying a goalId used to land in the total as spend.
        expect(
          await repo.monthSpendMinor(yearMonth: '2026-11', currencyCode: 'USD'),
          4000,
        );
        expect(
          await repo.monthSpendMinor(yearMonth: '2026-11', currencyCode: 'EUR'),
          0,
        );
        expect(
          await repo.monthSpendMinor(
            yearMonth: '2026-11',
            currencyCode: 'USD',
            categoryId: food,
          ),
          4000,
        );
        final base = await repo.monthSpendBaseMinor(
          yearMonth: '2026-11',
          baseCurrencyCode: 'USD',
        );
        expect(base.minor, 4000);
        // Transfers are excluded, not counted as unpriceable: the EUR goal row
        // has no snapshot and must not make a healthy ledger look damaged.
        expect(base.unpricedRows, 0);
      },
    );

    test('income is not spend, in either currency reader (#92)', () async {
      // A method named "spend" that sums every row and calls the result spend
      // is a loaded gun: the §2.1 strip splits income from expense (pinned in
      // `widget_test.dart`), so the two readers disagree about the same month
      // and which number a user gets depends on which one a screen happens to
      // pick. Neither of these had a production caller yet, which is the only
      // reason nobody had been shown a month total inflated by a salary.
      final acc = await cashAccount();
      Future<void> tx(
        String raw, {
        bool income = false,
        Currency? ccy,
      }) => repo.addTransaction(
        accountId: acc,
        date: DateTime(2026, 11, 10),
        amount: Money.tryParse(raw, ccy ?? Currency.resolve('USD'))!,
        source: TransactionSource.manual,
        isIncome: income,
      );
      await tx('40.00'); // the spend
      await tx('900.00', income: true); // a salary, no goal attached
      await tx('50.00', income: true, ccy: Currency.resolve('EUR'));

      expect(
        await repo.monthSpendMinor(yearMonth: '2026-11', currencyCode: 'USD'),
        4000,
        reason: 'the USD reader must not fold a 900.00 salary into spend',
      );

      final base = await repo.monthSpendBaseMinor(
        yearMonth: '2026-11',
        baseCurrencyCode: 'USD',
      );
      expect(
        base.minor,
        4000,
        reason: 'the base-currency reader carries the same hole',
      );
      // The unpriced count gets its own month on purpose. Asserted here it is
      // masked — a regression in `minor` fails first and this expectation never
      // runs, so it would keep passing while the count rotted. A month whose
      // only row is an unpriced foreign salary has nothing to price and nothing
      // that needs pricing: zero spend, zero partial.
      await repo.addTransaction(
        accountId: acc,
        date: DateTime(2026, 10, 5),
        amount: Money.tryParse('70.00', Currency.resolve('EUR'))!,
        source: TransactionSource.manual,
        isIncome: true,
      );
      final october = await repo.monthSpendBaseMinor(
        yearMonth: '2026-10',
        baseCurrencyCode: 'USD',
      );
      expect(october.minor, 0);
      expect(
        october.unpricedRows,
        0,
        reason:
            'an unpriced income row is not a spend row missing a rate. '
            'The expense counterpart (one unpriced expense → 1) is pinned by '
            'the next test, so a zero here cannot be bought by a counter that '
            'never counts',
      );
    });

    test(
      'a foreign row without an fx snapshot is counted, not thrown over',
      () async {
        // monthSpendBaseMinor used to raise StateError here. That was survivable
        // only because nothing called it: a throw inside an aggregate reaches the
        // widget that called it, and the whole-sheet blanking already documented on
        // watchMonth is the same failure. A caller gets a total it can label
        // partial instead.
        final acc = await cashAccount();
        final eur = Currency.resolve('EUR');
        Future<void> tx(String raw, {Currency? ccy, double? rate}) =>
            repo.addTransaction(
              accountId: acc,
              date: DateTime(2026, 11, 10),
              amount: Money.tryParse(raw, ccy ?? Currency.resolve('USD'))!,
              source: TransactionSource.manual,
              baseCurrencyCode: 'USD',
              fxRate: rate,
            );
        await tx('12.50'); // already base: counts at face
        await tx('10.00', ccy: eur, rate: 1.25); // priced: $12.50
        await tx('99.00', ccy: eur); // no rate: unpriced

        final total = await repo.monthSpendBaseMinor(
          yearMonth: '2026-11',
          baseCurrencyCode: 'USD',
        );
        expect(total.minor, 2500);
        expect(total.unpricedRows, 1);
      },
    );

    test(
      'a month nothing can price reports zero with its count attached',
      () async {
        // The boundary the partial-total contract turns on: 0 is indistinguishable
        // from "no spend this month" unless the count travels with it.
        final acc = await cashAccount();
        final eur = Currency.resolve('EUR');
        for (final day in [3, 4]) {
          await repo.addTransaction(
            accountId: acc,
            date: DateTime(2026, 11, day),
            amount: Money.tryParse('10.00', eur)!,
            source: TransactionSource.manual,
            baseCurrencyCode: 'USD', // no rate: nothing to convert with
          );
        }
        final total = await repo.monthSpendBaseMinor(
          yearMonth: '2026-11',
          baseCurrencyCode: 'USD',
        );
        expect(total.minor, 0);
        expect(total.unpricedRows, 2);
      },
    );
  });

  group('budgets', () {
    test(
      'setBudget replaces overall and category budgets independently',
      () async {
        await repo.setBudget(
          yearMonth: '2026-11',
          limitMinor: 200000,
          currencyCode: 'USD',
        );
        await repo.setBudget(
          categoryId: 7,
          yearMonth: '2026-11',
          limitMinor: 30000,
          currencyCode: 'USD',
        );
        await repo.setBudget(
          yearMonth: '2026-11',
          limitMinor: 250000,
          currencyCode: 'USD',
        );
        final overall = await repo.budgetFor(yearMonth: '2026-11');
        expect(overall?.limitMinor, 250000);
        expect(overall?.categoryId, isNull);
        final groceries = await repo.budgetFor(
          categoryId: 7,
          yearMonth: '2026-11',
        );
        expect(groceries?.limitMinor, 30000);
        expect(
          await repo.budgetFor(categoryId: 8, yearMonth: '2026-11'),
          isNull,
        );
      },
    );
  });

  group('reserved + settings', () {
    test(
      'line_items table exists and accepts rows (v2 ready, decision 2)',
      () async {
        final txId = await repo.addTransaction(
          accountId: await cashAccount(),
          date: DateTime(2026, 11, 4),
          amount: Money(450, Currency.resolve('USD')),
          source: TransactionSource.cameraScan,
        );
        await db
            .into(db.lineItems)
            .insert(
              LineItemsCompanion.insert(
                transactionId: txId,
                name: 'Latte',
                unitPriceMinor: const Value(450),
                currencyCode: 'USD',
              ),
            );
        final row = await db.select(db.lineItems).getSingle();
        expect(row.name, 'Latte');
        expect(row.transactionId, txId);
      },
    );

    test('base currency setting round-trips, unknown codes rejected', () async {
      expect(await repo.baseCurrency(), isNull);
      await repo.setBaseCurrency('EUR');
      expect(await repo.baseCurrency(), 'EUR');
      await expectLater(repo.setBaseCurrency('XYZ'), throwsArgumentError);
    });
  });
}
