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

// #35 — projection of stored bill rules for the Bills tab (design e3 §2.3)
// plus the mark-paid path (§3.4's explicit, immediate sibling of lazy
// materialization). Pure-ish: repository in, view-ready rows out.
import 'package:budget/budget.dart' as bud;
import 'package:core/core.dart' show AppClock, Currency, Money;
// Full import: the repository API lives in `extension … on LedgerRepository`
// declarations, which a `show` clause would hide.
import 'package:data/data.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:local_budget/features/bills/bill_notifier.dart';

/// A calendar date (local semantics) for an engine epoch day. (`epochDayOf`
/// itself is the data package's helper — one definition, reused here.)
DateTime dayFromEpoch(int epochDay) {
  final u = DateTime.utc(1970).add(Duration(days: epochDay));
  return DateTime(u.year, u.month, u.day);
}

/// The calendar day a stored cursor instant (`nextDueMs`, `startMs`) stands for
/// — the mirror of [dayFromEpoch], and it has to be one.
///
/// Those columns are written from [dayFromEpoch]'s result: this file at :193,
/// :318 and :357, the editor at bill_editor_sheet.dart:234, and `addRule`'s
/// `start` is a `DateTime(y, m, d)` the picker built. Every one of them is a
/// **local** midnight, which is what [dayFromEpoch]'s own doc says it returns.
/// So the read has to convert back to local and take the fields.
///
/// Dividing the milliseconds by a day — `nextDueMs ~/ 86400000`, what all six
/// sites here did until 2026-12-14 — asks the **UTC** calendar instead, and a
/// Berlin local midnight is 23:00Z of the day before. East of Greenwich every
/// bill therefore read one day young: the Bills tab showed a due date that had
/// not arrived yet, `billDueState` called an overdue bill merely due-soon, and
/// the app-open pass materialised a day late. West of Greenwich the division
/// agrees by luck, which is why six months of UTC-pinned CI never saw it. The
/// Berlin leg of the TZ matrix (review ledger item 7) is what caught it.
///
/// [epochDayOf] is zone-stable by construction — it reads Y/M/D fields and
/// rebuilds them in UTC — so this is correct in every zone rather than merely
/// at UTC, and it survives a DST gap where local midnight does not exist (the
/// picker's `DateTime(y, m, d)` yields 01:00 the same day there too).
int storedEpochDay(int storedMs) =>
    epochDayOf(DateTime.fromMillisecondsSinceEpoch(storedMs));

enum BillDueState { overdue, dueSoon, later }

/// §2.3 color rules: overdue → `error`, due within 3 days → bold, else plain.
BillDueState billDueState(int dueEpoch, int todayEpoch) {
  if (dueEpoch < todayEpoch) return BillDueState.overdue;
  return dueEpoch - todayEpoch <= 3 ? BillDueState.dueSoon : BillDueState.later;
}

const List<String> _wdShort = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const List<String> _moShort = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// `Wed 5 Nov` for an epoch day (spec sample: "Due Wed 5 Nov").
String billDueText(int epochDay) {
  final d = dayFromEpoch(epochDay);
  return '${_wdShort[d.weekday - 1]} ${d.day} ${_moShort[d.month - 1]}';
}

/// `Wed` for an ISO weekday (Mon=1), used by weekly chips and rule text.
String billWeekdayShort(int isoWeekday) => _wdShort[(isoWeekday - 1) % 7];

/// A rule joined with its category and pre-computed due presentation.
final class BillLine {
  const BillLine({
    required this.rule,
    required this.category,
    required this.due,
    required this.dueEpoch,
    required this.state,
    required this.amount,
    this.isStale = false,
  });

  final RecurringRule rule;
  final Category? category;
  final DateTime due;
  final int dueEpoch;
  final BillDueState state;
  final Money amount;

  /// Over [bud.kStaleAfterDays] days past due (§3.4: the app-open pass
  /// surfaces "paused?" for these instead of inserting).
  final bool isStale;

  String get dueText => billDueText(dueEpoch);
  bool get isOverdue => state == BillDueState.overdue;
  bool get isDueSoon => state == BillDueState.dueSoon;
}

