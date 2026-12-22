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
import 'package:core/core.dart' show daysInMonth;
import 'package:test/test.dart';

/// `clampDay` used to measure a month by subtracting two UTC midnights and
/// taking `.inDays` — arithmetically fine there, and the last private copy of
/// the ruler's job in this codebase, which is the expression that goes wrong
/// when the endpoints are not UTC. It now asks core's `daysInMonth`.
///
/// The month *lengths* are pinned independently in core's own suite against a
/// literal table; what is pinned here is the wiring and the invariant every
/// schedule depends on: a clamped day is never a day the month does not have.
void main() {
  group('clampDay (the daysInMonth collapse)', () {
    test('a day-31 anchor lands on the last day of every month', () {
      for (var m = 1; m <= 12; m++) {
        expect(
          clampDay(2026, m, 31),
          daysInMonth(2026, m),
          reason: 'a 31st in month $m must fall on its last day',
        );
      }
    });

    test('the two Febraries a schedule can meet', () {
      expect(clampDay(2024, 2, 31), 29);
      expect(clampDay(2026, 2, 31), 28);
      // The century the `% 4` shortcut gets wrong, through the public path.
      expect(clampDay(2100, 2, 30), 28);
      expect(clampDay(2000, 2, 30), 29);
    });

    test('never names a day the month does not have, for any anchor', () {
      for (final y in [1899, 1900, 2000, 2024, 2026, 2100]) {
        for (var m = 1; m <= 12; m++) {
          for (var day = 1; day <= 31; day++) {
            final c = clampDay(y, m, day);
            expect(
              c,
              inInclusiveRange(1, daysInMonth(y, m)),
              reason: 'clampDay($y, $m, $day)',
            );
            expect(
              c,
              lessThanOrEqualTo(day),
              reason: 'clamping must never move a date later',
            );
          }
        }
      }
    });

    test('a day the month has is returned untouched', () {
      expect(clampDay(2026, 1, 1), 1);
      expect(clampDay(2026, 4, 30), 30);
      expect(clampDay(2026, 4, 31), 30);
      expect(clampDay(2026, 12, 31), 31);
    });
  });
}
