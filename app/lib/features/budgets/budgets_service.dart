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
import 'package:core/core.dart';
import 'package:data/data.dart';

/// One stored category budget with its computed status and the display
/// fields the row needs (design e3 §2.1).
class BudgetLine {
  const BudgetLine({
    required this.row,
    required this.status,
    required this.name,
    required this.iconKey,
  });

  final Budget row;
  final BudgetStatus status;
  final String name;
  final String? iconKey;
}

/// Everything the Budgets tab renders for one visible month (§2.1).
class BudgetsSnapshot {
  const BudgetsSnapshot({
    required this.yearMonth,
    required this.currency,
    required this.rollover,
    required this.overall,
    required this.lines,
    required this.unbudgetedCategories,
    required this.canCopyLastMonth,
    required this.previousMonthName,
  });

  final String yearMonth;
  final Currency currency;

  /// Device-wide rollover switch (`budget_rollover`, default off, §3.3).
  final bool rollover;

  /// The overall target's status; null = no target set → tappable hint row.
  final BudgetStatus? overall;
  final List<BudgetLine> lines;

  /// Non-income categories without a budget this month — the editor's chip
  /// list (§2.2: never offer a duplicate row for the same period).
  final List<Category> unbudgetedCategories;
  final bool canCopyLastMonth;
  final String previousMonthName;
}

/// Loads the visible month: drift rows → engine inputs → statuses
/// (§3.2's mapping layer). Pure reads; every mutation goes through the
/// repository so the sheet can reload from one place.
class BudgetsService {
  BudgetsService(this._repo);

  final LedgerRepository _repo;

  Future<BudgetsSnapshot> load(
    int monthIndex, {
    Currency? currency,
    DateTime? now,
  }) async {
    final clock = now ?? AppClock.now();
    final monthStart = DateTime(2000 + monthIndex ~/ 12, monthIndex % 12 + 1);
    final ym = yearMonthOf(monthStart);
    final base =
        currency ?? Currency.resolve(await _repo.baseCurrency() ?? 'USD');
    final rollover = await _repo.budgetRollover();
    final rows = await _repo.budgetsIn(ym);

    final stored = rollover
        ? await _repo.budgetsBetween(
            yearMonthOf(DateTime(monthStart.year - 26)),
            ym,
          )
        : rows;

    final (rowExists, engineRows, overallByKey) = _buildRowLookups(stored);

    final sameMonth =
        clock.year == monthStart.year && clock.month == monthStart.month;
    final weeklyAnchor = sameMonth ? clock : monthStart;
    BudgetPeriod periodFor(BudgetPeriodType t) => BudgetPeriod(
      t,
      t == BudgetPeriodType.weekly ? weeklyAnchor : monthStart,
    );

    final (from, to, chains, overallRow) = _computeTransactionWindow(
      rows: rows,
      monthStart: monthStart,
      periodFor: periodFor,
      rollover: rollover,
      rowExists: rowExists,
    );

    final hasTarget = overallRow != null;
    if (rows.isEmpty && !hasTarget) {
      // Nothing to sum anywhere: skip the transaction read entirely.
      return _buildEmptySnapshot(ym, base, rollover, rows, monthStart);
    }

    final txs = await _loadTransactions(from, to, base);

    final engine = BudgetEngine(rolloverEnabled: rollover);
    final progressEngine = BudgetEngine();
    final overall = overallRow != null
        ? engine.overallStatus(
            period: periodFor(BudgetPeriodType.monthly),
            targetMinor: overallRow.limitMinor,
            yearMonth: ym,
            targetFor: (p) =>
                overallByKey['-1|${_ymOfDay(p.startDay)}|monthly'],
            transactions: txs,
          )
        : null;

    final cats = await _repo.categories(income: false);
    final lines = _buildBudgetLines(
      rows: rows,
      engineRows: engineRows,
      periodFor: periodFor,
      txs: txs,
      cats: cats,
      ym: ym,
      engine: engine,
      progressEngine: progressEngine,
    );

    final budgeted = {for (final b in rows) b.categoryId};
    final prevYm = yearMonthOf(DateTime(monthStart.year, monthStart.month - 1));
    final prevRows = await _repo.budgetsIn(prevYm);

    return BudgetsSnapshot(
      yearMonth: ym,
      currency: base,
      rollover: rollover,
      overall: overall,
      lines: lines,
      unbudgetedCategories: [
        for (final c in cats)
          if (!budgeted.contains(c.id)) c,
      ],
      canCopyLastMonth: prevRows.any(
        (b) => b.categoryId != null && b.periodType == 'monthly',
      ),
      previousMonthName: _monthNames[(monthStart.month + 10) % 12],
    );
  }

