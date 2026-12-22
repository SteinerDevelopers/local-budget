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

import 'package:core/core.dart' show AppClock;
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:local_budget/features/manage/icon_registry.dart';
import 'package:local_budget/undo_window.dart';

/// Spec §2.4: tapping a category opens a rename sheet; the add button opens
/// the same sheet empty. Both pick their icon from the fixed 32-icon grid
/// (4 columns × 8 rows) — free icon picking is out of scope for E1.
Future<void> showCategoryEdit(
  BuildContext context, {
  required LedgerRepository repository,
  required bool income,

  /// Null ⇒ "add" mode; a non-null row means rename/re-icon.
  Category? existing,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  // radius-sheet token (§3).
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
  ),
  builder: (sheetContext) => Padding(
    // Keep the name field visible above the keyboard.
    padding: EdgeInsets.only(
      bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
    ),
    child: _CategoryEdit(
      repository: repository,
      income: income,
      existing: existing,
    ),
  ),
);

class _CategoryEdit extends StatefulWidget {
  const _CategoryEdit({
    required this.repository,
    required this.income,
    this.existing,
  });

  final LedgerRepository repository;
  final bool income;
  final Category? existing;

  @override
  State<_CategoryEdit> createState() => _CategoryEditState();
}

class _CategoryEditState extends State<_CategoryEdit> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name,
  );
  late String? _icon = widget.existing?.icon;
  bool _saving = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty || _saving) return;
    setState(() => _saving = true);
    final existing = widget.existing;
    if (existing == null) {
      // Append after the section's last row (spec §2.4 ordering).
      final siblings = await widget.repository.categories(
        income: widget.income,
      );
      final nextSort =
          siblings.fold<int>(
            -1,
            (max, c) => c.sortOrder > max ? c.sortOrder : max,
          ) +
          1;
      await widget.repository.addCategory(
        name,
        icon: _icon,
        sortOrder: nextSort,
        isIncome: widget.income,
      );
    } else {
      await widget.repository.updateCategory(
        existing.id,
        name: name,
        icon: _icon,
      );
    }
    if (mounted) Navigator.of(context).pop();
  }

  /// Issue #64 delete affordance. Reserved rows offer no way to delete
  /// themselves — the sheet simply has no button for them.
  Future<void> _delete() async {
    final existing = widget.existing!;
    // One clock for both calls: a sheet opened at 23:59:59 and confirmed a
    // second later must not name one split in the dialog and perform
    // another. The app's clock seam (manage_screen uses it too), so a
    // pinned test instant reaches both calls identically.
    final now = AppClock.now();
    CategoryDeleteImpact? impact;
    try {
      impact = await widget.repository.previewCategoryDelete(
        existing.id,
        now: now,
      );
    } on ReservedCategoryException catch (e) {
      _snack('${e.name} is a reserved category.');
      return;
    }
    if (!mounted || impact == null) return; // row vanished under us
    final target = impact; // non-null past the guard, for the closures
    // Capture the route controller and the app-level messenger while the
    // sheet is still mounted. Once the confirm path pops the sheet this
    // State is gone and `context` is defunct, but both outlive it — which
    // is what the post-confirm path needs to finish the job.
    final nav = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final go = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('category-delete-confirm'),
        title: Text('Delete “${target.category}”?'),
        content: Text(_confirmBody(target)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('category-delete-go'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (go != true) return; // cancel changes nothing; the sheet stays open
    // Only a real confirm closes the sheet; from here on only the captures
    // above are usable — `context` is gone with the sheet.
    nav.pop();
    CategoryDeleteResult? done;
    try {
      done = await widget.repository.deleteCategory(existing.id, now: now);
    } on ReservedCategoryException catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text('${e.name} is a reserved category.')),
      );
      return;
    }
    final fallen = done;
    // Nine seconds and an Undo, the same shape the ledger swipe and the
    // account row use (§2.1: a delete the user can take back beats a dialog
    // that asks them to be sure). The category list is a drift stream over
    // `watchCategories()`, so both the delete and the Undo repaint the list
    // on their own — nothing to reload by hand here.
    //
    // A delete that found the row already gone (`fallen == null`) took
    // nothing, so it offers nothing to put back; the count sentence still
    // comes from the preview it was promised.
    messenger.showSnackBar(
      fallen == null
          ? SnackBar(content: Text(_snackBody(target)))
          : _undoableBar(fallen, messenger),
    );
  }

  /// The bar for a delete the user can take back — a method rather than a
  /// literal, because a failed tap has to put the offer back on screen.
  ///
  /// The framework closes a snack bar the moment its action is pressed:
  /// `SnackBarAction` calls `onPressed()` and then `hideCurrentSnackBar`
  /// without waiting for anything (framework `snack_bar.dart:153`), and
  /// `onPressed` is a `VoidCallback`, so no caller can hold it open. If the
  /// restore throws — a locked or busy store — the bar would otherwise have
  /// vanished having done nothing: category still gone, user out of seconds
  /// and out of buttons. Putting it back is truthful, because the restore is
  /// one transaction and a failure left the ledger exactly as deleted, and a
  /// second tap on a busy store usually lands.
  ///
  /// #75 owner wording (2026-12-20): on retry failure, say what happened
  /// and keep offering; the terminal bar names the category and points to
  /// where to recreate it. Mirrors the ledger's "Could not undo — nothing
  /// was restored." pattern so the app has one voice.
  SnackBar _undoableBar(
    CategoryDeleteResult fallen,
    ScaffoldMessengerState messenger, {
    bool failed = false,
  }) {
    Future<void> undo() async {
      try {
        await widget.repository.restoreCategory(fallen.undo);
      } catch (_) {
        // The messenger can be gone by now: the window is long enough to
        // leave the screen, and a defunct `ScaffoldMessenger` throws — from
        // inside a `VoidCallback`, where nothing can catch it. Asking
        // `mounted` first is the honest form of "the offer goes away when
        // there is nowhere left to put it".
        if (messenger.mounted) {
          messenger.showSnackBar(_undoableBar(fallen, messenger, failed: true));
        }
      }
    }

    final name = fallen.impact.category;
    return SnackBar(
      key: Key(failed ? 'category-undo-failed' : 'category-deleted'),
      duration: undoWindow,
      content: Text(
        failed
            ? 'Could not undo — $name is still deleted.'
            : _snackBody(fallen.impact),
      ),
      action: SnackBarAction(
        key: Key(failed ? 'category-undo-retry' : 'category-delete-undo'),
        label: 'Undo',
        onPressed: undo,
      ),
    );
  }

  void _snack(String message) {
    final messenger = ScaffoldMessenger.of(context);
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      // Grid (8 rows) + field + button; the list itself scrolls.
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.86,
      ),
      child: Padding(
        // A scroll-controlled sheet sits flush with the physical bottom of
        // the screen — the nav bar is ours to clear (device feedback
        // 2026-11-04 pm: 3-button devices painted "Add category" under it).
        padding: EdgeInsets.fromLTRB(
          16,
          12,
          16,
          16 + MediaQuery.viewPaddingOf(context).bottom,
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
                  color: theme.colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Text(
              widget.existing == null
                  ? (widget.income
                        ? 'New income category'
                        : 'New expense category')
                  : 'Rename category',
              style: theme.textTheme.titleMedium,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _name,
              autofocus: true,
              textCapitalization: TextCapitalization.words,
              decoration: const InputDecoration(labelText: 'Name'),
              // Rebuild so Save/Add enables the moment the field is non-empty.
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 16),
            // label-caps section token (§3).
            Text(
              'ICON',
              style: theme.textTheme.labelSmall?.copyWith(
                fontSize: 12,
                letterSpacing: 0.4,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 4),
            Flexible(
              child: GridView.count(
                crossAxisCount: 4, // 4 × 8 grid (§2.4)
                // Landscape-ish cells so a 4×8 grid fits a phone sheet
                // without absurd vertical whitespace.
                childAspectRatio: 1.6,
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                primary: false,
                children: [
                  for (final entry in ManageIcons.grid.entries)
                    _IconCell(
                      iconKey: entry.key,
                      selected: _icon == entry.key,
                      onTap: () => setState(() => _icon = entry.key),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                if (_deletable)
                  TextButton(
                    key: const Key('category-delete'),
                    style: TextButton.styleFrom(
                      foregroundColor: theme.colorScheme.error,
                    ),
                    onPressed: _saving ? null : _delete,
                    child: const Text('Delete category'),
                  ),
                const Spacer(),
                FilledButton(
                  onPressed: _name.text.trim().isEmpty ? null : _save,
                  child: Text(widget.existing == null ? 'Add' : 'Save'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  /// Reserved rows offer no way to delete themselves (issue #64): the
  /// sheet simply has no button. Add mode never deletes.
  bool get _deletable {
    final name = widget.existing?.name;
    return name != null &&
        name != LedgerE1.generalCategoryName &&
        name != LedgerE1.generalIncomeCategoryName;
  }
}

/// The confirm body, verbatim owner-facing copy (issue #64): the first
/// sentence is always there, each casualty sentence only when non-zero,
/// and the undo-window sentence (#70) closes unless nothing was destroyed.
String _confirmBody(CategoryDeleteImpact i) {
  // #71: `_plural` agreed the noun and left every verb speaking about some
  // other number, so one casualty read "1 entry … keep their amounts and
  // move to General". Each inflected word now hangs off the same count —
  // noun, verb, pronoun, and the plural of "amount" too.
  final k = i.keptPast;
  final first = k == 0
      ? 'No entries dated today or earlier are affected.'
      : '$k ${_plural(k, 'entry', 'entries')} dated today or earlier '
            '${_plural(k, 'keeps', 'keep')} ${_plural(k, 'its', 'their')} '
            '${_plural(k, 'amount', 'amounts')} and '
            '${_plural(k, 'moves', 'move')} to ${i.generalName}.';
  final lines = [first];
  if (i.removedFuture > 0) {
    final f = i.removedFuture;
    lines.add(
      '$f ${_plural(f, 'entry', 'entries')} dated later '
      '${_plural(f, 'is', 'are')} deleted.',
    );
  }
  if (i.removedRules > 0) {
    final r = i.removedRules;
    // "2 rules recurring stop and are deleted" was awkward at any count:
    // the modifier sat behind the noun and one verb phrase carried two
    // jobs. The modifier moves in front, and the verb agrees.
    lines.add(
      '$r ${_plural(r, 'recurring rule', 'recurring rules')} '
      '${_plural(r, 'is', 'are')} deleted.',
    );
  }
  if (i.removedBudgets > 0) {
    final b = i.removedBudgets;
    lines.add(
      '$b ${_plural(b, 'budget', 'budgets')} for this category '
      '${_plural(b, 'is', 'are')} deleted, along with any amount '
      '${_plural(b, 'it carries', 'they carry')} over into later months.',
    );
  }
  // Owner copy ruling 2026-12-16 (#70). This line read "This cannot be
  // undone." until the bar above it could undo it: the sentence fired exactly
  // when something was destroyed, which is the case a tap on Undo reverses.
  // It now names the window instead of denying one. Placement and condition
  // are the ruling's, not a widening of it — the closer still speaks only
  // when the delete destroys something.
  if (!i.movedOnly) {
    lines.add(
      'You can undo this right after. Once the message goes away, you '
      'cannot undo it.',
    );
  }
  return lines.join('\n');
}

/// The snackbar repeats the same numbers after the fact: what moved, and
/// when something was destroyed, what fell.
String _snackBody(CategoryDeleteImpact i) {
  final destroyed = <String>[
    if (i.removedFuture > 0)
      '${i.removedFuture} later ${_plural(i.removedFuture, 'entry', 'entries')}',
    if (i.removedRules > 0)
      '${i.removedRules} ${_plural(i.removedRules, 'rule', 'rules')}',
    if (i.removedBudgets > 0)
      '${i.removedBudgets} ${_plural(i.removedBudgets, 'budget', 'budgets')}',
  ];
  return [
    '${i.category} deleted.',
    if (i.keptPast > 0)
      '${i.keptPast} ${_plural(i.keptPast, 'entry', 'entries')} moved to '
          '${i.generalName}.',
    if (destroyed.isNotEmpty) '${destroyed.join(' and ')} deleted.',
  ].join(' ');
}

/// One word chosen by count. #71: this picks verbs and pronouns as well as
/// nouns — a sentence may not put a count of one next to a plural verb.
String _plural(int n, String one, String many) => n == 1 ? one : many;

class _IconCell extends StatelessWidget {
  const _IconCell({
    required this.iconKey,
    required this.selected,
    required this.onTap,
  });

  final String iconKey;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      selected: selected,
      // The glyph itself is decorative; the key is the label (§5: no
      // color/icon-only meaning). excludeSemantics keeps this a single node.
      excludeSemantics: true,
      label: iconKey,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: selected ? theme.colorScheme.secondaryContainer : null,
            ),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Icon(
                ManageIcons.grid[iconKey],
                color: selected
                    ? theme.colorScheme.onSecondaryContainer
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
