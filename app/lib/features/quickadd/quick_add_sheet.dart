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

import 'dart:math' as math;

import 'package:core/core.dart';
import 'package:flutter/material.dart';

import 'package:local_budget/design/tokens.dart';
import 'package:local_budget/features/ledger/day_label.dart';
import 'package:local_budget/features/ledger/view_models.dart';
import 'package:local_budget/features/quickadd/amount_display.dart';
import 'package:local_budget/features/quickadd/amount_pad.dart';
import 'package:local_budget/features/quickadd/category_chips.dart';
import 'package:local_budget/features/quickadd/currency_choice_sheet.dart';
import 'package:local_budget/features/quickadd/keypad.dart';
import 'package:local_budget/features/quickadd/quick_add_draft.dart';

/// A category as QuickAdd renders it (icon + label). #18 sources these from
/// drift; the sheet only consumes the list.
@immutable
class CategoryOption {
  const CategoryOption(this.id, this.name, this.icon, {this.isIncome = false});
  final int id;
  final String name;
  final IconData icon;

  /// Drives the kind-filtered chip rows (Ravn feedback, 2026-11-15): the
  /// sheet shows income chips only while Income is selected, and vice versa.
  final bool isIncome;
}

/// Result of a QuickAdd save — everything #17's repository insert needs.
@immutable
class NewEntry {
  const NewEntry({
    required this.kind,
    required this.categoryId,
    required this.amount,
    required this.day,
    this.note,
  });

  final EntryKind kind;
  final int categoryId;
  final Money amount;
  final DateTime day;
  final String? note;
}

/// Opens QuickAdd (design §2.2). Cold opens default to Expense/no category;
/// pass the previous save's kind+categoryId to reopen "warm" — rapid second
/// entry is a §2.2 requirement, and the Ledger (#17) owns that memory.
/// [draft] (ruling 2, owner 2026-11-11) restores a half-typed entry that
/// survived process death — it overrides the warm defaults;
/// [onDraftChanged] receives every edit so the caller can persist (the
/// sheet itself stays storage-free).
Future<NewEntry?> showQuickAdd(
  BuildContext context, {
  required List<CategoryOption> categories,
  required Currency currency,
  EntryKind initialKind = EntryKind.expense,
  int? initialCategoryId,
  QuickAddDraft? draft,
  void Function(QuickAddDraft draft)? onDraftChanged,
  VoidCallback? onManageCategories,
}) => showModalBottomSheet<NewEntry>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  builder: (sheetContext) => _QuickAddSheet(
    categories: categories,
    currency: currency,
    initialKind: initialKind,
    initialCategoryId: initialCategoryId,
    draft: draft,
    onDraftChanged: onDraftChanged,
    onManageCategories: onManageCategories,
  ),
);

class _QuickAddSheet extends StatefulWidget {
  const _QuickAddSheet({
    required this.categories,
    required this.currency,
    required this.initialKind,
    required this.initialCategoryId,
    required this.onManageCategories,
    this.draft,
    this.onDraftChanged,
  });

  final List<CategoryOption> categories;
  final Currency currency;
  final EntryKind initialKind;
  final int? initialCategoryId;
  final VoidCallback? onManageCategories;
  final QuickAddDraft? draft;
  final void Function(QuickAddDraft draft)? onDraftChanged;

  @override
  State<_QuickAddSheet> createState() => _QuickAddSheetState();
}

class _QuickAddSheetState extends State<_QuickAddSheet> {
  // Assigned in initState (needs widget.currency), so dispose can always
  // reach it — AmountPad is a ChangeNotifier now (keystroke scope, bench
  // 2026-11-10) and must be disposed exactly once.
  late final AmountPad _pad;
  late EntryKind _kind = widget.initialKind;
  late int? _categoryId = widget.initialCategoryId;
  DateTime _day = AppClock.now();

