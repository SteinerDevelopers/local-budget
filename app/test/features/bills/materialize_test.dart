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

// #36 — the app-open materialization pass (design e3 §3.4) against the
// real repository: as-if-manual inserts, one occurrence per rule per pass,
// oldest first, day-gated and race-gated idempotency, and the >365-day
// "paused?" split. Engine ordering itself is covered in packages/budget.
import 'dart:ffi' show DynamicLibrary;

import 'package:core/core.dart' show Currency, Money, TransactionSource;
import 'package:data/data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/bills/bills_service.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final now = DateTime.now();
  final noon = DateTime(now.year, now.month, now.day, 12);
  DateTime back(int days) => DateTime(now.year, now.month, now.day - days);

  ({AppDatabase db, LedgerRepository repo}) freshRepo() {
    final db = AppDatabase.inMemory();
    return (db: db, repo: LedgerRepository(db));
  }

  Future<int> seedWeekly(
    LedgerRepository repo, {
    required String name,
    required DateTime due,
    int amountMinor = 4500,
  }) => repo.addRule(
    name: name,
    amountMinor: amountMinor,
    currencyCode: 'USD',
    frequency: 'weekly',
    start: DateTime(due.year, due.month, due.day - 14),
    nextDue: due,
    dayOfWeek: due.weekday,
    notify: false,
  );

  Future<List<({String? note, int days, int amount, TransactionSource src})>>
  txsInRange(LedgerRepository repo) async {
    final rows = await repo.transactionsInRange(
      epochDayOf(now) - 420,
      epochDayOf(now) + 7,
    );
    return [
      for (final t in rows)
        (note: t.note, days: t.dateDays, amount: t.amountMinor, src: t.source),
    ];
  }

  group('Lazy materialization at app open (#36, §3.4)', () {
    test('overdue rule inserts as-if-manual and advances the cursor', () async {
      final (:db, :repo) = freshRepo();
      final id = await seedWeekly(repo, name: 'Wifi', due: back(1));
      final outcome = await materializeDueBills(repo, now: noon);

      expect(outcome.skipped, isFalse);
      expect(outcome.insertedRuleIds, [id]);
      final tx = (await txsInRange(
        repo,
      )).singleWhere((t) => t.note == 'Bill: Wifi');
      expect(tx.amount, 4500);
      expect(tx.days, epochDayOf(back(1))); // back-dated to its own day
      expect(tx.src, TransactionSource.manual); // as if typed (§3.4)

      final r = (await repo.rules()).single;
      expect(
        dayFromEpoch(storedEpochDay(r.nextDueMs)),
        back(1).add(const Duration(days: 7)),
      );
      expect(await repo.billsLastMaterializeMs(), isNotNull);
      await db.close();
    });

    test('missed weeks materialize ONE per pass, oldest first', () async {
      final (:db, :repo) = freshRepo();
      final a = await seedWeekly(repo, name: 'A', due: back(21));
      final b = await seedWeekly(
        repo,
        name: 'B',
        due: back(21),
        amountMinor: 800,
      );
      final first = await materializeDueBills(repo, now: noon);
      expect(first.insertedRuleIds, [a, b]); // due-date tie → ruleId order

      var all = await txsInRange(repo);
      expect(all.where((t) => t.note != null).length, 2);
      // Cursors moved exactly one step — no backfill dump of 3 occurrences.
      for (final r in await repo.rules()) {
        expect(dayFromEpoch(storedEpochDay(r.nextDueMs)), back(14));
      }

      // Same calendar day: rapid resumes replay nothing.
      final again = await materializeDueBills(repo, now: noon);
      expect(again.skipped, isTrue);
      all = await txsInRange(repo);
      expect(all.where((t) => t.note != null).length, 2);

      // Next day opens: the second missed occurrence lands, still one each.
      await repo.setBillsLastMaterializeMs(back(1).millisecondsSinceEpoch);
      final nextDay = await materializeDueBills(repo, now: noon);
      expect(nextDay.insertedRuleIds, [a, b]);
      all = await txsInRange(repo);
      expect(all.where((t) => t.note != null).length, 4);
      for (final r in await repo.rules()) {
        expect(dayFromEpoch(storedEpochDay(r.nextDueMs)), back(7));
      }
      await db.close();
    });

    test('concurrent resumes race exactly one pass', () async {
      final (:db, :repo) = freshRepo();
      await seedWeekly(repo, name: 'Wifi', due: back(1));
      final results = await Future.wait([
        materializeDueBills(repo, now: noon),
        materializeDueBills(repo, now: noon),
      ]);
      expect(results.where((o) => o.skipped), hasLength(1));
      expect(results.where((o) => !o.skipped), hasLength(1));
      final all = await txsInRange(repo);
      expect(all.where((t) => t.note == 'Bill: Wifi'), hasLength(1));
      await db.close();
    });

    test('>365-day gaps surface as "paused?", never insert', () async {
      final (:db, :repo) = freshRepo();
      final id = await seedWeekly(repo, name: 'Dormant', due: back(400));
      final outcome = await materializeDueBills(repo, now: noon);

      expect(outcome.pausedRuleIds, [id]);
      expect(outcome.insertedRuleIds, isEmpty);
      expect(await txsInRange(repo), isEmpty);
      // The cursor stays where it was — answering "paused?" is the user's.
      final r = (await repo.rules()).single;
      expect(dayFromEpoch(storedEpochDay(r.nextDueMs)), back(400));

      // resumeBill: first occurrence on or after today, rule kept.
      final line = (await loadBillLines(repo, now: noon)).single;
      expect(line.isStale, isTrue);
      await resumeBill(repo, line, now: noon);
      final resumed = (await repo.rules()).single;
      final dueEpoch = resumed.nextDueMs ~/ 86400000;
      expect(dueEpoch, greaterThanOrEqualTo(epochDayOf(noon)));
      expect(dueEpoch, lessThanOrEqualTo(epochDayOf(noon) + 6));

      // pauseBill: archived away, nothing deleted, off the list.
      await pauseBill(repo, (await loadBillLines(repo, now: noon)).single);
      expect(await repo.rules(), isEmpty);
      final archived = (await repo.rules(includeArchived: true)).single;
      expect(archived.archived, isTrue);
      await db.close();
    });

    test('future rules are left alone; the day is still marked', () async {
      final (:db, :repo) = freshRepo();
      await seedWeekly(
        repo,
        name: 'Rent',
        due: DateTime(now.year, now.month, now.day + 10),
      );
      final outcome = await materializeDueBills(repo, now: noon);
      expect(outcome.skipped, isFalse);
      expect(outcome.insertedRuleIds, isEmpty);
      expect(await txsInRange(repo), isEmpty);
      // Second call same day: skipped by the day gate, not the empty plan.
      final second = await materializeDueBills(repo, now: noon);
      expect(second.skipped, isTrue);
      await db.close();
    });

    test('the re-arm sweep selects only future-due, notify-on rules', () {
      // Owner ruling B + A (review ledger item 1): the pass re-arms pending
      // reminders a reboot discarded. The selection is pure — tested without
      // bootstrapping the notifications plugin (same hermetic rule as
      // bill_notifier_test).
      RecurringRule rule({
        required int id,
        required int dueEpoch,
        bool notify = true,
        bool archived = false,
      }) => RecurringRule(
        id: id,
        name: 'r$id',
        amountMinor: 100,
        currencyCode: 'USD',
        categoryId: -1,
        frequency: 'weekly',
        dayOfWeek: 1,
        startMs: DateTime.utc(
          1970,
        ).add(Duration(days: dueEpoch)).millisecondsSinceEpoch,
        nextDueMs: DateTime.utc(
          1970,
        ).add(Duration(days: dueEpoch)).millisecondsSinceEpoch,
        notify: notify,
        archived: archived,
      );
      final today = epochDayOf(noon);
      final selected = rulesToRearm([
        rule(id: 1, dueEpoch: today + 5), // future → re-arm
        rule(id: 2, dueEpoch: today - 3), // past-due → materialise loop owns it
        rule(id: 3, dueEpoch: today + 2, notify: false), // notify off
        rule(id: 4, dueEpoch: today + 2, archived: true), // archived
      ], todayEpoch: today);
      expect([for (final r in selected) r.id], [1]);
    });

    test('the sweep survives the day-gate and runs once per process', () async {
      // Owner ruling B + A: the common reboot shape is "pass ran earlier
      // today, phone rebooted, user reopens" — the day-gate skips
      // materialisation, but the sweep must still re-arm. Once per process;
      // a fresh process (resetRearmSweepLatch) sweeps again.
      final (:db, :repo) = freshRepo();
      addTearDown(db.close);
      resetRearmSweepLatch();
      final futureId = await repo.addRule(
        name: 'Rent',
        amountMinor: 100000,
        currencyCode: 'USD',
        frequency: 'monthly',
        start: back(40),
        nextDue: DateTime(now.year, now.month, now.day + 10),
        dayOfMonth: 15,
      );

      // First call of this "process": materialises nothing (future rule) and
      // sweeps the future reminder.
      final first = await materializeDueBills(repo, now: noon);
      expect(first.skipped, isFalse);
      expect(first.insertedRuleIds, isEmpty);
      expect(first.rearmedRuleIds, [futureId]);

      // Second call same day: the day-gate skips materialisation…
      final second = await materializeDueBills(repo, now: noon);
      expect(second.skipped, isTrue);
      // …and the sweep does not repeat in the same process.
      expect(second.rearmedRuleIds, isEmpty);

      // A fresh process — what a reboot guarantees — sweeps again.
      resetRearmSweepLatch();
      final third = await materializeDueBills(repo, now: noon);
      expect(third.skipped, isTrue);
      expect(third.rearmedRuleIds, [futureId]);
    });
    // The marker must cover exactly the occurrence it names and nothing
    // wider: two rules come due in the same pass, one is already booked, the
    // other must still land. (The kill-between-the-two-writes window this fix
    // closes cannot be reproduced by construction once they are one
    // transaction — there is no partial state to build. A first draft of this
    // test replayed the pass with only the day-gate cleared and PASSED
    // against the old code, because that pass had already advanced the
    // cursor; it was dropped for not discriminating. The rewound-cursor case
    // below is the one that reproduces the duplicate.)
    test(
      'an already-paid occurrence does not suppress its neighbours',
      () async {
        final (:db, :repo) = freshRepo();
        final rent = await seedWeekly(repo, name: 'Rent', due: back(1));
        final wifi = await seedWeekly(repo, name: 'Wifi', due: back(1));
        final acc = await repo.defaultAccount();

        // Rent's occurrence is already in the ledger; its cursor is then
        // rewound behind it, which is the shape a restore leaves.
        await repo.recordBillPayment(
          ruleId: rent,
          dueEpochDay: epochDayOf(back(1)),
          accountId: acc.id,
          date: back(1),
          amount: Money(4500, Currency.resolve('USD')),
          nextDue: back(1).add(const Duration(days: 7)),
          note: 'Bill: Rent',
        );
        await repo.updateRuleDue(id: rent, nextDue: back(1));

        final outcome = await materializeDueBills(repo, now: noon);
        expect(outcome.insertedRuleIds, [wifi], reason: 'only the unpaid rule');
        expect(
          (await txsInRange(repo)).where((t) => t.note == 'Bill: Rent'),
          hasLength(1),
          reason: 'the paid occurrence was not booked twice',
        );
        expect(
          (await txsInRange(repo)).where((t) => t.note == 'Bill: Wifi'),
          hasLength(1),
          reason: 'the unpaid rule was not suppressed either',
        );
        // The cursor is the part a marker hit forgets: recordBillPayment
        // returns false before advancing it, and a rule left pointing at a
        // past day is due on every open forever AND is filtered out of the
        // re-arm sweep, which only takes future-due rules.
        final rentRule = (await repo.rules()).firstWhere((r) => r.id == rent);
        expect(
          dayFromEpoch(storedEpochDay(rentRule.nextDueMs)),
          back(1).add(const Duration(days: 7)),
          reason: 'a marker hit must still advance the cursor',
        );
        await db.close();
      },
    );

    test('a rewound cursor does not re-book a paid occurrence', () async {
      final (:db, :repo) = freshRepo();
      final id = await seedWeekly(repo, name: 'Rent', due: back(1));
      await materializeDueBills(repo, now: noon);

      // A restore rewinds the cursor onto an occurrence the marker already
      // covers. planMaterialization asks only archived / nextDue > today, so
      // without the marker this pass books the same month again with no user
      // action at all — the shape bill_payment_test.dart names for the manual
      // path, which this pass does not go through.
      await repo.updateRuleDue(id: id, nextDue: back(1));
      await repo.setBillsLastMaterializeMs(0);

      final after = await materializeDueBills(repo, now: noon);
      expect(after.insertedRuleIds, isEmpty);
      expect(
        (await txsInRange(repo)).where((t) => t.note == 'Bill: Rent'),
        hasLength(1),
      );
      await db.close();
    });
  });
}
