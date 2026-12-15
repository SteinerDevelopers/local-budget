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

// The one convention the bills feature stands on: `dayFromEpoch` writes a LOCAL
// midnight into `nextDueMs`/`startMs`, so those columns must be read back as a
// local calendar day. Review ledger item 7 — the TZ matrix — caught the six sites
// that divided the milliseconds instead, which is a UTC-calendar read and lands
// one day young for every user east of Greenwich.

import 'package:data/data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/bills/bills_service.dart';

void main() {
  group('stored cursor day convention', () {
    test('a stored cursor reads back as the day it was written from', () {
      // Both DST transitions and both ends of a year: the days where date maths
      // has broken before. This is the round trip the Bills tab rows, the engine
      // projection and the editor's stale-cursor guard all depend on, and it is
      // the assertion the division failed east of Greenwich.
      for (final day in [
        epochDayOf(DateTime.utc(2026, 3, 7)),
        epochDayOf(DateTime.utc(2026, 10, 31)),
        epochDayOf(DateTime.utc(2026, 12, 31)),
        epochDayOf(DateTime.utc(2027, 1, 1)),
      ]) {
        final stored = dayFromEpoch(day).millisecondsSinceEpoch;
        expect(storedEpochDay(stored), day);
      }
    });

    test('the write really is local, which is why the read must be too', () {
      // Pinned rather than assumed: dayFromEpoch returns a local midnight (its
      // own doc says "local semantics"). That is the fact that makes
      // `ms ~/ 86400000` wrong east of Greenwich. If dayFromEpoch ever becomes
      // UTC, this fails and every call site gets revisited together rather than
      // one at a time.
      final day = epochDayOf(DateTime.utc(2026, 12, 15));
      final local = dayFromEpoch(day);
      expect(local.isUtc, isFalse);
      expect(local.hour, 0);
      expect(storedEpochDay(local.millisecondsSinceEpoch), day);
      // A floor on the calendar, not on the instant: any time later in the same
      // local day is still that day.
      expect(
        storedEpochDay(local.millisecondsSinceEpoch + 17 * 60 * 60 * 1000),
        day,
      );
      // And the day the picker built by hand — what addRule stores as `start` —
      // agrees with the engine's own epoch day.
      expect(
        storedEpochDay(DateTime(2026, 12, 15).millisecondsSinceEpoch),
        day,
      );
    });
  });
}
