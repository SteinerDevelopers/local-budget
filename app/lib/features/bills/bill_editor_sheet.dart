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

// #35 — bill rule editor (design e3 §2.3): name, keypad amount (base
// currency), Weekly | Monthly | Yearly + day semantics, category chip,
// Notify switch, start month switcher. Bills are rules, never transactions
// (§3.4); this sheet only stores the rule and schedules its hint (§5).
import 'dart:math' as math;

import 'package:budget/budget.dart' show BillFrequency, anchorDay;
import 'package:core/core.dart' show AppClock, BillFrequencyHint, Currency;
// Full import: the repository API lives in `extension … on LedgerRepository`
// declarations, which a `show` clause would hide.
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:local_budget/design/tokens.dart';
import 'package:local_budget/features/bills/bill_notifier.dart';
import 'package:local_budget/features/bills/bills_service.dart';
import 'package:local_budget/features/ledger/ledger_screen.dart'
    show monthIndexOf, monthTitle;
import 'package:local_budget/features/manage/icon_registry.dart';
import 'package:local_budget/features/quickadd/amount_display.dart';
import 'package:local_budget/features/quickadd/amount_pad.dart';
import 'package:local_budget/features/quickadd/category_chips.dart';
import 'package:local_budget/features/quickadd/keypad.dart';
import 'package:local_budget/features/quickadd/quick_add_sheet.dart'
    show CategoryOption;

/// Add-mode head start: an E7 Insights suggestion (§2.2) or an E11 bill
/// document. The merchant and amount arrive filled; the owner still taps
/// Save — prefills are never applied without a tap. [dueDate] seeds the
/// start month and day-of-month cursor (e11 §4); [fromDocument] only
/// changes the header note, never the save path.
final class BillPrefill {
  const BillPrefill({
    required this.name,
    required this.amountMinor,
    this.dueDate,
    this.frequency,
    this.fromDocument = false,
  });

  final String name;
  final int amountMinor;

  /// Parsed due date (e11) — the first-due cursor for the new rule.
  final DateTime? dueDate;

  /// Recurrence read from the document (e12 §1) — the wizard only passes a
  /// high-confidence hint; it prefills the chip, review stays required.
  final BillFrequencyHint? frequency;

  /// True only for the document route: the editor says where it came from.
  final bool fromDocument;
}

/// [line] non-null = edit mode; add mode starts today with sensible days.
/// [prefill] only applies to add mode ([line] null).
Future<bool?> showBillEditor(
  BuildContext context, {
  required LedgerRepository repository,
  required Currency currency,
  required List<Category> categories,
  BillLine? line,
  BillPrefill? prefill,
}) => showModalBottomSheet<bool>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
  ),
  isDismissible: false,
  builder: (_) => _BillEditorSheet(
    repository: repository,
    currency: currency,
    categories: categories,
    line: line,
    prefill: prefill,
  ),
);

class _BillEditorSheet extends StatefulWidget {
  const _BillEditorSheet({
    required this.repository,
    required this.currency,
    required this.categories,
    required this.line,
    required this.prefill,
  });

  final LedgerRepository repository;
  final Currency currency;
  final List<Category> categories;
  final BillLine? line;
  final BillPrefill? prefill;

  @override
  State<_BillEditorSheet> createState() => _BillEditorSheetState();
}

class _BillEditorSheetState extends State<_BillEditorSheet> {
  late final AmountPad _pad = AmountPad(currency: widget.currency);
  late final TextEditingController _name = TextEditingController(
    text: widget.line?.rule.name ?? widget.prefill?.name ?? '',
  );