/// Rules from the repository (already oldest-first — overdue lead the list,
/// §2.3) projected against [now]. Unknown category ids simply render
/// without a chip rather than dropping the bill.
Future<List<BillLine>> loadBillLines(
  LedgerRepository repo, {
  DateTime? now,
}) async {
  final today = now ?? AppClock.now();
  final todayEpoch = epochDayOf(today);
  final rules = await repo.rules();
  if (rules.isEmpty) return const [];
  final cats = {for (final c in await repo.categories()) c.id: c};
  return [
    for (final r in rules)
      BillLine(
        rule: r,
        category: cats[r.categoryId],
        due: dayFromEpoch(storedEpochDay(r.nextDueMs)),
        dueEpoch: storedEpochDay(r.nextDueMs),
        state: billDueState(storedEpochDay(r.nextDueMs), todayEpoch),
        isStale: todayEpoch - storedEpochDay(r.nextDueMs) > bud.kStaleAfterDays,
        amount: Money(r.amountMinor, Currency.resolve(r.currencyCode)),
      ),
  ];
}

/// Engine projection of a stored rule (the engine never sees drift rows).
bud.RecurringRule engineRule(RecurringRule r) => bud.RecurringRule(
  id: r.id,
  name: r.name,
  amountMinor: r.amountMinor,
  categoryId: r.categoryId ?? -1,
  frequency: bud.BillFrequency.fromStorage(r.frequency),
  dayOfMonth: r.dayOfMonth,
  dayOfWeek: r.dayOfWeek,
  startEpochDay: storedEpochDay(r.startMs),
  nextDueEpochDay: storedEpochDay(r.nextDueMs),
  archived: r.archived,
);

/// The first occurrence on or after [fromEpochDay] (default: the anchor day).
///
/// Two different days live in this call, and conflating them was the bug (#93).
/// [startEpochDay] is the rule's own start — the anchor that decides *which*
/// day of the month a rule with no stored day means, which months a quarterly
/// ladder steps through, and where a biweekly ladder's 14-day phase begins.
/// [fromEpochDay] is only where the search starts. `resumeBill` passed today for
/// both, so pressing Resume re-anchored the rule: a rule storing no day moved to
/// today's day of the month, and a biweekly or quarterly rule lost the ladder
/// e12 §1 calls "the occurrence the user reviewed when they saved".
/// [bud.nextDueAfter] is strictly after its second argument, so running it from
/// the day before the floor answers exactly "on or after the floor".
int firstDueOnOrAfter({
  required bud.BillFrequency frequency,
  required int startEpochDay,
  int? fromEpochDay,
  int? dayOfMonth,
  int? dayOfWeek,
}) => bud.nextDueAfter(
  bud.RecurringRule(
    id: 0,
    name: '',
    amountMinor: 0,
    categoryId: -1,
    frequency: frequency,
    dayOfMonth: dayOfMonth,
    dayOfWeek: dayOfWeek,
    startEpochDay: startEpochDay,
    nextDueEpochDay: startEpochDay,
  ),
  (fromEpochDay ?? startEpochDay) - 1,
);

/// Mark paid (§3.4): one real transaction *as if typed by the user* through
/// the exact QuickAdd repository path, back-dated to the occurrence's own
/// day, then the rule's cursor advances and the reminder re-schedules.
/// Returns the day the payment landed on.
Future<DateTime> markBillPaid(
  LedgerRepository repo,
  BillLine line, {
  bool reschedule = true,
}) async {
  final r = line.rule;
  final acc = await repo.defaultAccount();
  final nextEpoch = bud.nextDueAfter(engineRule(r), line.dueEpoch);
  // One transaction in the store, with an occurrence marker deciding whether
  // anything is written at all (finding AA). These were three separate calls:
  // a phone that reclaimed memory between the insert and the cursor advance
  // left the rule due again, and the next tap booked the same rent twice.
  // The marker outlives the cursor, so a restore that rewinds the cursor
  // cannot re-open an occurrence that was genuinely paid.
  //
  // A repeat call therefore books nothing and still returns the day the
  // payment landed on. What it cannot do yet is *say* "already paid" — that
  // sentence is user-facing copy and an owner gate (Law 4), so the UI keeps
  // its current wording until the owner rules on it.
  await repo.recordBillPayment(
    ruleId: r.id,
    dueEpochDay: line.dueEpoch,
    accountId: acc.id,
    date: line.due,
    amount: line.amount,
    categoryId: r.categoryId,
    note: 'Bill: ${r.name}',
    nextDue: dayFromEpoch(nextEpoch),
  );
  if (reschedule && r.notify) {
    // Inert until the app shell bootstraps BillNotifier — tests never
    // reach a method channel. 'Paid' is a tap: it may ask for reminders.
    await BillNotifier.schedule(
      ruleId: r.id,
      name: r.name,
      due: dayFromEpoch(nextEpoch),
      askPermission: true,
    );
  }
  return line.due;
}