  bool _dateStripOpen = false;
  bool _noteActive = false;
  final TextEditingController _note = TextEditingController();
  final FocusNode _noteFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _pad = AmountPad(currency: widget.currency);
    // Ruling 2: a persisted draft outranks the warm defaults. Currency
    // first (decimal shape decides what digits survive), then the buffer
    // verbatim; a damaged currency code just keeps the base currency.
    final draft = widget.draft;
    if (draft != null && draft.hasContent) {
      if (draft.currencyCode != widget.currency.code) {
        _pad.setCurrency(Currency.resolve(draft.currencyCode));
      }
      _pad.restore(draft.amount);
      _kind = draft.kind;
      _categoryId = draft.categoryId;
      _day = draft.day;
      if (draft.note.isNotEmpty) {
        _note.text = draft.note;
        _noteActive = true;
      }
    }
    // A (kind, category) pair can arrive cross-kind only from a pre-0.1.1
    // warm state or draft; the kind wins and the stale selection drops —
    // the same guard onSelectionChanged applies to live flips.
    final initId = _categoryId;
    if (initId != null) {
      for (final c in widget.categories) {
        if (c.id == initId && c.isIncome != (_kind == EntryKind.income)) {
          _categoryId = null;
          break;
        }
      }
    }
    // Every edit re-emits the draft; the caller debounces and owns storage.
    _pad.addListener(_emitDraft);
    _note.addListener(_emitDraft);
    _noteFocus.addListener(() {
      // §2.2: note entry borrows the system keyboard and gives it back on
      // blur — an empty note collapses, a written one stays.
      if (!_noteFocus.hasFocus && _note.text.isEmpty && _noteActive) {
        setState(() => _noteActive = false);
      }
    });
  }

  QuickAddDraft _currentDraft() => QuickAddDraft(
    amount: _pad.buffer,
    currencyCode: _pad.currency.code,
    kind: _kind,
    categoryId: _categoryId,
    day: _day,
    note: _note.text,
  );

  void _emitDraft() => widget.onDraftChanged?.call(_currentDraft());

  @override
  void dispose() {
    _pad.dispose();
    _note.dispose();
    _noteFocus.dispose();
    super.dispose();
  }

  bool get _canSave => _pad.money.isPositive && _categoryId != null;

  /// Hardening #20: sheet routes stay hit-testable during the pop
  /// animation, so a fast double-tap on Save would pop the ledger too.
  /// The first pop wins; every later call is a no-op.
  bool _popped = false;

  void _save() {
    if (_popped) return;
    _popped = true;
    final note = _note.text.trim();
    Navigator.pop(
      context,
      NewEntry(
        kind: _kind,
        categoryId: _categoryId!,
        // Money carries its currency: the caller sees a foreign-currency
        // save exactly as typed (E5 §6).
        amount: _pad.money,
        day: _day,
        note: note.isEmpty ? null : note,
      ),
    );
  }

  /// E5 §6: switch the currency this amount is typed in. Base stays the
  /// cold-open default every time (per-entry choice, not a per-device one).
  Future<void> _pickCurrency() async {
    final picked = await showCurrencyChoice(
      context,
      currentCode: _pad.currency.code,
    );
    if (picked != null && mounted) setState(() => _pad.setCurrency(picked));
  }

  @override
  Widget build(BuildContext context) {
    // ~48 % of the screen (§2.2) with a 480 dp floor so the keypad keeps
    // §3 touch-min keys on short screens; keyboard (note only) pushes it
    // up. The budget tracks the system font scale (device feedback
    // 2026-11-04: large fonts made the fixed rows spill Save past the
    // sheet’s bottom — pixel-overflow stripes and a button behind the
    // system nav bar) and is capped at 92 % so the sheet never consumes
    // the whole screen.
    final size = MediaQuery.sizeOf(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final navBar = MediaQuery.viewPaddingOf(context).bottom;
    // Owner pass, 2026-11-06 (demo-entry session): 492fadc cleared the
    // nav bar out of the sheet's paint — Save had been under it — but it
    // took those ~48 dp out of the keypad's slack instead of the budget,
    // so on 3-button devices the pad fell under its own 4×touch-min
    // minimum and `. 0 ⌫` hid behind the extreme-scale scroll hatch:
    // decimals and zeroes were untypeable without discovering an
    // unlabeled scroll. The floor now states the real requirement:
    // fixed chrome (≈340 dp) + keypad minimum (192 dp) + nav bar.
    final need = 560.0 + navBar;
    final height = math.min(
      size.height * 0.92,
      math.max(math.max(480.0, size.height * 0.48), need) *
          math.max(1.0, textScale),
    );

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
          // Save underneath the bar).
          padding: EdgeInsets.fromLTRB(
            Tokens.space4,
            Tokens.space2,
            Tokens.space4,
            Tokens.space4 + MediaQuery.viewPaddingOf(context).bottom,
          ),
          child: size.width > size.height ? _landscape() : _portrait(),
        ),
      ),
    );
  }

  // ---- sheet pieces ----------------------------------------------------
  //
  // Portrait stacks everything and lets the keypad swallow the slack
  // between amount and chips. Landscape flips the budget: the short
  // screen cannot carry 4×touch-min rows on top of the fields, and the
  // pad clipped mid-row — half a keypad reads as broken (device feedback
  // 2026-11-04 pm). So the pad gets its own right-hand pane and the
  // fields scroll beside it.

  Widget _portrait() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      // min-height, not a tight box: the M3 button grows with the
      // font instead of clipping it (device feedback 2026-11-04).
      _kindToggle(),
      const SizedBox(height: Tokens.space2),
      _amountDisplay(),
      const SizedBox(height: Tokens.space2),
      Expanded(
        // Extreme font scales keep every key tappable: below
        // 4×touch-min the pad holds its minimum and scrolls
        // instead of pushing the rows below it off the sheet.
        child: LayoutBuilder(
          builder: (context, box) => SingleChildScrollView(
            child: SizedBox(
              height: math.max(box.maxHeight, 4 * Tokens.touchMin),
              child: _keypad(),
            ),
          ),
        ),
      ),
      _chips(),
      const SizedBox(height: Tokens.space2),
      _optionalRow(),
      const SizedBox(height: Tokens.space2),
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
              _kindToggle(),
              const SizedBox(height: Tokens.space2),
              _amountDisplay(),
              const SizedBox(height: Tokens.space2),
              _chips(),
              const SizedBox(height: Tokens.space2),
              _optionalRow(),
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

  Widget _kindToggle() => ConstrainedBox(
    constraints: const BoxConstraints(minHeight: 40),
    child: SegmentedButton<EntryKind>(
      segments: const [
        ButtonSegment(value: EntryKind.expense, label: Text('Expense')),
        ButtonSegment(value: EntryKind.income, label: Text('Income')),
      ],
      selected: {_kind},
      onSelectionChanged: (s) => setState(() {
        _kind = s.first;
        // A kind flip drops a selection that belongs to the other kind —
        // a Salary id must never ride along on an Expense save.
        final id = _categoryId;
        if (id != null) {
          for (final c in widget.categories) {
            if (c.id == id && c.isIncome != (_kind == EntryKind.income)) {
              _categoryId = null;
              break;
            }
          }
        }
      }),
    ),
  );

  Widget _keypad() => Keypad(
    // No setState: the pad notifies its own listeners, and only the
    // amount display + Save gate subscribe (bench 2026-11-10).
    onDigit: _pad.digit,
    onDot: _pad.dot,
    onBackspace: _pad.back,
    dotEnabled: _pad.currency.minorUnits > 0,
  );

  Widget _chips() => CategoryChips(
    // Kind-filtered: Income shows income categories, Expense expense ones.
    categories: widget.categories
        .where((c) => c.isIncome == (_kind == EntryKind.income))
        .toList(),
    selectedId: _categoryId,
    onSelect: (id) => setState(() => _categoryId = id),
    onManage: widget.onManageCategories,
  );

  Widget _optionalRow() => _OptionalRow(
    day: _day,
    currencyCode: _pad.currency.code,
    stripOpen: _dateStripOpen,
    noteActive: _noteActive,
    noteController: _note,
    noteFocus: _noteFocus,
    onPickCurrency: _pickCurrency,
    onToggleDateStrip: () => setState(() => _dateStripOpen = !_dateStripOpen),
    onPickDay: (day) => setState(() {
      _day = day;
      _dateStripOpen = false;
    }),
    onOpenCalendar: _openCalendar,
    onActivateNote: () => setState(() {
      _noteActive = true;
      _dateStripOpen = false;
    }),
  );

  // The two regions a digit or currency change actually touches. They
  // subscribe to the pad directly, so a keystroke never rebuilds the
  // keypad grid, chips, toggle or optional row (bench 2026-11-10 sheet-
  // phase tail: 20 of 21 over-budget frames lived in this sheet).
  Widget _amountDisplay() => ListenableBuilder(
    listenable: _pad,
    builder: (_, _) => AmountDisplay(pad: _pad, currency: _pad.currency),
  );

  Widget _saveButton() => ListenableBuilder(
    listenable: _pad,
    builder: (_, _) => SizedBox(
      height: Tokens.touchMin,
      child: FilledButton(
        // M3 FilledButton renders its own disabled state (§2.2).
        onPressed: _canSave ? _save : null,
        child: const Text('Save'),
      ),
    ),
  );

  Future<void> _openCalendar() async {
    final today = AppClock.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: _day,
      firstDate: DateTime(2015),
      // Planning app: envelope budgets are written ahead of the month, and
      // the owner's approved demo table itself lands dates after "today" —
      // AppClock.now() made tomorrow unselectable (owner-report during the
      // 2026-11-06 manual-entry pass). One year ahead; easy to veto/tune.
      lastDate: DateTime(
        today.year,
        today.month,
        today.day,
      ).add(const Duration(days: 366)),
    );
    if (picked == null) return;
    // Chip-pick parity: collapse the strip after a calendar pick so the row
    // returns to Today/USD/Add note — a backdated entry can then take a note
    // in the same pass (the strip had no collapse affordance of its own).
    setState(() {
      _day = picked;
      _dateStripOpen = false;
    });
  }
}

