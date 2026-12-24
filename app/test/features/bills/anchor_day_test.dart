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

// A recurring rule's anchor is its own start date. Two things used to break
// that: monthly asked "which day?" of no one and answered the 1st while its
// siblings answered the start day, and `resumeBill` handed *today* as the anchor
// as well as the search floor, so pressing Resume re-anchored a rule. Both are
// money dates, so both are pinned here (#93).

import 'package:budget/budget.dart' as bud;
import 'package:data/data.dart' show epochDayOf;
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/bills/bill_detail_sheet.dart'
    show displayDayOfMonth;
import 'package:local_budget/features/bills/bills_service.dart';

/// `startMs` / `nextDueMs` are written as LOCAL midnights — see
/// cursor_epoch_day_test.dart, whose whole subject is that the read side must
/// match. A UTC-constructed instant here would test a convention the app does
/// not use.
int ms(int y, int m, int d) => DateTime(y, m, d).millisecondsSinceEpoch;

int day(int y, int m, int d) => epochDayOf(DateTime.utc(y, m, d));

int dayOfMonthOf(int epochDay) =>
    DateTime.utc(1970).add(Duration(days: epochDay)).day;

void main() {
  group('the anchor is the rule’s own start day (#93)', () {
    test('a monthly rule with no stored day recurs on its start day', () {
      // Started Mar 15, asked for the first occurrence on or after Jun 2. The
      // answer used to be Jul 1: monthly fell back to day 1 of whatever month,
      // so a rule started on the 15th billed on the 1st.
      expect(
        firstDueOnOrAfter(
          frequency: bud.BillFrequency.monthly,
          startEpochDay: day(2026, 3, 15),
          fromEpochDay: day(2026, 6, 2),
        ),
        day(2026, 6, 15),
      );
    });

    test('the floor day itself can be the answer — "on or after"', () {
      expect(
        firstDueOnOrAfter(
          frequency: bud.BillFrequency.monthly,
          startEpochDay: day(2026, 3, 15),
          fromEpochDay: day(2026, 3, 15),
        ),
        day(2026, 3, 15),
      );
    });

    test('resuming keeps a biweekly ladder instead of re-anchoring on today', () {
      // Mar 12 2026 is a Thursday. Resumed on Monday Mar 16, the next rung is
      // Thursday Mar 26. Anchoring on the resume day — what the call site did —
      // returned Monday Mar 16, a day this rule never had and never will.
      expect(
        firstDueOnOrAfter(
          frequency: bud.BillFrequency.biweekly,
          startEpochDay: day(2026, 3, 12),
          fromEpochDay: day(2026, 3, 16),
        ),
        day(2026, 3, 26),
      );
    });

    test('resuming keeps the quarterly phase of the start month', () {
      // e12 §1: a January start walks Jan → Apr → Jul → Oct. Resumed Feb 10, the
      // next rung is Apr 15; a resume-day anchor invented a February date.
      expect(
        firstDueOnOrAfter(
          frequency: bud.BillFrequency.quarterly,
          startEpochDay: day(2026, 1, 15),
          fromEpochDay: day(2026, 2, 10),
        ),
        day(2026, 4, 15),
      );
    });

    test('an explicit dayOfMonth still decides over the anchor', () {
      // Floor Jun 2, stored day 3, anchor day 15: the answer is Jun 3 — the
      // stored day wins, and "on or after" still forbids a date in the past.
      expect(
        firstDueOnOrAfter(
          frequency: bud.BillFrequency.monthly,
          startEpochDay: day(2026, 3, 15),
          fromEpochDay: day(2026, 6, 2),
          dayOfMonth: 3,
        ),
        day(2026, 6, 3),
      );
    });
  });

  group('the label reads a missing day the way the engine does (#93)', () {
    test('no stored day means the start day, not the 1st', () {
      expect(displayDayOfMonth(dayOfMonth: null, startMs: ms(2026, 3, 15)), 15);
    });

    test('a stored day wins over the start day', () {
      expect(displayDayOfMonth(dayOfMonth: 3, startMs: ms(2026, 3, 15)), 3);
    });

    test('the day the sheet prints is the day the engine bills on', () {
      // The contract between the two files this group spans: a user who reads
      // "Monthly · 15th" must be billed on the 15th. Compared in a month long
      // enough that no day-clamp is involved on either side.
      final printed = displayDayOfMonth(
        dayOfMonth: null,
        startMs: ms(2026, 3, 15),
      );
      final billed = firstDueOnOrAfter(
        frequency: bud.BillFrequency.monthly,
        startEpochDay: day(2026, 3, 15),
        fromEpochDay: day(2026, 6, 2),
      );
      expect(dayOfMonthOf(billed), printed);
    });
  });
}
