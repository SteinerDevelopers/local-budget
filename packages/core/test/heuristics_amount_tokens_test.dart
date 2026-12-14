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

// Review 2026-12-12, finding A (blocker). The amount token pattern could only
// begin a number with 1-3 digits, so an unseparated total — the only shape a
// 0- or 3-minor-unit currency can print, and common enough on US paper —
// matched as a three-digit head plus a money-looking tail, and the tail won:
// `TOTAL 1234.56` prefilled $4.56. The suite was green because every fixture
// total was written with a thousands separator or under four digits. These are
// the pins that corpus was missing.
import 'package:core/core.dart';
import 'package:test/test.dart';

void main() {
  final usd = Currency.resolve('USD');
  final jpy = Currency.resolve('JPY');
  final eur = Currency.resolve('EUR');
  final now = DateTime(2026, 11, 2);

  int? minorC(List<String> lines, Currency c) =>
      ReceiptHeuristics(currency: c, now: now)
          .guessTotal(lines)
          ?.amount
          .minorUnits;
  int? minor(List<String> lines) => minorC(lines, usd);

  group('unseparated totals parse whole (finding A)', () {
    test('four and five digit US totals', () {
      expect(minor(['TOTAL 1234.56']), 123456);
      expect(minor(['AMOUNT DUE 1099.00']), 109900);
      expect(minor(['GRAND TOTAL 15000.75']), 1500075);
      expect(minor(['TOTAL 45678.90']), 4567890);
    });

    test('a bare total over three digits is the amount, not its tail', () {
      expect(minor(['TOTAL 100000']), 10000000);
      expect(minor(['TOTAL DUE 2450']), 245000);
    });

    test('0-decimal currency keeps its whole price', () {
      // Tokyo paper prints `TOTAL 1500` and means ¥1,500. The old pattern
      // returned ¥150 — a 90 % understatement at the top of the scan path.
      expect(minorC(['TOTAL 1500'], jpy), 1500);
      expect(minorC(['TOTAL 12345'], jpy), 12345);
    });

    test('separated forms stay correct', () {
      expect(minor(['TOTAL 1,234.56']), 123456);
      expect(minorC(['TOTAL 1.234,56'], eur), 123456);
      expect(minorC(['TOTAL 1 234,56'], eur), 123456);
      expect(minorC(['TOTAL 12.345,67'], eur), 1234567);
    });

    test('an item count still loses to a decimal total', () {
      expect(minor(['TOTAL 4 ITEMS 42.50']), 4250);
    });

    test('a barcode is an identifier, not a total', () {
      // EAN-13 / account numbers must not survive even as the last-resort
      // candidate (_maxBareDigits); before the fix a 12-digit run yielded its
      // first three digits as a "total".
      expect(minor(['TOTAL 123456789012']), isNull);
      expect(minor(['CARD 123456789012', 'TOTAL 12.34']), 1234);
    });
  });

  group('the future-guard counts calendar days (finding I)', () {
    // Pre-fix this compared a local midnight against `now + Duration(days: 1)`;
    // over the 25-hour Europe/Berlin fall-back day the bound drifted an hour,
    // so the same printed date was rejected at 00:30 and accepted at 03:30.
    // Reproduce on the pre-fix tree with `TZ=Europe/Berlin dart test`.
    test('one day ahead is believable at any hour, two days ahead is not', () {
      for (final hour in [0, 1, 3, 12, 23]) {
        final h = ReceiptHeuristics(
          currency: usd,
          now: DateTime(2026, 10, 25, hour, 30),
        );
        expect(
          h.guessDate(['Date 26.10.2026'])?.date,
          DateTime(2026, 10, 26),
          reason: 'hour $hour must not change a calendar judgement',
        );
        expect(h.guessDate(['Date 28.10.2026']), isNull, reason: 'hour $hour');
      }
    });
  });
}
