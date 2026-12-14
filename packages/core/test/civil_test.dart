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

// The civil-day ruler that finding I (review 2026-12-12) pushed into the
// heuristics, the dedupe window and the bill due-date window. These invariants
// hold in every zone; the ones that used to break were exercised by the same
// arithmetic done with `Duration(days:)` on a local midnight, which is off by
// an hour — and sometimes a whole probe slot — across the two transitions a
// year. `TZ=Europe/Berlin dart test` is the reproduction used during review.
import 'package:core/src/civil.dart';
import 'package:test/test.dart';

void main() {
  group('epochDay', () {
    test('a local midnight and the UTC midnight name the same day', () {
      // The class of bug in finding K: `parseDateLoose` returns UTC midnight,
      // `DateTime.now()` is local, and comparing the two with Durations made a
      // documented inclusive edge unreachable.
      expect(
        epochDay(DateTime.utc(2026, 10, 26)),
        epochDay(DateTime(2026, 10, 26)),
      );
      expect(
        epochDay(DateTime.utc(2026, 10, 26, 23, 59)),
        epochDay(DateTime(2026, 10, 26, 0, 1)),
      );
    });

    test('consecutive calendar dates are exactly one epoch day apart', () {
      // Steps across both 2026 transitions in a DST zone; a 24-hour Duration
      // walk over the same span lands twice on one date and skips another.
      var day = epochDay(DateTime(2026, 3, 26));
      for (var i = 1; i <= 10; i++) {
        final next = epochDay(DateTime(2026, 3, 26 + i));
        expect(next - day, 1, reason: 'step $i');
        day = next;
      }
      day = epochDay(DateTime(2026, 10, 24));
      for (var i = 1; i <= 10; i++) {
        final next = epochDay(DateTime(2026, 10, 24 + i));
        expect(next - day, 1, reason: 'autumn step $i');
        day = next;
      }
    });
  });

  group('addCivilDays', () {
    test('walks the calendar, not a fixed duration', () {
      final bases = [
        DateTime(2026, 3, 28), // spring-forward neighbourhood
        DateTime(2026, 10, 24), // fall-back neighbourhood
        DateTime(2024, 2, 28), // leap day
      ];
      for (final base in bases) {
        for (var n = -400; n <= 400; n++) {
          final moved = addCivilDays(base, n);
          expect(
            epochDay(moved) - epochDay(base),
            n,
            reason: 'base $base + $n days -> $moved',
          );
          expect(moved.isUtc, base.isUtc);
        }
      }
    });

    test('month and year boundaries stay civil dates', () {
      expect(isoFromEpochDay(epochDay(addCivilDays(DateTime(2026, 1, 31), 1))),
          '2026-02-01');
      expect(isoFromEpochDay(epochDay(addCivilDays(DateTime(2026, 2, 28), 1))),
          '2026-03-01');
      expect(isoFromEpochDay(epochDay(addCivilDays(DateTime(2024, 2, 28), 1))),
          '2024-02-29');
      expect(isoFromEpochDay(epochDay(addCivilDays(DateTime(2026, 12, 31), 1))),
          '2027-01-01');
    });
  });
}
