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

// #35 — occurrence detail sheet (design e3 §2.3 "Row tap"). The row's only
// actions: Mark paid (§3.4's explicit materialization — a real transaction
// through QuickAdd's path), Edit rule, Delete rule.
// Full import: the repository API lives in `extension … on LedgerRepository`
// declarations, which a `show` clause would hide.
// The recurrence's own anchor day, so this label and the due-date arithmetic
// read a missing day-of-month the same way (#93).
import 'package:budget/budget.dart' show anchorDay;
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:local_budget/design/tokens.dart';
import 'package:local_budget/features/bills/bill_notifier.dart';
import 'package:local_budget/features/bills/bills_service.dart';
import 'package:local_budget/features/manage/icon_registry.dart';

/// The day-of-month the detail sheet prints for a rule: the stored one, or the
/// day of the rule's own start date — the same read `nextDueAfter` makes, so a
/// rule that stores no day cannot be labelled "1st" while it bills on the 15th
/// (#93). Separated from the label so the test can pin the contract between the
/// sheet and the recurrence engine without pumping a widget.
@visibleForTesting
int displayDayOfMonth({required int? dayOfMonth, required int startMs}) =>
    dayOfMonth ?? anchorDay(storedEpochDay(startMs));

/// Returns a result token: 'paid' | 'deleted' | 'edit' | null.
Future<String?> showBillDetail(
  BuildContext context, {
  required LedgerRepository repository,
  required BillLine line,
  required List<Category> categories,
}) => showModalBottomSheet<String>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
  ),
  builder: (_) => _BillDetailSheet(
    repository: repository,
    line: line,
    categories: categories,
  ),
);

class _BillDetailSheet extends StatefulWidget {
  const _BillDetailSheet({
    required this.repository,
    required this.line,
    required this.categories,
  });

  final LedgerRepository repository;
  final BillLine line;
  final List<Category> categories;

  @override
  State<_BillDetailSheet> createState() => _BillDetailSheetState();
}

class _BillDetailSheetState extends State<_BillDetailSheet> {
  LedgerRepository get repository => widget.repository;
  BillLine get line => widget.line;

  /// AA (review 2026-12-12): the sheet stays mounted — and hit-testable —
  /// across the await of every action it offers, so `Mark paid` tapped twice
  /// booked the payment twice. Same two latches as the rest of the family:
  /// `_busy` set synchronously before the first await
  /// (`import_wizard_screen.dart:503-515`), `_popped` for the pop itself
  /// (`review_sheet.dart:142-144`).
  bool _busy = false;
  bool _popped = false;