/// Result of one app-open materialization pass (§3.4).
final class MaterializeOutcome {
  const MaterializeOutcome({
    required this.insertedRuleIds,
    required this.pausedRuleIds,
    required this.rearmedRuleIds,
    required this.skipped,
  });

  /// Rules whose occurrence was inserted this pass, oldest first.
  final List<int> insertedRuleIds;

  /// Rules >365 days stale — surfaced as "paused?", never inserted (§3.4).
  final List<int> pausedRuleIds;

  /// Rules re-armed with their still-future reminder (owner ruling B + A,
  /// review ledger item 1): the sweep's selection, in rule order.
  final List<int> rearmedRuleIds;

  /// The pass was a no-op: same calendar day already ran, or a pass is
  /// already in flight (rapid resumes, issue #36).
  final bool skipped;
}

/// Rules whose reminder this pass re-arms: notify on, not archived, and a
/// stored due day still in the future relative to [todayEpoch]. Past-due
/// rules are excluded because the materialise loop above already advanced
/// them and armed their new occurrence. Pure so the selection is testable
/// without the notifications plugin (same hermetic rule as bill_notifier_test).
///
/// The day is read with [storedEpochDay] over the stored instant, never by
/// dividing the milliseconds: `nextDueMs` is written by [dayFromEpoch], which
/// returns a **local** midnight, so a division asks the UTC calendar and reads
/// one day young east of Greenwich — a Berlin rule would have been re-armed for
/// the day before its due date. This branch used to restate that read so it was
/// correct on its own base; !91 landed the helper on `main`, so it calls it.
List<RecurringRule> rulesToRearm(
  List<RecurringRule> rules, {
  required int todayEpoch,
}) => [
  for (final r in rules)
    if (r.notify && !r.archived && storedEpochDay(r.nextDueMs) > todayEpoch) r,
];

/// The sweep itself: select and re-arm, once per process. Silent (no
/// askPermission — F5: a machine's decision never interrupts a person for
/// consent). Returns the selected rules so the outcome can report them.
Future<List<RecurringRule>> _sweepRearms(
  LedgerRepository repo,
  int todayEpoch,
) async {
  if (_rearmSwept) return const [];
  _rearmSwept = true;
  final toRearm = rulesToRearm(await repo.rules(), todayEpoch: todayEpoch);
  for (final r in toRearm) {
    await BillNotifier.schedule(
      ruleId: r.id,
      name: r.name,
      // The stored instant is already the day to fire on (a local midnight, by
      // dayFromEpoch's contract); rebuilding it through epoch days and back
      // would reintroduce the UTC-calendar read the predicate above avoids.
      due: DateTime.fromMillisecondsSinceEpoch(r.nextDueMs),
    );
  }
  return toRearm;
}

bool _materializeRunning = false;

/// Once-per-process latch for the re-arm sweep (owner ruling B + A, review
/// ledger item 1). Per-process is the right key because a new process is what
/// a reboot guarantees — Android discards pending notifications at reboot, so
/// the first time any code path reaches the bills pass after launch is exactly
/// when the reminders lost to the reboot must be re-armed. Not persisted: the
/// point is that *this* process has not swept yet.
bool _rearmSwept = false;

/// Test seam: pretend the process just started (a reboot) so the next pass
/// sweeps again. The latch is file-local and unpersisted by design.
@visibleForTesting
void resetRearmSweepLatch() => _rearmSwept = false;

