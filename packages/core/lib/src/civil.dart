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

/// Civil-date arithmetic on the ruler this app already stores dates on:
/// whole days since the Unix epoch.
///
/// A `Duration(days: n)` is exactly n * 24 hours; a local calendar day can be
/// 23, 24 or 25. Mixing them is how a date window drifts an hour across a DST
/// transition and silently loses or gains a day — measured on the
/// Europe/Berlin fall-back in review 2026-12-12 (finding I), in the dedupe
/// suspect window and in the receipt future-guard alike. Compare epoch days,
/// or step calendar fields with [addCivilDays]; never add a 24-hour duration
/// to a local midnight and expect the same date back.
library;

const int _dayMs = 24 * 60 * 60 * 1000;

/// Whole civil days since 1970-01-01 for the calendar date [t] names.
///
/// A local midnight and the UTC midnight of the same y/m/d map to the same
/// number, which is the point: zone rules stop mattering once the comparison
/// is on this ruler.
int epochDay(DateTime t) =>
    DateTime.utc(t.year, t.month, t.day).millisecondsSinceEpoch ~/ _dayMs;

/// The calendar date [days] names, as UTC midnight.
DateTime dateFromEpochDay(int days) =>
    DateTime.fromMillisecondsSinceEpoch(days * _dayMs, isUtc: true);

/// The ISO-8601 calendar date (`YYYY-MM-DD`) of epoch day [days].
String isoFromEpochDay(int days) =>
    dateFromEpochDay(days).toIso8601String().substring(0, 10);

/// [t]'s calendar date shifted by [days], in [t]'s own zone and at its own
/// time-of-day, built from calendar fields rather than a fixed duration.
DateTime addCivilDays(DateTime t, int days) => t.isUtc
    ? DateTime.utc(t.year, t.month, t.day + days, t.hour, t.minute, t.second)
    : DateTime(t.year, t.month, t.day + days, t.hour, t.minute, t.second);

/// How many days month [month] of [year] has.
///
/// The tempting one-liner is
/// `DateTime.utc(y, m + 1).difference(DateTime.utc(y, m)).inDays`, and for
/// those two UTC instants it is arithmetically correct. It is still the shape
/// `epoch-ruler-guard` exists to keep out of this codebase: trusting that day
/// count requires proving both endpoints are UTC, and the same expression
/// written against local midnights answers 23 hours short twice a year. A
/// month's length is a calendar fact, so it is computed from calendar fields
/// here, once, in the ruler's own home.
int daysInMonth(int year, int month) {
  if (month < 1 || month > 12) {
    throw ArgumentError.value(month, 'month', 'must be 1-12');
  }
  const common = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31];
  if (month != 2) return common[month - 1];
  // The Gregorian rule rather than `year % 4 == 0`: 2000 was a leap year and
  // 1900 and 2100 are not, which is exactly where the shortcut is wrong.
  final leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
  return leap ? 29 : 28;
}