/// §2.2: optional fields behind one row of TextButtons — `Today ▾` reveals an
/// inline strip (Yesterday / Today / Calendar); `Add note` swaps in a 48 dp
/// textfield that borrows the system keyboard until blur.
class _OptionalRow extends StatelessWidget {
  const _OptionalRow({
    required this.day,
    required this.currencyCode,
    required this.stripOpen,
    required this.noteActive,
    required this.noteController,
    required this.noteFocus,
    required this.onPickCurrency,
    required this.onToggleDateStrip,
    required this.onPickDay,
    required this.onOpenCalendar,
    required this.onActivateNote,
  });

  final DateTime day;
  final String currencyCode;
  final bool stripOpen;
  final bool noteActive;
  final TextEditingController noteController;
  final FocusNode noteFocus;
  final VoidCallback onPickCurrency;
  final VoidCallback onToggleDateStrip;
  final ValueChanged<DateTime> onPickDay;
  final VoidCallback onOpenCalendar;
  final VoidCallback onActivateNote;

  @override
  Widget build(BuildContext context) {
    if (noteActive) {
      return SizedBox(
        height: Tokens.touchMin,
        child: TextField(
          controller: noteController,
          focusNode: noteFocus,
          autofocus: true,
          textCapitalization: TextCapitalization.sentences,
          decoration: const InputDecoration(
            labelText: 'Note',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
      );
    }

    if (stripOpen) {
      final now = AppClock.now();
      // FittedBox(scaleDown) per §5: at 1.3× text scale three labels exceed
      // a 360 dp sheet, so the strip shrink-wraps proportionally instead of
      // clipping or ellipsizing. (A Flexible/Spacer mix cannot do this —
      // flex children split *all* leftover width, truncating even at 1.0×.)
      return FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton(
              onPressed: () =>
                  onPickDay(DateTime(now.year, now.month, now.day - 1)),
              child: const Text('Yesterday'),
            ),
            TextButton(
              onPressed: () =>
                  onPickDay(DateTime(now.year, now.month, now.day)),
              child: const Text('Today'),
            ),
            TextButton(
              onPressed: onOpenCalendar,
              child: const Text('Calendar…'),
            ),
          ],
        ),
      );
    }

    // Same §5 pattern, but the collapsed pill row keeps both ends pinned.
    // The child must size to its INTRINSIC width (floor: available width):
    // a fixed-width SizedBox reports `available` as its size, FittedBox then
    // computes scale 1.0 and the Row overflows *inside* the boundary.
    // ConstrainedBox + mainAxisSize.min gives spaceBetween the leftover when
    // under available, and lets FittedBox scale the 3.3 px overshoot
    // (1.3× text scale at 360 dp) down by 1%.
    return LayoutBuilder(
      builder: (context, constraints) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: constraints.maxWidth),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              TextButton.icon(
                onPressed: onToggleDateStrip,
                icon: const Icon(Icons.expand_more, size: 18),
                label: Text(DayLabel.of(day)),
              ),
              // E5 §6: per-entry currency. Middle slot by design — the two
              // pinned ends keep their pixels, only this center appears.
              TextButton.icon(
                key: const Key('currency-button'),
                onPressed: onPickCurrency,
                icon: const Icon(Icons.currency_exchange, size: 18),
                label: Text(currencyCode),
              ),
              TextButton.icon(
                onPressed: onActivateNote,
                icon: const Icon(Icons.note_add_outlined, size: 18),
                label: const Text('Add note'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