  /// Build row existence set, engine rows map, and overall-by-key map.
  (Set<String>, Map<String, BudgetRow>, Map<String, int>) _buildRowLookups(
    List<Budget> stored,
  ) {
    final rowExists = <String>{};
    final engineRows = <String, BudgetRow>{};
    final overallByKey = <String, int>{};
    for (final b in stored) {
      final key = '${b.categoryId ?? -1}|${b.yearMonth}|${b.periodType}';
      rowExists.add(key);
      final catId = b.categoryId;
      if (catId == null) {
        overallByKey[key] = b.limitMinor;
      } else {
        engineRows[key] = BudgetRow(
          categoryId: catId,
          yearMonth: b.yearMonth,
          type: BudgetPeriodType.fromStorage(b.periodType),
          limitMinor: b.limitMinor,
        );
      }
    }
    return (rowExists, engineRows, overallByKey);
  }

  /// Compute transaction window bounds and chain list.
  (int, int, List<(int, BudgetPeriodType)>, Budget?) _computeTransactionWindow({
    required List<Budget> rows,
    required DateTime monthStart,
    required BudgetPeriod Function(BudgetPeriodType) periodFor,
    required bool rollover,
    required Set<String> rowExists,
  }) {
    var from = dayOf(DateTime.utc(2100));
    var to = 0;
    final chains = <(int, BudgetPeriodType)>[];
    Budget? overallRow;

    for (final b in rows) {
      final type = BudgetPeriodType.fromStorage(b.periodType);
      final p = periodFor(type);
      if (p.startDay < from) from = p.startDay;
      if (p.endDay - 1 > to) to = p.endDay - 1;
      if (b.categoryId == null) {
        overallRow = b;
        chains.add((-1, BudgetPeriodType.monthly));
      } else if (type == BudgetPeriodType.monthly) {
        chains.add((b.categoryId!, type));
      }
    }

    final hasTarget = overallRow != null;
    if (!hasTarget) {
      final m = BudgetPeriod(BudgetPeriodType.monthly, monthStart);
      if (m.startDay < from) from = m.startDay;
      if (m.endDay - 1 > to) to = m.endDay - 1;
    }

    if (rollover) {
      from = _extendWindowForRollover(chains, periodFor, rowExists, from);
    }

    return (from, to, chains, overallRow);
  }

  /// Extend the transaction window backward for rollover chains.
  int _extendWindowForRollover(
    List<(int, BudgetPeriodType)> chains,
    BudgetPeriod Function(BudgetPeriodType) periodFor,
    Set<String> rowExists,
    int currentFrom,
  ) {
    var from = currentFrom;
    for (final (catKey, type) in chains) {
      var p = periodFor(type);
      for (var i = 0; i < 24; i++) {
        final prev = p.previous();
        if (!rowExists.contains(
          '$catKey|${_ymOfDay(prev.startDay)}|${type.storageKey}',
        )) {
          break;
        }
        p = prev;
      }
      if (p.startDay < from) from = p.startDay;
    }
    return from;
  }

  /// Load transactions in the computed window.
  Future<List<EngineTx>> _loadTransactions(
    int from,
    int to,
    Currency base,
  ) async {
    final txs = <EngineTx>[];
    if (from > to) return txs;

    for (final t in await _repo.transactionsInRange(from, to)) {
      final minor = t.currencyCode == base.code
          ? t.amountMinor
          : t.baseAmountMinor;
      if (minor == null) continue;
      txs.add(
        EngineTx(
          dateDays: t.dateDays,
          baseAmountMinor: minor,
          categoryId: t.categoryId ?? -1,
          isIncome: t.isIncome,
          isGoalTransfer: t.goalId != null,
        ),
      );
    }
    return txs;
  }

