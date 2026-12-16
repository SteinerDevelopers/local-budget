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

  // Owner ruling, 2026-12-16 (issue #64): "If the account or Category are
  // deleted, the row should remain for past transactions and future
  // transactions should be removed. Past transactions revert to a General
  // default name/category." These tests are that sentence, executable.

  Future<int> category(String name, {bool isIncome = false}) =>
      repo.addCategory(name, icon: 'label_outline', isIncome: isIncome);

  Future<int> entry({
    required DateTime date,
    required int categoryId,
    int minor = 1000,
    bool isIncome = false,
  }) => repo.addEntry(
    date: date,
    amount: Money(minor, Currency.resolve('USD')),
    isIncome: isIncome,
    categoryId: categoryId,
  );

  Future<List<int>> categoryIdsOf(int categoryId) async =>
      (await (db.select(
            db.transactions,
          )..where((t) => t.categoryId.equals(categoryId))).get())
          .map((t) => t.id)
          .toList();

  group('deleteCategory (ruling 2026-12-16)', () {
    test(
      'past entries stay on General with their amounts; future ones go',
      () async {
        await repo.ensureDefaults();
        final fun = await category('Fun');
        final today = DateTime(2026, 6, 15, 9);
        final pastId = await entry(date: DateTime(2026, 6, 5), categoryId: fun);
        final sameDayId = await entry(
          date: DateTime(2026, 6, 15, 7, 40),
          categoryId: fun,
          minor: 2500,
        );
        final futureId = await entry(
          date: DateTime(2026, 6, 20),
          categoryId: fun,
          minor: 700,
        );
        await db
            .into(db.lineItems)
            .insert(
              LineItemsCompanion.insert(
                transactionId: futureId,
                name: 'Concert ticket',
                position: const Value(0),
                currencyCode: 'USD',
              ),
            );
        await repo.addRule(
          name: 'Gym',
          amountMinor: 3000,
          currencyCode: 'USD',
          frequency: 'monthly',
          start: DateTime(2026, 6, 1),
          nextDue: DateTime(2026, 7, 1),
          categoryId: fun,
        );
        await repo.setBudget(
          categoryId: fun,
          yearMonth: '2026-06',
          limitMinor: 50000,
          currencyCode: 'USD',
        );

        final preview = await repo.previewCategoryDelete(fun, now: today);
        expect(preview, isNotNull);
        expect(preview!.keptPast, 2);
        expect(preview.removedFuture, 1);
        expect(preview.removedRules, 1);
        expect(preview.removedBudgets, 1);
        // A preview that changes nothing is the only kind a dialog can show.
        expect(await categoryIdsOf(fun), hasLength(3));

        final impact = await repo.deleteCategory(fun, now: today);
        expect(impact!.category, 'Fun');
        expect(impact.keptPast, preview.keptPast);
        expect(impact.removedFuture, preview.removedFuture);
        expect(impact.generalName, 'General');

        // The category is gone…
        expect((await repo.categories()).where((c) => c.id == fun), isEmpty);
        // …history is not, and it answers to the reserved row…
        final general = await repo.generalCategory(isIncome: false);
        expect(general.name, 'General');
        final kept = await (db.select(
          db.transactions,
        )..where((t) => t.id.isIn([pastId, sameDayId]))).get();
        expect(kept, hasLength(2));
        expect(kept.every((t) => t.categoryId == general.id), isTrue);
        // …with the amounts the user typed, untouched.
        expect(kept.map((t) => t.amountMinor).toList()..sort(), [1000, 2500]);
        // …and no row is left pointing at the deleted id.
        expect(await categoryIdsOf(fun), isEmpty);
        // The future entry and its item lines are both gone: drift declares no
        // foreign keys, so anything not deleted by hand outlives the row.
        expect(
          await (db.select(
            db.transactions,
          )..where((t) => t.id.equals(futureId))).get(),
          isEmpty,
        );
        expect(
          await (db.select(
            db.lineItems,
          )..where((li) => li.transactionId.equals(futureId))).get(),
          isEmpty,
        );
        expect(
          await (db.select(
            db.recurringRules,
          )..where((r) => r.categoryId.equals(fun))).get(),
          isEmpty,
        );
        expect(
          await (db.select(
            db.budgets,
          )..where((b) => b.categoryId.equals(fun))).get(),
          isEmpty,
        );
      },
    );

    test(
      'income entries revert to General income, never to the expense row',
      () async {
        await repo.ensureDefaults();
        final side = await category('Freelance', isIncome: true);
        await entry(
          date: DateTime(2026, 6, 1),
          categoryId: side,
          isIncome: true,
        );
        final impact = await repo.deleteCategory(
          side,
          now: DateTime(2026, 6, 15),
        );
        expect(impact!.generalName, 'General income');
        final general = await repo.generalCategory(isIncome: true);
        expect(general.isIncome, isTrue);
        final moved = await (db.select(
          db.transactions,
        )..where((t) => t.categoryId.equals(general.id))).get();
        expect(moved, hasLength(1));
        expect(moved.single.isIncome, isTrue);
        // The expense-side reserved row must not have swallowed it.
        expect((await repo.generalCategory(isIncome: false)).name, 'General');
      },
    );

    test('a delete with nothing to destroy reports movedOnly', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      await entry(date: DateTime(2026, 6, 10), categoryId: fun);
      final impact = await repo.deleteCategory(fun, now: DateTime(2026, 6, 15));
      expect(impact!.movedOnly, isTrue);
      expect(impact.removedFuture, 0);
    });

    test('the reserved rows cannot be deleted, and say so', () async {
      await repo.ensureDefaults();
      final expense = await repo.generalCategory(isIncome: false);
      final income = await repo.generalCategory(isIncome: true);
      await expectLater(
        repo.deleteCategory(expense.id),
        throwsA(isA<ReservedCategoryException>()),
      );
      await expectLater(
        repo.deleteCategory(income.id),
        throwsA(isA<ReservedCategoryException>()),
      );
      await expectLater(
        repo.previewCategoryDelete(expense.id),
        throwsA(isA<ReservedCategoryException>()),
      );
      // Refusing is not the same as destroying: both rows are still there.
      expect(
        (await repo.categories()).where((c) => c.id == expense.id),
        hasLength(1),
      );
      expect(
        (await repo.categories()).where((c) => c.id == income.id),
        hasLength(1),
      );
    });

    test('reserved rows are found, not re-seeded on every delete', () async {
      await repo.ensureDefaults();
      final first = await repo.generalCategory(isIncome: false);
      final again = await repo.generalCategory(isIncome: false);
      expect(again.id, first.id);
      // Two deletes share one General; the ledger does not accumulate
      // copies of a reserved name the way an unguarded insert would.
      final a = await category('A');
      final b = await category('B');
      await entry(date: DateTime(2026, 6, 1), categoryId: a);
      await entry(date: DateTime(2026, 6, 2), categoryId: b);
      await repo.deleteCategory(a, now: DateTime(2026, 6, 15));
      final impact = await repo.deleteCategory(b, now: DateTime(2026, 6, 15));
      expect(impact!.generalName, 'General');
      expect(
        (await repo.categories()).where((c) => c.name == 'General'),
        hasLength(1),
      );
    });

    test('an entry earlier the same civil day is never future', () async {
      // The ruler is core's epochDay, not Duration.inDays: a spring-forward
      // day is 23 hours long, and `difference().inDays` of 22.5 hours is 0
      // while the reverse direction can read a same-day entry as past when
      // the boundary arithmetic goes the other way. Both sides of the cut
      // here are the same civil day, which is what the ruling means by past.
      await repo.ensureDefaults();
      final fun = await category('Fun');
      final early = await entry(
        date: DateTime(2026, 3, 29, 0, 30),
        categoryId: fun,
      );
      final late = await entry(
        date: DateTime(2026, 3, 29, 23, 30),
        categoryId: fun,
      );
      final tomorrow = await entry(
        date: DateTime(2026, 3, 30, 0, 5),
        categoryId: fun,
      );
      final impact = await repo.deleteCategory(
        fun,
        now: DateTime(2026, 3, 29, 12),
      );
      expect(impact!.keptPast, 2);
      expect(impact.removedFuture, 1);
      final keptIds = (await (db.select(
        db.transactions,
      )).get()).map((t) => t.id).toList();
      expect(keptIds, containsAll([early, late]));
      expect(keptIds, isNot(contains(tomorrow)));
    });

    test('deleting a category that is already gone is a no-op', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      await repo.deleteCategory(fun, now: DateTime(2026, 6, 15));
      expect(await repo.deleteCategory(fun), isNull);
      expect(await repo.previewCategoryDelete(fun), isNull);
    });

    test('another category is not collateral damage', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      final food = await category('Food');
      await entry(date: DateTime(2026, 6, 1), categoryId: fun, minor: 100);
      await entry(date: DateTime(2026, 6, 20), categoryId: fun, minor: 100);
      final foodId = await entry(
        date: DateTime(2026, 6, 1),
        categoryId: food,
        minor: 4300,
      );
      await repo.deleteCategory(fun, now: DateTime(2026, 6, 15));
      final row = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(foodId))).getSingle();
      expect(row.categoryId, food);
      expect(row.amountMinor, 4300);
    });
  });

  // Each test below is a way the ruling could be satisfied in appearance and
  // broken in fact. They came out of the adversarial read of this diff on
  // 2026-12-16; the first eight tests did not cover any of them.
  group('the failure modes the review lane named', () {
    test('a preview writes nothing, not even the reserved row', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      await entry(date: DateTime(2026, 6, 1), categoryId: fun);
      await repo.previewCategoryDelete(fun, now: DateTime(2026, 6, 15));
      // The dialog opens on a tap and is often cancelled: a preview that
      // seeds "General" would leave a category behind that the user never
      // asked for and never deleted.
      expect(
        (await repo.categories()).map((c) => c.name),
        isNot(contains(LedgerE1.generalCategoryName)),
      );
    });

    test('a repointed entry keeps every money column', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      final id = await entry(
        date: DateTime(2026, 6, 1),
        categoryId: fun,
        minor: 5000,
      );
      // A foreign-currency row carries a rate, a base-currency snapshot, and
      // the id that ties it to a line on a bank export. Moving it to another
      // category is bookkeeping; re-pricing it, or breaking the tie to the
      // import that created it, is not.
      await (db.update(db.transactions)..where((t) => t.id.equals(id))).write(
        const TransactionsCompanion(
          fxRate: Value(0.92),
          baseAmountMinor: Value(4600),
          externalId: Value('BANK-42'),
        ),
      );
      final before = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(id))).getSingle();

      await repo.deleteCategory(fun, now: DateTime(2026, 6, 15));

      final after = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(after.categoryId, isNot(fun));
      expect(after.amountMinor, before.amountMinor);
      expect(after.fxRate, before.fxRate);
      expect(after.baseAmountMinor, before.baseAmountMinor);
      expect(after.externalId, before.externalId);
      expect(after.dateDays, before.dateDays);
    });

    test('a removed future entry leaves the sums, not just the list', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      await entry(date: DateTime(2026, 6, 1), categoryId: fun, minor: 1100);
      await entry(date: DateTime(2026, 7, 1), categoryId: fun, minor: 700);
      await repo.deleteCategory(fun, now: DateTime(2026, 6, 15));
      final rows = await db.select(db.transactions).get();
      expect(rows.map((t) => t.amountMinor), isNot(contains(700)));
      expect(rows.fold<int>(0, (sum, t) => sum + t.amountMinor), 1100);
    });

    test('movedOnly is false as soon as anything was destroyed', () async {
      await repo.ensureDefaults();
      final past = await category('Coffee');
      final future = await category('Trip');
      await entry(date: DateTime(2026, 6, 1), categoryId: past);
      await entry(date: DateTime(2026, 7, 1), categoryId: future);
      final moved = await repo.deleteCategory(past, now: DateTime(2026, 6, 15));
      final destroyed = await repo.deleteCategory(
        future,
        now: DateTime(2026, 6, 15),
      );
      // The snackbar branches on this: "moved" over a row that was deleted
      // is the UI lying about a loss (ux-ruleset B2).
      expect(moved!.movedOnly, isTrue);
      expect(destroyed!.movedOnly, isFalse);
    });

    test("a user's own general row is reused instead of duplicated", () async {
      await repo.ensureDefaults();
      final mine = await category('general');
      await entry(date: DateTime(2026, 6, 1), categoryId: mine, minor: 900);
      final fun = await category('Fun');
      await entry(date: DateTime(2026, 6, 2), categoryId: fun, minor: 800);

      final impact = await repo.deleteCategory(fun, now: DateTime(2026, 6, 15));

      expect(impact!.generalName, 'general');
      expect(await categoryIdsOf(mine), hasLength(2));
      final generals = (await repo.categories())
          .where((c) => c.name.trim().toLowerCase() == 'general')
          .length;
      // Two rows the list shows as "general" and "General" is the confusion
      // the whole reserved-row idea exists to prevent.
      expect(generals, 1);
    });

    test('deleting the reserved-looking row itself orphans nothing', () async {
      await repo.ensureDefaults();
      // Only the two canonical spellings are protected, so a lowercase
      // "general" the user typed is deletable like any other category. The
      // reserved lookup must then skip the row being deleted — matching it
      // would repoint history onto an id about to vanish, which is exactly
      // the orphan class the v7 sweep had to repair.
      final mine = await category('general');
      await entry(date: DateTime(2026, 6, 1), categoryId: mine, minor: 900);

      final impact = await repo.deleteCategory(
        mine,
        now: DateTime(2026, 6, 15),
      );

      expect(impact, isNotNull);
      expect(impact!.generalName, LedgerE1.generalCategoryName);
      final orphaned = await (db.select(
        db.transactions,
      )..where((t) => t.categoryId.equals(mine))).get();
      expect(orphaned, isEmpty);
    });

    test('the ruler travels with the numbers it measured', () async {
      await repo.ensureDefaults();
      final fun = await category('Fun');
      await entry(date: DateTime(2026, 6, 1), categoryId: fun, minor: 100);
      await entry(date: DateTime(2026, 7, 1), categoryId: fun, minor: 200);

      final preview = await repo.previewCategoryDelete(
        fun,
        now: DateTime(2026, 6, 15, 23, 59, 59),
      );
      // The impact carries the instant its cut was taken, so the caller hands
      // the ruler back instead of the wall clock. That is what makes "the
      // dialog said one, the ledger did two" un-writable by accident — the
      // sheet reads one AppClock.now() for both calls, and this pins the
      // contract from the other side.
      final impact = await repo.deleteCategory(fun, now: preview!.cutAt);

      expect(impact!.cutAt, preview.cutAt);
      expect(impact.keptPast, preview.keptPast);
      expect(impact.removedFuture, preview.removedFuture);
    });
  });
}