  // Edit mode keeps the stored cadence; a document prefill preselects the
  // hint the wizard read (e12 §1); the plain add starts monthly.
  late BillFrequency _freq = widget.line != null
      ? BillFrequency.fromStorage(widget.line!.rule.frequency)
      : widget.prefill?.frequency != null
      ? BillFrequency.fromStorage(widget.prefill!.frequency!.wireName)
      : BillFrequency.monthly;
  // E11 §4: a document's due date seeds the cursor — start month and day
  // come from it, so the first occurrence lands exactly where the bill says.
  late int _dom = widget.line != null
      // An existing rule that stores no day-of-month means its own start day
      // (#93). Seeding from whatever calendar day the editor happens to be
      // opened on would write that day as an explicit one and move the bill by
      // up to a month — silently, on a save the user made to change the amount.
      ? widget.line!.rule.dayOfMonth ??
            anchorDay(storedEpochDay(widget.line!.rule.startMs))
      // A new rule: E11 §4, a document's due date seeds the cursor so the
      // first occurrence lands exactly where the bill says.
      : widget.prefill?.dueDate?.day ?? AppClock.now().day;
  late int _dow =
      widget.line?.rule.dayOfWeek ??
      widget.prefill?.dueDate?.weekday ??
      AppClock.now().weekday;
  late int? _categoryId = widget.line?.rule.categoryId;
  late bool _notify = widget.line?.rule.notify ?? true;
  late int _startIdx = widget.line != null
      ? monthIndexOf(
          DateTime.fromMillisecondsSinceEpoch(widget.line!.rule.startMs),
        )
      : monthIndexOf(widget.prefill?.dueDate ?? AppClock.now());

  bool get _isAdd => widget.line == null;

  /// Z (review 2026-12-12): the sheet stays mounted — and hit-testable —
  /// across every await in `_save` and through the 250 ms pop animation, so
  /// the write carries the codebase's own two latches rather than a third
  /// invention: `_busy` set synchronously before the first await
  /// (`import_wizard_screen.dart:515`) and `_popped` for the pop itself
  /// (`review_sheet.dart:142-144`). Without them a double tap on "Add bill"
  /// inserted two rules, and the recurring engine then materialised the
  /// same bill twice per period.
  bool _busy = false;
  bool _popped = false;

  bool get _canSave =>
      _name.text.trim().isNotEmpty &&
      _pad.money.isPositive &&
      _categoryId != null;

  @override
  void initState() {
    super.initState();
    // The keypad starts from the stored amount (edit) or the suggested
    // average (E7 prefill); same digit-loop seeding either way.
    final minor = widget.line?.rule.amountMinor ?? widget.prefill?.amountMinor;
    if (minor != null && minor > 0) {
      final pow10 = _pow10(widget.currency.minorUnits);
      for (final d in (minor ~/ pow10).toString().split('')) {
        _pad.digit(d);
      }
      final frac = minor % pow10;
      if (frac > 0) {
        _pad.dot();
        var f = frac.toString().padLeft(2, '0');
        if (f.endsWith('0')) f = f.substring(0, f.length - 1);
        for (final d in f.split('')) {
          _pad.digit(d);
        }
      }
    }
  }