  /// Build budget lines with statuses.
  List<BudgetLine> _buildBudgetLines({
    required List<Budget> rows,
    required Map<String, BudgetRow> engineRows,
    required BudgetPeriod Function(BudgetPeriodType) periodFor,
    required List<EngineTx> txs,
    required List<Category> cats,
    required String ym,
    required BudgetEngine engine,
    required BudgetEngine progressEngine,
  }) {
    final catById = {for (final c in cats) c.id: c};
    final lines = <BudgetLine>[];

    for (final b in rows) {
      final catId = b.categoryId;
      if (catId == null) continue;
      final type = BudgetPeriodType.fromStorage(b.periodType);
      final status = (type == BudgetPeriodType.monthly ? engine : progressEngine)
          .statusFor(
            period: periodFor(type),
            row: engineRows['$catId|$ym|${type.storageKey}']!,
            rowFor: (p) =>
                engineRows['$catId|${_ymOfDay(p.startDay)}|${type.storageKey}'],
            transactions: txs,
          );
      final cat = catById[catId];
      lines.add(
        BudgetLine(
          row: b,
          status: status,
          name: cat?.name ?? 'Deleted category',
          iconKey: cat?.icon,
        ),
      );
    }

    lines.sort((a, b) {
      final byOrder = (catById[a.row.categoryId]?.sortOrder ?? 9999).compareTo(
        catById[b.row.categoryId]?.sortOrder ?? 9999,
      );
      return byOrder != 0 ? byOrder : a.name.compareTo(b.name);
    });

    return lines;
  }

  /// Build an empty snapshot when there are no rows and no target.
  Future<BudgetsSnapshot> _buildEmptySnapshot(
    String ym,
    Currency base,
    bool rollover,
    List<Budget> rows,
    DateTime monthStart,
  ) async {
    final cats = await _repo.categories(income: false);
    final prevYm = yearMonthOf(DateTime(monthStart.year, monthStart.month - 1));
    final prevRows = await _repo.budgetsIn(prevYm);

    return BudgetsSnapshot(
      yearMonth: ym,
      currency: base,
      rollover: rollover,
      overall: null,
      lines: [],
      unbudgetedCategories: cats,
      canCopyLastMonth: prevRows.any(
        (b) => b.categoryId != null && b.periodType == 'monthly',
      ),
      previousMonthName: _monthNames[(monthStart.month + 10) % 12],
    );
  }

  /// §2.1 'Copy October's budgets': insert-only — a category that already
  /// has a monthly limit this month keeps its own number.
  Future<void> copyLastMonth(int monthIndex) async {
    final monthStart = DateTime(2000 + monthIndex ~/ 12, monthIndex % 12 + 1);
    final ym = yearMonthOf(monthStart);
    final prevYm = yearMonthOf(DateTime(monthStart.year, monthStart.month - 1));
    // The read, the filter and the writes are one store transaction now
    // (finding AE); see LedgerRepository.copyMonthlyBudgets.
    await _repo.copyMonthlyBudgets(fromYearMonth: prevYm, toYearMonth: ym);
  }

  static String _ymOfDay(int epochDay) {
    final d = DateTime.fromMillisecondsSinceEpoch(
      epochDay * Duration.millisecondsPerDay,
      isUtc: true,
    );
    return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';
  }

  static const List<String> _monthNames = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
}

/// The `+$20.00 from Oct` badge (§3.3) — absent when carry is 0. The
/// minus sign is U+2212 like every other money surface (decision: tabular).
String carryBadge(BudgetStatus status, Currency currency) {
  final carry = status.carryMinor;
  if (carry == 0) return '';
  final sign = carry > 0 ? '+' : '\u2212';
  return '$sign${Money(carry.abs(), currency).format()}';
}
