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

import 'package:budget/budget.dart';
import 'package:test/test.dart';

int d(int y, int m, int day) => dayOf(DateTime.utc(y, m, day));

RecurringRule rule({
  required int startEpochDay,
  required int nextDueEpochDay,
  int id = 1,
  String name = 'Rent',
  int amountMinor = 120000,
  BillFrequency frequency = BillFrequency.monthly,
  int? dayOfMonth = 1,
  int? dayOfWeek,
  bool archived = false,
}) =>
    RecurringRule(
      id: id,
      name: name,
      amountMinor: amountMinor,
      categoryId: 5,
      frequency: frequency,
      dayOfMonth: dayOfMonth,
      dayOfWeek: dayOfWeek,
      startEpochDay: startEpochDay,
      nextDueEpochDay: nextDueEpochDay,
      archived: archived,
    );

void main() {
  group('nextDueAfter', () {
    test('monthly advances one month, one occurrence per call', () {
      final r = rule(
        dayOfMonth: 10,
        startEpochDay: d(2026, 1, 10),
        nextDueEpochDay: d(2026, 11, 10),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2026, 12, 10));
    });

    test('monthly day 31 clamps into short months', () {
      final r = rule(
        dayOfMonth: 31,
        startEpochDay: d(2028, 1, 31),
        nextDueEpochDay: d(2028, 1, 31),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2028, 2, 29)); // leap year
      final r2 = rule(
        dayOfMonth: 31,
        startEpochDay: d(2026, 1, 31),
        nextDueEpochDay: d(2026, 1, 31),
      );
      expect(nextDueAfter(r2, r2.nextDueEpochDay), d(2026, 2, 28));
    });

    test('monthly December wraps the year', () {
      final r =
          rule(startEpochDay: d(2025, 12, 1), nextDueEpochDay: d(2026, 12, 1));
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2027, 1, 1));
    });

    test('weekly advances to the same ISO weekday', () {
      // 2026-02-04 is a Wednesday.
      final r = rule(
        frequency: BillFrequency.weekly,
        dayOfMonth: null,
        dayOfWeek: DateTime.wednesday,
        startEpochDay: d(2026, 2, 4),
        nextDueEpochDay: d(2026, 2, 4),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2026, 2, 11));
    });

    test('yearly recurs in the start month, clamping day 29', () {
      final r = rule(
        frequency: BillFrequency.yearly,
        dayOfMonth: 29,
        startEpochDay: d(2024, 2, 29),
        nextDueEpochDay: d(2024, 2, 29),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2025, 2, 28));
    });

    test('yearly December due rolls to next year December', () {
      final r = rule(
        frequency: BillFrequency.yearly,
        dayOfMonth: 15,
        startEpochDay: d(2025, 12, 15),
        nextDueEpochDay: d(2026, 12, 15),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2027, 12, 15));
    });

    // --- e12 §1: quarterly & biweekly ------------------------------------

    test('quarterly walks the 3-month ladder of its start month', () {
      // Jan start → Apr → Jul → Oct → next Jan.
      var r = rule(
        frequency: BillFrequency.quarterly,
        dayOfMonth: 10,
        startEpochDay: d(2026, 1, 10),
        nextDueEpochDay: d(2026, 1, 10),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2026, 4, 10));
      r = rule(
        frequency: BillFrequency.quarterly,
        dayOfMonth: 10,
        startEpochDay: d(2026, 1, 10),
        nextDueEpochDay: d(2026, 10, 10),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2027, 1, 10));
    });

    test('quarterly mid-ladder dates snap to the next ladder month', () {
      // A quarterly rule whose cursor sits in May (ladder Jan/Apr/Jul/Oct)
      // must resume on July, never on a June +3-month drift.
      final r = rule(
        frequency: BillFrequency.quarterly,
        dayOfMonth: 20,
        startEpochDay: d(2026, 1, 20),
        nextDueEpochDay: d(2026, 5, 20),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2026, 7, 20));
    });

    test('quarterly clamps day 31 anchors to short quarter months', () {
      // Jan-31 start: the April rung has no 31st → April 30 (E3 clamp rule).
      final r = rule(
        frequency: BillFrequency.quarterly,
        dayOfMonth: 31,
        startEpochDay: d(2026, 1, 31),
        nextDueEpochDay: d(2026, 1, 31),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2026, 4, 30));
    });

    test('biweekly steps 14 days from the anchored start', () {
      final r = rule(
        frequency: BillFrequency.biweekly,
        dayOfMonth: null,
        startEpochDay: d(2026, 11, 5),
        nextDueEpochDay: d(2026, 11, 5),
      );
      expect(nextDueAfter(r, r.nextDueEpochDay), d(2026, 11, 19));
      expect(nextDueAfter(r, d(2026, 11, 25)), d(2026, 12, 3));
    });

    test('biweekly keeps its weekday across the year boundary', () {
      // Nov 5 2026 is a Thursday; every rung stays a Thursday.
      final r = rule(
        frequency: BillFrequency.biweekly,
        dayOfMonth: null,
        startEpochDay: d(2026, 11, 5),
        nextDueEpochDay: d(2026, 12, 31),
      );
      final next = nextDueAfter(r, r.nextDueEpochDay);
      expect(
        DateTime.utc(1970).add(Duration(days: next)).weekday,
        DateTime.thursday,
      );
      expect(next, greaterThan(d(2026, 12, 31)));
    });
  });

  // #93: a recurrence that stores no dayOfMonth means "the day the rule
  // started on". Monthly answered the 1st while quarterly and yearly answered
  // the anchor day, so a bill changed its due date when its owner changed only
  // its frequency. Nothing pinned the monthly null case before this group.
  group('anchor day when dayOfMonth is null (#93)', () {
    // Mid-month on purpose: 1 and 15 cannot both be the answer.
    final start = d(2026, 3, 15);

    int dayOf(int dueEpochDay) =>
        DateTime.utc(1970).add(Duration(days: dueEpochDay)).day;

    for (final f in [
      BillFrequency.monthly,
      BillFrequency.quarterly,
      BillFrequency.yearly,
    ]) {
      test('$f recurs on the rule’s own start day', () {
        final r = rule(
          frequency: f,
          dayOfMonth: null,
          startEpochDay: start,
          nextDueEpochDay: start,
        );
        final due = nextDueAfter(r, r.nextDueEpochDay);
        expect(due, greaterThan(start));
        expect(dayOf(due), 15, reason: '$f drifted off the anchor day');
      });
    }

    test('monthly → quarterly does not move the due day', () {
      // The exact move in the report: rent started on the 15th, switched to
      // quarterly, due day jumped by two weeks and the ledger gained or lost an
      // occurrence at the switch.
      final monthly = rule(
        dayOfMonth: null,
        startEpochDay: start,
        nextDueEpochDay: start,
      );
      final quarterly = rule(
        frequency: BillFrequency.quarterly,
        dayOfMonth: null,
        startEpochDay: start,
        nextDueEpochDay: start,
      );
      expect(
        dayOf(nextDueAfter(quarterly, start)),
        dayOf(nextDueAfter(monthly, start)),
      );
    });

    test(
        'a rule started on the 31st clamps into short months, never to the 1st',
        () {
      final s = d(2026, 1, 31);
      final r = rule(
        dayOfMonth: null,
        startEpochDay: s,
        nextDueEpochDay: d(2026, 1, 31),
      );
      expect(nextDueAfter(r, d(2026, 1, 31)), d(2026, 2, 28));
      expect(nextDueAfter(r, d(2026, 2, 28)), d(2026, 3, 31));
    });

    test('an explicit dayOfMonth still wins over the anchor', () {
      final r = rule(
        dayOfMonth: 3,
        startEpochDay: start,
        nextDueEpochDay: start,
      );
      expect(nextDueAfter(r, start), d(2026, 4, 3));
    });
  });

  group('planMaterialization', () {
    test('nothing due yields the empty plan', () {
      final plan = planMaterialization(
        rules: [
          rule(startEpochDay: d(2026, 1, 1), nextDueEpochDay: d(2026, 12, 1)),
        ],
        todayEpochDay: d(2026, 11, 2),
      );
      expect(plan, same(MaterializationPlan.empty));
    });

    test('overdue rule yields exactly one occurrence, oldest first', () {
      // Two months behind: still a single occurrence per pass (§3.4).
      final r = rule(
        dayOfMonth: 5,
        startEpochDay: d(2026, 1, 5),
        nextDueEpochDay: d(2026, 9, 5),
      );
      final plan = planMaterialization(
        rules: [r],
        todayEpochDay: d(2026, 11, 2),
      );
      expect(plan.due, hasLength(1));
      expect(plan.due.single.dueEpochDay, d(2026, 9, 5)); // backdated
      expect(plan.due.single.nextDueEpochDay, d(2026, 10, 5)); // one hop only
      expect(plan.due.single.name, 'Rent');
      expect(plan.due.single.amountMinor, 120000);
    });

    test('due today materializes', () {
      final r = rule(
        dayOfMonth: 2,
        startEpochDay: d(2026, 1, 2),
        nextDueEpochDay: d(2026, 11, 2),
      );
      final plan = planMaterialization(
        rules: [r],
        todayEpochDay: d(2026, 11, 2),
      );
      expect(plan.due, hasLength(1));
    });

    test('stale rule surfaces paused? instead of inserting', () {
      final r = rule(
        startEpochDay: d(2024, 1, 1),
        nextDueEpochDay: d(2024, 1, 1) + 1,
      ); // ~2.5y old
      final plan =
          planMaterialization(rules: [r], todayEpochDay: d(2026, 11, 2));
      expect(plan.due, isEmpty);
      expect(plan.pausedRuleIds, [r.id]);
    });

    test('exactly 365 days late is not yet stale', () {
      final due = d(2025, 11, 2);
      final r = rule(startEpochDay: d(2024, 1, 1), nextDueEpochDay: due);
      final plan = planMaterialization(rules: [r], todayEpochDay: due + 365);
      expect(plan.due, hasLength(1));
      expect(plan.pausedRuleIds, isEmpty);
    });

    test('multiple rules sort by due date, rule id breaks ties', () {
      final a = rule(
        id: 2,
        name: 'B',
        startEpochDay: d(2026, 1, 1),
        nextDueEpochDay: d(2026, 10, 1),
      );
      final b = rule(
        name: 'A',
        startEpochDay: d(2026, 1, 1),
        nextDueEpochDay: d(2026, 10, 1),
      );
      final c = rule(
        id: 3,
        name: 'C',
        startEpochDay: d(2026, 1, 1),
        nextDueEpochDay: d(2026, 9, 9),
      );
      final plan =
          planMaterialization(rules: [a, b, c], todayEpochDay: d(2026, 11, 2));
      expect(plan.due.map((o) => o.ruleId), [3, 1, 2]);
    });

    test('archived rules never materialize or pause', () {
      final r = rule(
        startEpochDay: d(2024, 1, 1),
        nextDueEpochDay: d(2024, 1, 1),
        archived: true,
      );
      final plan =
          planMaterialization(rules: [r], todayEpochDay: d(2026, 11, 2));
      expect(plan, same(MaterializationPlan.empty));
    });

    test('applying the plan leaves nothing due on a second pass', () {
      var r = rule(
        dayOfMonth: 5,
        startEpochDay: d(2026, 1, 5),
        nextDueEpochDay: d(2026, 10, 5),
      );
      final today = d(2026, 11, 2);
      var plan = planMaterialization(rules: [r], todayEpochDay: today);
      expect(plan.due, hasLength(1));
      r = RecurringRule(
        id: r.id,
        name: r.name,
        amountMinor: r.amountMinor,
        categoryId: r.categoryId,
        frequency: r.frequency,
        dayOfMonth: r.dayOfMonth,
        dayOfWeek: r.dayOfWeek,
        startEpochDay: r.startEpochDay,
        nextDueEpochDay: plan.due.single.nextDueEpochDay, // repo writes it back
        archived: r.archived,
      );
      plan = planMaterialization(rules: [r], todayEpochDay: today);
      expect(plan, same(MaterializationPlan.empty));
    });
  });
}