/// The app-open pass (§3.4): rules with `nextDue ≤ today` get one
/// as-if-manual transaction (source `manual`, note `Bill: <name>`) through
/// the same repository path QuickAdd uses, and their cursor advances —
/// one occurrence per rule per pass, oldest first, never a backfill dump.
/// Idempotent under rapid resumes: at most one pass per calendar day, and
/// concurrent calls never race each other. [now] is injectable for tests.
/// Warm resume's materialize pass, under the same wall-clock bound the cold
/// boot puts on it (`main.dart`, §3.4) and with the throw caught (finding AH).
///
/// The observer used to call [materializeDueBills] bare: on a locked or wedged
/// store the resume kept a pending future forever *and* the rejection escaped
/// as an unhandled async error. Bounding it means the resumed frame is the
/// user's again; the bill is still a Due row and the next open replays the
/// pass (§5 ethos — a reminder that did not compute is not a reminder that
/// was dismissed).
///
/// What the bound does **not** do is clear the service's own in-flight latch:
/// that is released when the abandoned pass finishes, so a pass wedged on a
/// locked database keeps this process from materialising again until the lock
/// clears. Pre-existing behaviour, stated here rather than quietly widened:
// TODO(review-2026-12-12): give [materializeDueBills] a deadline that releases
/// the latch, which needs the write path to be cancellable first.
///
/// Returns null when the pass was bounded or failed; never throws.
Future<MaterializeOutcome?> materializeOnResume(
  LedgerRepository repo, {
  Duration bound = const Duration(seconds: 10),
}) async {
  try {
    return await materializeDueBills(repo).timeout(bound);
  } on Object catch (e) {
    debugPrint('warm bill pass skipped: $e');
    return null;
  }
}

Future<MaterializeOutcome> materializeDueBills(
  LedgerRepository repo, {
  DateTime? now,
}) async {
  if (_materializeRunning) {
    return const MaterializeOutcome(
      insertedRuleIds: [],
      pausedRuleIds: [],
      rearmedRuleIds: [],
      skipped: true,
    );
  }
  _materializeRunning = true;
  try {
    final today = now ?? AppClock.now();
    final todayEpoch = epochDayOf(today);
    final last = await repo.billsLastMaterializeMs();
    if (last != null &&
        epochDayOf(DateTime.fromMillisecondsSinceEpoch(last)) == todayEpoch) {
      // Day-gate hit: materialisation is a no-op, but the sweep still runs —
      // this is the common reboot shape (pass ran earlier today, phone
      // rebooted, user reopens the app). Once per process, whichever path
      // reaches it first.
      final toRearm = await _sweepRearms(repo, todayEpoch);
      return MaterializeOutcome(
        insertedRuleIds: const [],
        pausedRuleIds: const [],
        rearmedRuleIds: [for (final r in toRearm) r.id],
        skipped: true,
      );
    }
    const outcome = MaterializeOutcome(
      insertedRuleIds: [],
      pausedRuleIds: [],
      rearmedRuleIds: [],
      skipped: false,
    );
    final rules = await repo.rules();
    if (rules.isEmpty) {
      await repo.setBillsLastMaterializeMs(today.millisecondsSinceEpoch);
      return outcome;
    }
    final byId = {for (final r in rules) r.id: r};
    final plan = bud.planMaterialization(
      rules: [for (final r in rules) engineRule(r)],
      todayEpochDay: todayEpoch,
    );
    final acc = await repo.defaultAccount();
    final bookedRuleIds = <int>[];
    for (final occ in plan.due) {
      // Oldest-first order is the engine's contract (materialize.dart).
      final r = byId[occ.ruleId]!;
      // Book through the same call the manual "Mark paid" sheet uses: the
      // transaction, the cursor and the occurrence marker in ONE database
      // transaction, with the marker deciding whether anything happens
      // (review 2026-12-12, finding AA). This pass used to make two
      // autocommitted writes — insert, then advance — and the day-gate is
      // written only after the whole loop, so a phone reclaimed mid-loop left
      // the rule due and the next boot booked the same rent a second time.
      // The plan asks only `archived` / `nextDueEpochDay > today`, so nothing
      // here knew the occurrence was already in the ledger; the marker is the
      // only value that does, which is also what makes a restore that rewinds
      // the cursor safe. One consequence of reusing that path: the marker is
      // permanent per (rule, day), exactly as it is for the manual sheet, so
      // editing a rule whose occurrence is already booked never re-books that
      // day automatically — the person corrects the row, as they do today.
      final booked = await repo.recordBillPayment(
        ruleId: r.id,
        dueEpochDay: occ.dueEpochDay,
        accountId: acc.id,
        date: dayFromEpoch(occ.dueEpochDay),
        amount: Money(occ.amountMinor, Currency.resolve(r.currencyCode)),
        nextDue: dayFromEpoch(occ.nextDueEpochDay),
        categoryId: r.categoryId,
        note: 'Bill: ${r.name}',
      );
      if (!booked) {
        // The occurrence is already in the ledger, and `recordBillPayment`
        // returned false before it touched anything — including the cursor
        // (ledger_repository.dart:866). The cursor that pulled this rule into
        // the plan is a PAST day, and past is permanent here: the plan keeps
        // yielding it, and `rulesToRearm` only selects rules whose stored day
        // is strictly after today (bills_service.dart:270), so the rule would
        // read as due on every open from now on with no reminder ever armed
        // again. Advance it. This cannot move a cursor backwards: the plan
        // emits `nextDueEpochDay = nextDueAfter(rule, stored day)`, strictly
        // after the stored day, so whatever a restore left behind moves
        // forward to the occurrence after the one already paid.
        await repo.updateRuleDue(
          id: r.id,
          nextDue: dayFromEpoch(occ.nextDueEpochDay),
        );
        continue;
      }
      bookedRuleIds.add(r.id);
      if (r.notify) {
        // Background materialization (boot/resume) schedules silently —
        // a machine's decision never interrupts a person for consent (F5).
        // A marker hit skips this call too, and is covered rather than lost:
        // the cursor is advanced to a future day just above, and the sweep
        // below selects exactly `notify && !archived && future` rules once per
        // process, so the next occurrence gets its reminder from there.
        await BillNotifier.schedule(
          ruleId: r.id,
          name: r.name,
          due: dayFromEpoch(occ.nextDueEpochDay),
        );
      }
    }
    // Re-arm sweep (owner ruling B + A, review ledger item 1): Android
    // discards pending notifications at reboot, and the materialise loop
    // above only arms rules that came due *this* pass — a future-due rule's
    // reminder was lost with the process. Re-arm those silently: no
    // askPermission, same background-schedules-silently rule as the loop
    // (F5). Idempotent by construction: BillNotifier.schedule keys the
    // plugin slot on the rule id and its past-trigger guard drops a fire at
    // or before now, so re-arming the same future date replaces the pending
    // notification instead of stacking a second one. The latch makes it once
    // per process — the day-gate path above sweeps too, first path wins.
    final toRearm = await _sweepRearms(repo, todayEpoch);
    await repo.setBillsLastMaterializeMs(today.millisecondsSinceEpoch);
    return MaterializeOutcome(
      insertedRuleIds: bookedRuleIds,
      pausedRuleIds: plan.pausedRuleIds,
      rearmedRuleIds: [for (final r in toRearm) r.id],
      skipped: false,
    );
  } finally {
    _materializeRunning = false;
  }
}