  @override
  void dispose() {
    _pad.dispose();
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    // One tap, one write: the latch is set synchronously, before the first
    // await, so a second tap inside the in-flight window returns here
    // instead of inserting a second rule (Z, review 2026-12-12).
    if (_busy || _popped) return;
    setState(() => _busy = true);
    final startMonth = DateTime(2000 + _startIdx ~/ 12, _startIdx % 12 + 1);
    // e12 §1: the biweekly ladder anchors on a date, so the start pins to
    // the picked day of the start month; the engine ignores dayOfMonth for
    // that kind. Everything else starts on the month and recurs by dom/dow.
    final biweekly = _freq == BillFrequency.biweekly;
    final start = biweekly
        ? DateTime(
            startMonth.year,
            startMonth.month,
            math.min(
              _dom,
              DateTime(startMonth.year, startMonth.month + 1, 0).day,
            ),
          )
        : startMonth;
    final name = _name.text.trim();
    // The messenger is resolved before the awaits; the sheet's own context
    // may be gone by the time a failure lands.
    final messenger = ScaffoldMessenger.of(context);
    try {
      // The cursor the rule goes out with. Add mode starts from the picked
      // start month; an edit anchors on the stored cursor re-read below, so
      // the recompute never rewinds a payment booked while this sheet was
      // open (Z: this was a read-modify-write against the `widget.line`
      // snapshot taken when the sheet opened).
      var cursorEpochDay = epochDayOf(start);
      if (!_isAdd) {
        final live = await _liveCursorEpochDay(widget.line!.rule.id);
        if (live != null && live > cursorEpochDay) cursorEpochDay = live;
      }
      final due = dayFromEpoch(
        firstDueOnOrAfter(
          frequency: _freq,
          dayOfMonth: _freq == BillFrequency.weekly || biweekly ? null : _dom,
          dayOfWeek: _freq == BillFrequency.weekly ? _dow : null,
          startEpochDay: cursorEpochDay,
        ),
      );
      final int ruleId;
      if (_isAdd) {
        ruleId = await widget.repository.addRule(
          name: name,
          amountMinor: _pad.money.minorUnits,
          currencyCode: widget.currency.code,
          frequency: _freq.storageKey,
          start: start,
          nextDue: due,
          categoryId: _categoryId,
          dayOfMonth: _freq == BillFrequency.weekly || biweekly ? null : _dom,
          dayOfWeek: _freq == BillFrequency.weekly ? _dow : null,
          notify: _notify,
        );
      } else {
        ruleId = widget.line!.rule.id;
        await widget.repository.updateRule(
          id: ruleId,
          name: name,
          amountMinor: _pad.money.minorUnits,
          frequency: _freq.storageKey,
          start: start,
          nextDue: due,
          categoryId: _categoryId,
          dayOfMonth: _freq == BillFrequency.weekly || biweekly ? null : _dom,
          dayOfWeek: _freq == BillFrequency.weekly ? _dow : null,
          notify: _notify,
        );
        await BillNotifier.cancel(ruleId);
      }
      if (_notify) {
        await BillNotifier.schedule(
          ruleId: ruleId,
          name: name,
          due: due,
          askPermission: true,
        );
      }
    } on Object catch (e) {
      // A failed write says so and re-arms the button — the sheet stays
      // open with what the user typed (same honesty rule as the capture
      // save, AC).
      debugPrint('bill editor save failed: $e');
      messenger
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('That did not work.')));
      if (mounted) setState(() => _busy = false);
      return;
    }
    if (_popped || !mounted) return;
    _popped = true;
    Navigator.of(context).pop(true);
  }

  /// The rule's cursor as stored right now, in epoch days — or null when it
  /// cannot be read. [widget.line] is a snapshot; `markBillPaid` and the
  /// app-open materialise pass both write `nextDueMs` while this sheet is
  /// on screen, so the edit path asks the repository instead of trusting
  /// it. `rules()` is the only rule read the repository exposes; a `ruleById
  /// (id)` would be the cheaper, single-row API
  /// (TODO(review-2026-12-12): add `Future<RecurringRule?> ruleById(int id)`
  /// to `LedgerRepository` so this re-read is one indexed row instead of
  /// the whole table).
  ///
  /// The read is [storedEpochDay] — the one convention function for a stored
  /// cursor — rather than a local-field conversion written out here. The two
  /// agree for these instants, and that is exactly the point: the day this
  /// guard compares has to be the day the writer meant, in every zone.
  Future<int?> _liveCursorEpochDay(int ruleId) async {
    try {
      final live = (await widget.repository.rules(
        includeArchived: true,
      )).where((r) => r.id == ruleId).toList();
      if (live.isEmpty) return null;
      return storedEpochDay(live.single.nextDueMs);
    } on Object catch (e) {
      // The re-read is a guard, not a second source of truth: when it
      // fails, the edit falls back to the sheet's own start anchor.
      debugPrint('bill editor cursor re-read failed: $e');
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    // The bill editor is inherently tall, so it keeps its shipped 92 % of
    // the screen (device feedback 2026-11-04 pm kept the fraction — a
    // shorter sheet buries the pad's bottom row behind the portrait scroll
    // fold, which silently swallows keypad taps). Font-scale slack comes
    // from inside: fixed rows grow with the system font and the keypad
    // gives down to its 4×touch-min scroll floor. In landscape that stack
    // cannot fit the short screen — the tester's stripe of a pad clipped
    // mid-row — so the pad gets its own right-hand pane and the fields
    // scroll beside it.
    final size = MediaQuery.sizeOf(context);
    final height = size.height * 0.92;
    return AnimatedPadding(
      duration: const Duration(milliseconds: 120),
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SizedBox(
        height: height,
        child: Padding(
          // A scroll-controlled sheet sits flush with the physical bottom
          // of the screen — modal useSafeArea deliberately never insets
          // it there — so the system navigation bar is ours to clear
          // (device feedback 2026-11-04 pm: 3-button devices painted
          // "Add bill" underneath the bar).
          padding: EdgeInsets.only(
            bottom: Tokens.space4 + MediaQuery.viewPaddingOf(context).bottom,
          ),
          child: Column(
            children: [
              const SizedBox(height: Tokens.space2),
              _dragBar(context),
              if (_isAdd && widget.prefill?.fromDocument == true)
                // e11 §4 — provenance under the header, before any field.
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  child: Text(
                    'We read this from your document — check it before saving.',
                    key: const Key('bill-prefill-note'),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              _startRow(),
              Expanded(
                child: size.width > size.height ? _landscape() : _portrait(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ---- sheet pieces (same grammar as QuickAdd's sheet) ------------------

  Widget _portrait() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      _fields(),
      // The shell pads only its bottom — every piece insets itself in
      // this sheet — and the hero had no inset: on-device it painted
      // "$36" flush against the screen edge (Coosea capture, 2026-11-05).
      // QuickAdd wraps its whole content at space4; match that here.
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: Tokens.space4),
        child: AmountDisplay(pad: _pad, currency: widget.currency),
      ),
      Expanded(
        // Below 4×touch-min the pad stops growing and scrolls instead of
        // pushing Notify/Save off the sheet — every key stays tappable
        // even at extreme font scales.
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            child: SizedBox(
              height: math.max(box.maxHeight, 4 * Tokens.touchMin),
              child: _keypad(),
            ),
          ),
        ),
      ),
      _notifyTile(),
      _saveButton(),
    ],
  );

  Widget _landscape() => Row(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Expanded(
        flex: 3,
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _fields(),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: Tokens.space4),
                child: AmountDisplay(pad: _pad, currency: widget.currency),
              ),
              _notifyTile(),
              const SizedBox(height: Tokens.space2),
              _saveButton(),
            ],
          ),
        ),
      ),
      const SizedBox(width: Tokens.space2),
      Expanded(flex: 2, child: _keypad()),
    ],
  );

  Widget _fields() => Padding(
    padding: const EdgeInsets.symmetric(horizontal: Tokens.space4),
    child: Column(
      children: [
        TextField(
          key: const Key('bill-name'),
          controller: _name,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(labelText: 'Bill name'),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: Tokens.space3),
        CategoryChips(
          key: const Key('bill-categories'),
          categories: [
            // Bills are expense-only in the model; income categories must
            // not haunt the bill editor (same kind-scope fix as QuickAdd).
            for (final c in widget.categories)
              if (!c.isIncome)
                CategoryOption(c.id, c.name, ManageIcons.of(c.icon, c.name)),
          ],
          selectedId: _categoryId,
          onSelect: (id) => setState(() => _categoryId = id),
          onManage: null,
        ),
        const SizedBox(height: Tokens.space3),
        FittedBox(
          // Five cadences must stay honest-readable on a 360 dp phone: the
          // segment row scales down instead of scrolling off (e12 §1).
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: SegmentedButton<BillFrequency>(
            segments: const [
              ButtonSegment(value: BillFrequency.weekly, label: Text('Weekly')),
              ButtonSegment(
                value: BillFrequency.biweekly,
                label: Text('Biweekly'),
              ),
              ButtonSegment(
                value: BillFrequency.monthly,
                label: Text('Monthly'),
              ),
              ButtonSegment(
                value: BillFrequency.quarterly,
                label: Text('Quarterly'),
              ),
              ButtonSegment(value: BillFrequency.yearly, label: Text('Yearly')),
            ],
            selected: {_freq},
            showSelectedIcon: false,
            onSelectionChanged: (s) => setState(() => _freq = s.first),
          ),
        ),
        const SizedBox(height: Tokens.space2),
        _daySelector(),
      ],
    ),
  );

  Widget _keypad() => Keypad(
    onDigit: (d) => setState(() => _pad.digit(d)),
    onDot: () => setState(() => _pad.dot()),
    onBackspace: () => setState(() => _pad.back()),
  );

  Widget _notifyTile() => SwitchListTile(
    key: const Key('bill-notify'),
    title: const Text('Notify me the morning it is due'),
    secondary: const Icon(Icons.notifications_none),
    value: _notify,
    onChanged: (v) => setState(() => _notify = v),
  );

  Widget _saveButton() => Padding(
    padding: const EdgeInsets.fromLTRB(
      Tokens.space4,
      Tokens.space2,
      Tokens.space4,
      0,
    ),
    child: SizedBox(
      width: double.infinity,
      // min-height, not a tight box: the M3 button grows with the font
      // instead of clipping it.
      height: Tokens.touchMin,
      child: FilledButton(
        key: const Key('bill-save'),
        // `_busy` joins the gate so the in-flight tap has nothing to press
        // (import_wizard_screen.dart:515 pattern; Z, review 2026-12-12).
        onPressed: _canSave && !_busy ? _save : null,
        child: Text(_isAdd ? 'Add bill' : 'Save changes'),
      ),
    ),
  );

  Widget _dragBar(BuildContext context) => Center(
    child: Container(
      width: 32,
      height: 4,
      decoration: BoxDecoration(
        color: Theme.of(
          context,
        ).colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
        borderRadius: BorderRadius.circular(2),
      ),
    ),
  );

  /// Start month switcher (§2.3) — the ledger sheet's chevron pattern.
  Widget _startRow() => SizedBox(
    height: 48,
    child: Row(
      children: [
        IconButton(
          key: const Key('bill-start-prev'),
          icon: const Icon(Icons.chevron_left, size: 28),
          tooltip: 'Earlier month',
          onPressed: () => setState(() => _startIdx -= 1),
        ),
        Expanded(
          child: Center(
            child: Text(
              'Starts ${monthTitle(_startIdx)}',
              style: const TextStyle(
                fontSize: Tokens.bodySize,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ),
        IconButton(
          key: const Key('bill-start-next'),
          icon: const Icon(Icons.chevron_right, size: 28),
          tooltip: 'Later month',
          onPressed: () => setState(() => _startIdx += 1),
        ),
      ],
    ),
  );

  Widget _daySelector() => SizedBox(
    height: 40,
    child: _freq == BillFrequency.weekly
        ? ListView(
            scrollDirection: Axis.horizontal,
            children: [
              for (var d = 1; d <= 7; d++)
                Padding(
                  padding: const EdgeInsets.only(right: Tokens.space2),
                  child: FilterChip(
                    key: Key('dow-$d'),
                    selected: _dow == d,
                    onSelected: (_) => setState(() => _dow = d),
                    label: Text(_wdLabels[d - 1]),
                  ),
                ),
            ],
          )
        : ListView(
            scrollDirection: Axis.horizontal,
            children: [
              for (var d = 1; d <= 31; d++)
                Padding(
                  padding: const EdgeInsets.only(right: Tokens.space2),
                  child: FilterChip(
                    key: Key('dom-$d'),
                    selected: _dom == d,
                    onSelected: (_) => setState(() => _dom = d),
                    label: Text('$d'),
                  ),
                ),
            ],
          ),
  );
}

const List<String> _wdLabels = ['M', 'T', 'W', 'T', 'F', 'S', 'S'];

int _pow10(int n) {
  var p = 1;
  for (var i = 0; i < n; i++) {
    p *= 10;
  }
  return p;
}