  /// One tap starts at most one [action]; a failure is shown instead of
  /// being a silent no-op, and only a completed action pops with [result].
  Future<void> _act(Future<void> Function() action, String result) async {
    if (_busy || _popped) return;
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await action();
    } on Object catch (e) {
      debugPrint('bill detail “$result” failed: $e');
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('That did not work.')));
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (_popped || !mounted) return;
    _popped = true;
    Navigator.of(context).pop(result);
  }

  String get _frequencyText {
    final r = line.rule;
    final dom = displayDayOfMonth(dayOfMonth: r.dayOfMonth, startMs: r.startMs);
    return switch (r.frequency) {
      'weekly' => 'Weekly · ${billWeekdayShort(r.dayOfWeek ?? 1)}',
      // e12 §1: the biweekly ladder anchors on the rule's start date.
      'biweekly' => 'Every 2 weeks · from ${_startDay(r.startMs)}',
      'quarterly' => 'Quarterly · every ${_nth(dom)}',
      'yearly' => 'Yearly · every ${_nth(dom)}',
      _ => 'Monthly · ${_nth(dom)}',
    };
  }

  static const _moShort = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  String _startDay(int startMs) {
    final d = DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true);
    return '${_moShort[d.month - 1]} ${d.day}';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final cat = line.category;
    return Padding(
      // The sheet's Delete row is the last thing it paints — it must
      // clear the nav bar strip (Tokens.sheetBottomInset; device
      // feedback 2026-11-04 pm second wave).
      padding: EdgeInsets.fromLTRB(
        Tokens.space4,
        Tokens.space2,
        Tokens.space4,
        Tokens.space4 + Tokens.sheetBottomInset(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Container(
              width: 32,
              height: 4,
              decoration: BoxDecoration(
                color: scheme.onSurfaceVariant.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ),
          const SizedBox(height: Tokens.space4),
          Row(
            children: [
              Icon(
                ManageIcons.of(cat?.icon, cat?.name ?? line.rule.name),
                size: 28,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: Tokens.space3),
              Expanded(
                child: Text(
                  line.rule.name,
                  style: const TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(
                line.amount.format(),
                style: const TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: Tokens.space3),
          Text.rich(
            TextSpan(
              children: [
                TextSpan(text: line.isStale ? 'Paused? ' : 'Due '),
                TextSpan(
                  text: line.dueText,
                  style: line.isOverdue
                      ? TextStyle(
                          color: scheme.error,
                          fontWeight: FontWeight.w600,
                        )
                      : null,
                ),
                TextSpan(
                  text: ' · ${line.rule.notify ? 'notified' : 'silent'}',
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
            style: const TextStyle(fontSize: Tokens.bodySize),
          ),
          const SizedBox(height: Tokens.space1),
          Text(
            _frequencyText,
            style: Tokens.labelCaps(
              context,
            ).copyWith(fontSize: 13, color: scheme.onSurfaceVariant),
          ),
          const SizedBox(height: Tokens.space5),
          if (line.isStale) ...[
            // §3.4: a rule this stale never auto-inserts; the sheet asks
            // "paused?" and lets the user answer either way.
            Text(
              'This bill hasn’t come due in over a year. Resume it, or pause '
              'it so it stops asking.',
              style: Tokens.body(context),
            ),
            const SizedBox(height: Tokens.space3),
            FilledButton.icon(
              key: const Key('bill-resume'),
              icon: const Icon(Icons.play_arrow, size: 20),
              label: const Text('Resume from today'),
              onPressed: _busy
                  ? null
                  : () => _act(() => resumeBill(repository, line), 'resumed'),
            ),
            const SizedBox(height: Tokens.space2),
            TextButton.icon(
              key: const Key('bill-pause'),
              icon: const Icon(Icons.pause, size: 20),
              label: const Text('Pause this bill'),
              onPressed: _busy
                  ? null
                  : () => _act(() => pauseBill(repository, line), 'paused'),
            ),
          ] else
            FilledButton.icon(
              key: const Key('bill-mark-paid'),
              icon: const Icon(Icons.check, size: 20),
              label: const Text('Mark paid'),
              onPressed: _busy
                  ? null
                  : () => _act(() => markBillPaid(repository, line), 'paid'),
            ),
          const SizedBox(height: Tokens.space2),
          TextButton.icon(
            key: const Key('bill-edit'),
            icon: const Icon(Icons.edit_outlined, size: 20),
            label: const Text('Edit rule'),
            onPressed: () => Navigator.of(context).pop('edit'),
          ),
          TextButton.icon(
            key: const Key('bill-delete'),
            icon: const Icon(Icons.delete_outline, size: 20),
            style: TextButton.styleFrom(foregroundColor: scheme.error),
            label: const Text('Delete rule'),
            onPressed: () async {
              final ok = await showDialog<bool>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('Delete this bill?'),
                  content: const Text(
                    'The rule goes away. Payments already recorded stay '
                    'in your list.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: const Text('Cancel'),
                    ),
                    FilledButton(
                      key: const Key('bill-delete-confirm'),
                      onPressed: () => Navigator.pop(ctx, true),
                      child: const Text('Delete'),
                    ),
                  ],
                ),
              );
              if (ok != true) return;
              await BillNotifier.cancel(line.rule.id);
              await repository.deleteRule(line.rule.id);
              if (context.mounted) Navigator.of(context).pop('deleted');
            },
          ),
        ],
      ),
    );
  }
}

String _nth(int day) => switch (day) {
  1 => '1st',
  2 => '2nd',
  3 => '3rd',
  21 => '21st',
  22 => '22nd',
  23 => '23rd',
  31 => '31st',
  _ => '${day}th',
};