/// The user's answer to "paused?" (§3.4): roll the cursor forward to the
/// first occurrence on or after today and re-arm the reminder — the rule
/// survives, the stale backlog does not.
Future<void> resumeBill(
  LedgerRepository repo,
  BillLine line, {
  DateTime? now,
}) async {
  final today = now ?? AppClock.now();
  final r = line.rule;
  final next = firstDueOnOrAfter(
    frequency: bud.BillFrequency.fromStorage(r.frequency),
    dayOfMonth: r.dayOfMonth,
    dayOfWeek: r.dayOfWeek,
    // The rule keeps its own anchor; today is only where the search starts.
    // Passing today for both re-anchored the rule on every Resume (#93): a rule
    // with no stored day jumped to today's day of the month, and a biweekly or
    // quarterly rule lost the phase its start date defines (e12 §1).
    startEpochDay: storedEpochDay(r.startMs),
    fromEpochDay: epochDayOf(today),
  );
  await repo.updateRuleDue(id: r.id, nextDue: dayFromEpoch(next));
  if (r.notify) {
    // Resume is a tap: it may ask for reminders (F5).
    await BillNotifier.schedule(
      ruleId: r.id,
      name: r.name,
      due: dayFromEpoch(next),
      askPermission: true,
    );
  }
}

/// The other answer: the rule stops reminding and leaves the list. Nothing
/// is deleted — paid history stays (same guarantee as delete).
Future<void> pauseBill(LedgerRepository repo, BillLine line) async {
  await BillNotifier.cancel(line.rule.id);
  await repo.archiveRule(line.rule.id);
}
