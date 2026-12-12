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

import 'package:core/core.dart';
import 'package:test/test.dart';

void main() {
  DedupeKey k(int account, String date, int amount) => DedupeKey.of(
      accountId: account,
      date: DateTime.parse(date),
      amountMinor: amount,
      currencyCode: 'USD');

  group('classify', () {
    test('exact duplicate flagged (already in ledger)', () {
      final d = Dedupeer(existing: {k(1, '2026-03-15', 1050)});
      final rows = ['a'];
      final res = d.classify(rows, (r) => k(1, '2026-03-15', 1050));
      expect(res.single.verdict, DedupeVerdict.duplicateExact);
    });

    test('duplicate within the same import batch flagged too', () {
      final d = Dedupeer(existing: {});
      final rows = ['a', 'b'];
      final res = d.classify(rows, (r) => k(1, '2026-03-15', 1050));
      expect(res.map((r) => r.verdict),
          [DedupeVerdict.fresh, DedupeVerdict.duplicateExact]);
    });

    test('same amount ±1 day = suspect (surfaced, not dropped)', () {
      final d = Dedupeer(existing: {k(7, '2026-03-15', 2500)});
      final res = d.classify(['x'], (r) => k(7, '2026-03-16', 2500));
      expect(res.single.verdict, DedupeVerdict.duplicateSuspect);
    });

    test('different amount same day = fresh', () {
      final d = Dedupeer(existing: {k(1, '2026-03-15', 1050)});
      final res = d.classify(['x'], (r) => k(1, '2026-03-15', 1051));
      expect(res.single.verdict, DedupeVerdict.fresh);
    });

    test('different account same key = fresh', () {
      final d = Dedupeer(existing: {k(1, '2026-03-15', 1050)});
      final res = d.classify(['x'], (r) => k(2, '2026-03-15', 1050));
      expect(res.single.verdict, DedupeVerdict.fresh);
    });

    test('suspect window 0 disables proximity', () {
      final d =
          Dedupeer(existing: {k(7, '2026-03-15', 2500)}, suspectDayWindow: 0);
      final res = d.classify(['x'], (r) => k(7, '2026-03-16', 2500));
      expect(res.single.verdict, DedupeVerdict.fresh);
    });
  });

  group('the suspect window is calendar arithmetic (finding I)', () {
    // `Duration(days:)` walks 24-hour steps from a local midnight, so over the
    // Europe/Berlin fall-back day the probes drifted an hour and two of them
    // landed on the same date: with window 2, 2026-10-27 was never probed from
    // 2026-10-25 and a genuine near-duplicate answered `fresh`.
    test('the far edge of the window is really probed', () {
      final d = Dedupeer(
        existing: {k(7, '2026-10-27', 2500)},
        suspectDayWindow: 2,
      );
      final res = d.classify(['x'], (r) => k(7, '2026-10-25', 2500));
      expect(res.single.verdict, DedupeVerdict.duplicateSuspect);
    });

    test('and so is the near edge, both directions', () {
      final back = Dedupeer(
        existing: {k(7, '2026-10-23', 2500)},
        suspectDayWindow: 2,
      );
      expect(
        back.classify(['x'], (r) => k(7, '2026-10-25', 2500)).single.verdict,
        DedupeVerdict.duplicateSuspect,
      );
      final out = Dedupeer(
        existing: {k(7, '2026-10-22', 2500)},
        suspectDayWindow: 2,
      );
      expect(
        out.classify(['x'], (r) => k(7, '2026-10-25', 2500)).single.verdict,
        DedupeVerdict.fresh,
      );
    });
  });
}
