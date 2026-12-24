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

/// Recurring bill rules (spec §2.3, §4). A rule is a *rule*, never a
/// transaction — materialization (materialize.dart) is the only thing that
/// turns one into money, and it does so visibly.
library;

import 'package:core/core.dart' show daysInMonth, epochDay;

/// Mirrors the drift `recurringRules.frequency` column values. The column is
/// a plain string, so new keys are additive: an older build reads an unknown
/// key through `fromStorage` as `monthly` — it would bill too often, never
/// too rarely (e12 §1).
enum BillFrequency {
  weekly('weekly'),
  biweekly('biweekly'),
  monthly('monthly'),
  quarterly('quarterly'),
  yearly('yearly');

  const BillFrequency(this.storageKey);

  final String storageKey;

  static BillFrequency fromStorage(String value) => BillFrequency.values
      .firstWhere((f) => f.storageKey == value, orElse: () => monthly);
}

/// A stored bill rule projected for the engine. A day-of-month of 29–31
/// clamps to the last day of shorter months (a user who picks "the 31st"
/// means month end when the 31st doesn't exist); a yearly rule recurs in
/// the month of its [startEpochDay].
final class RecurringRule {
  const RecurringRule({
    required this.id,
    required this.name,
    required this.amountMinor,
    required this.categoryId,
    required this.frequency,
    required this.startEpochDay,
    required this.nextDueEpochDay,
    this.dayOfMonth,
    this.dayOfWeek,
    this.archived = false,
  });

  final int id;
  final String name;
  final int amountMinor;
  final int categoryId;
  final BillFrequency frequency;

  /// Monthly/yearly rules.
  final int? dayOfMonth;

  /// Weekly rules — ISO weekday (Mon=1..Sun=7).
  final int? dayOfWeek;

  final int startEpochDay;
  final int nextDueEpochDay;
  final bool archived;
}

DateTime _date(int epochDay) =>
    DateTime.utc(1970).add(Duration(days: epochDay));

/// The budget layer's name for core's ruler (review 2026-12-15 SHOULD-2).
int _epoch(int year, int month, int day) =>
    epochDay(DateTime.utc(year, month, day));

/// Clamp a day-of-month into a (year, month) that may be shorter.
int clampDay(int year, int month, int day) {
  // The month's length is a calendar fact, asked of core's ruler. The form
  // this replaces — DateTime.utc(y, m + 1).difference(DateTime.utc(y, m))
  // .inDays — is arithmetically fine for two UTC endpoints and is precisely
  // the expression that goes wrong when they are local midnights, so it is
  // not kept here as an example for the next caller to copy.
  final lastDay = daysInMonth(year, month);
  return day > lastDay ? lastDay : day;
}

/// The day-of-month a recurrence anchors on when it stores no explicit one:
/// the day of the rule's own start date.
///
/// This is a rule's meaning, not a default to fall through to — a bill that
/// started on the 15th is a 15th bill. Quarterly and yearly have read it this
/// way since e12 §1; monthly alone answered `1`, so the same rent started on
/// the 15th billed on the 1st as a monthly rule and on the 15th as soon as you
/// switched it to quarterly, moving the due day two weeks and gaining or losing
/// an occurrence at the switch (#93). One expression here, read by all three,
/// so the siblings cannot drift apart again; the Manage/detail label asks this
/// same function rather than inventing its own fallback, because a label that
/// says "1st" beside a due date on the 15th is the same bug wearing a UI hat.
int anchorDay(int startEpochDay) => _date(startEpochDay).day;

/// The next due epoch day strictly after [fromEpochDay] — called once per
/// materialized occurrence (spec §3.4: exactly one per app-open).
int nextDueAfter(RecurringRule rule, int fromEpochDay) {
  switch (rule.frequency) {
    case BillFrequency.weekly:
      final target = rule.dayOfWeek ?? DateTime.monday;
      final d = _date(fromEpochDay + 1);
      return fromEpochDay + 1 + (target - d.weekday + 7) % 7;
    case BillFrequency.biweekly:
      // Every 14 days anchored on the rule's start — the occurrence the
      // user reviewed when they saved (e12 §1); day-of-week/month are
      // unused for this kind.
      final start = rule.startEpochDay;
      if (start > fromEpochDay) return start;
      final k = (fromEpochDay + 14 - start) ~/ 14;
      return start + 14 * k;
    case BillFrequency.monthly:
      final from = _date(fromEpochDay);
      // `?? anchorDay(…)`, not `?? 1` — see anchorDay (#93). The clamp below
      // still applies, so a rule started on the 31st recurs on the 28th in a
      // February rather than skipping to the 1st.
      final day = rule.dayOfMonth ?? anchorDay(rule.startEpochDay);
      var due =
          _epoch(from.year, from.month, clampDay(from.year, from.month, day));
      if (due <= fromEpochDay) {
        final ny = from.month == 12 ? from.year + 1 : from.year;
        final nm = from.month == 12 ? 1 : from.month + 1;
        due = _epoch(ny, nm, clampDay(ny, nm, day));
      }
      return due;
    case BillFrequency.quarterly:
      // Monthly's day-clamp semantics on a 3-month ladder anchored on the
      // start month: Jan→Apr→Jul→Oct from a January start, and a "31st"
      // quarterly bill lands on month end in short months (e12 §1).
      final from = _date(fromEpochDay);
      final anchor = _date(rule.startEpochDay);
      final day = rule.dayOfMonth ?? anchorDay(rule.startEpochDay);
      var idx = from.year * 12 + from.month;
      final ladder = idx - (anchor.year * 12 + anchor.month);
      final rem = ladder % 3; // Dart % is non-negative for a positive divisor
      if (rem != 0) idx += 3 - rem;
      var y = (idx - 1) ~/ 12;
      var m = (idx - 1) % 12 + 1;
      var due = _epoch(y, m, clampDay(y, m, day));
      if (due <= fromEpochDay) {
        idx += 3;
        y = (idx - 1) ~/ 12;
        m = (idx - 1) % 12 + 1;
        due = _epoch(y, m, clampDay(y, m, day));
      }
      return due;
    case BillFrequency.yearly:
      final from = _date(fromEpochDay);
      final anchor = _date(rule.startEpochDay);
      final day = rule.dayOfMonth ?? anchorDay(rule.startEpochDay);
      var due = _epoch(
        from.year,
        anchor.month,
        clampDay(from.year, anchor.month, day),
      );
      if (due <= fromEpochDay) {
        due = _epoch(
          from.year + 1,
          anchor.month,
          clampDay(from.year + 1, anchor.month, day),
        );
      }
      return due;
  }
}
