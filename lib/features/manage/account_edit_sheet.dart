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

import 'package:core/core.dart' show Currency;
import 'package:data/data.dart';
import 'package:flutter/material.dart';

import 'package:local_budget/undo_window.dart';

/// Account edit sheet (issue #64): rename field + Archive/Unarchive + Delete.
///
/// Neither destructive action asks a question. Both write, then offer `Undo`
/// in the snack bar — ux-ruleset C1 ("undo beats interrogation for recoverable
/// actions"), and the ledger already deletes this way (`ledger_screen.dart`).
/// [onChanged] exists because the snack bar outlives this sheet: a list that
/// re-reads when the sheet closes would otherwise still be showing rows that
/// Undo has just put back.
/// Null [existing] ⇒ "add" mode: a name field plus the currency picker; the
/// account's currency is chosen once and never changes afterwards. The picker
/// reuses `Currency.known` — the same list the base-currency sheet shows.
Future<void> showAccountEdit(
  BuildContext context, {
  required LedgerRepository repository,
  Account? existing,
  VoidCallback? onChanged,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
  ),
  builder: (sheetContext) => Padding(
    padding: EdgeInsets.only(
      bottom: MediaQuery.of(sheetContext).viewInsets.bottom,
    ),
    child: _AccountEdit(
      repository: repository,
      existing: existing,
      onChanged: onChanged,
    ),
  ),
);

class _AccountEdit extends StatefulWidget {
  const _AccountEdit({required this.repository, this.existing, this.onChanged});

  final LedgerRepository repository;
  final Account? existing;
  final VoidCallback? onChanged;

  @override
  State<_AccountEdit> createState() => _AccountEditState();
}

class _AccountEditState extends State<_AccountEdit> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name,
  );
  String? _currencyCode; // add mode only; resolved from base currency async.
  bool _saving = false;
  String? _refusal; // shown inside the sheet; see the note at its widget

  @override
  void initState() {
    super.initState();
    if (widget.existing == null) _resolveBaseCurrency();
  }

  Future<void> _resolveBaseCurrency() async {
    final code = await widget.repository.baseCurrency() ?? 'USD';
    if (mounted) setState(() => _currencyCode = code);
  }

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
    final messenger = ScaffoldMessenger.of(context);
    try {
      if (existing == null) {
        await widget.repository.createAccount(
          name: name,
          currencyCode: _currencyCode ?? 'USD',
        );
      } else {
        await widget.repository.renameAccount(existing.id, name);
      }
    } on ArgumentError {
      // Blank name (defense: the button disables that case) or a currency
      // this build does not know. `_saving` must go back to false or the
      // sheet is bricked after one snack (review lane).
      if (mounted) setState(() => _saving = false);
      messenger.showSnackBar(
        const SnackBar(content: Text('An account needs a name.')),
      );
      return;
    } catch (_) {
      // A storage failure is not this sheet's to explain — the app's own
      // error path is the honest place for it. What this sheet *is*
      // responsible for is not leaving `_saving` true: an unexplained dead
      // button is worse than the visible failure it would hide (second
      // reader, MAJOR).
      if (mounted) setState(() => _saving = false);
      rethrow;
    }
    if (mounted) Navigator.of(context).pop();
  }

  /// Refusals belong **inside** the sheet, not in a snack bar. This sheet is a
  /// modal route: a `ScaffoldMessenger` snack is drawn by the screen *behind*
  /// it, which Flutter drops from the semantics tree while a modal is open,
  /// and the name field `autofocus: true` puts the IME over the strip where
  /// that snack would sit. Walk on a Coosea SL219A (2026-12-16, kit
  /// `b345993`+): tapping Archive or Delete on the only active account left
  /// the sheet open and the screen unchanged — the one remaining guard in this
  /// flow produced no feedback a user could see. Same shape on `main`, so this
  /// is inherited, not introduced; it gets fixed here because this flow is the
  /// one that now depends on that guard.
  void _refuse(String? why) {
    if (mounted && !identical(why, _refusal)) setState(() => _refusal = why);
  }

  Future<void> _toggleArchived() async {
    final existing = widget.existing;
    if (existing == null) return;
    // Capture before awaiting: the sheet may be gone by the time the write
    // finishes.
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final to = !existing.isArchived;
    try {
      await widget.repository.setAccountArchived(existing.id, archived: to);
    } on LastActiveAccountException {
      _refuse('Keep at least one account active.');
      return;
    }
    widget.onChanged?.call();
    if (mounted) navigator.pop();
    // Archive is one boolean, so the snack bar's `Undo` is a complete promise
    // rather than a partial one — and the only alternative to finding the
    // "Show archived" switch by accident (ux-ruleset C1).
    messenger.showSnackBar(
      SnackBar(
        key: const Key('account-archived'),
        duration: undoWindow,
        content: Text('"${existing.name}" ${to ? 'archived' : 'unarchived'}.'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () async {
            try {
              await widget.repository.setAccountArchived(
                existing.id,
                archived: !to,
              );
              widget.onChanged?.call();
            } on LastActiveAccountException {
              // The bar now stays up nine seconds (#72), which doubles the
              // time a user has to leave the sheet before tapping Undo. A
              // defunct ScaffoldMessenger throws, and this is a fire-and-
              // forget `VoidCallback`, so nothing downstream can catch it.
              if (messenger.mounted) {
                messenger.showSnackBar(
                  const SnackBar(
                    content: Text('Keep at least one account active.'),
                  ),
                );
              }
            } catch (_) {
              // The bar now stays up nine seconds (#72), which doubles the
              // time a user has to leave the sheet before tapping Undo. A
              // defunct ScaffoldMessenger throws, and this is a fire-and-
              // forget `VoidCallback`, so nothing downstream can catch it.
              if (messenger.mounted) {
                messenger.showSnackBar(
                  const SnackBar(
                    content: Text('Could not undo — nothing was changed.'),
                  ),
                );
              }
            }
          },
        ),
      ),
    );
  }

  /// Deletes the account **with the entries under it** (owner ruling
  /// 2026-12-16) and offers Undo. No confirm dialog: the action is recoverable
  /// for the length of the snack bar, and this screen's own house pattern for
  /// that shape is the ledger's swipe-dismiss → `Deleted / Undo`
  /// (`ledger_screen.dart`), which Help now promises at the same length.
  ///
  /// Two deliberate departures from that precedent, both about scale: the
  /// window is [undoWindow] — one standard for every undo offer since #72,
  /// which this sheet helped create — because this removes many rows at
  /// once instead of one; and it is **not** `persist: true`, because a bar
  /// that refuses to leave until dismissed would sit over the account list
  /// for a user who simply wanted to move on. The house interaction stays
  /// a timed bar.
  ///
  /// Attachment **files are left alone**. Deleting them here would destroy
  /// bytes inside an action the user can still take back, and an unreferenced
  /// file is a known, stated idle state (`ledger_screen.dart`: "Orphaned file —
  /// harmless until M2 sweeps") rather than a loss.
  Future<void> _delete() async {
    final existing = widget.existing;
    if (existing == null) return;
    // Capture before awaiting — the sheet may be gone by the time the write
    // finishes.
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    // A refusal from an earlier attempt is not evidence about this one: the
    // situation may have been fixed by an Undo still inside its window.
    _refuse(null);
    AccountDeletion? fell;
    try {
      fell = await widget.repository.deleteAccount(existing.id);
    } on LastActiveAccountException {
      _refuse('Keep at least one account active.');
      return;
    } catch (_) {
      // Every write here is one transaction, so a failure removed nothing at
      // all — say that, rather than leaving the button dead with no answer.
      _refuse('Could not delete — nothing was removed.');
      return;
    }
    if (fell == null) {
      // The row was gone before this transaction opened (a whole-store restore
      // landed first). The truthful response is the list without it.
      widget.onChanged?.call();
      if (mounted) navigator.pop();
      return;
    }
    // A `final` local: the snack bar's action reads it after this sheet is
    // gone, and a null-check promotion does not cross into a closure.
    final undone = fell;
    widget.onChanged?.call();
    if (mounted) navigator.pop();
    // The count is the deleted rows themselves, not a second query, so the
    // sentence cannot name a number the write did not remove (ux-ruleset B2).
    final entries = undone.entryCount;
    messenger.showSnackBar(
      SnackBar(
        key: const Key('account-deleted'),
        duration: undoWindow,
        content: Text(
          entries == 0
              ? '"${undone.account.name}" deleted.'
              : '"${undone.account.name}" deleted — '
                    '${entriesPhrase(entries)} gone.',
        ),
        action: SnackBarAction(
          key: const Key('account-delete-undo'),
          label: 'Undo',
          onPressed: () async {
            try {
              await widget.repository.restoreAccount(undone);
              widget.onChanged?.call();
            } catch (e) {
              // A second tap on Undo races the first one's own rows back into
              // the table: the UNIQUE conflict it raises means the account is
              // home, not that the restore failed. The single-row Undo in
              // `ledger_repository` treats that conflict as a no-op, and so
              // does this. Anything else is a real failure, said as one.
              if (isUniqueConflict(e)) {
                widget.onChanged?.call();
                return;
              }
              // `restoreAccount` inserts rather than upserts, so the other case
              // that can reach here is a whole-store restore that already put
              // these ids back. It is one transaction, so nothing was
              // half-restored; say that plainly instead of pretending.
              if (messenger.mounted) {
                messenger.showSnackBar(
                  const SnackBar(
                    content: Text('Could not undo — nothing was restored.'),
                  ),
                );
              }
            }
          },
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final existing = widget.existing;
    return Padding(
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
            existing == null ? 'New account' : 'Edit account',
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            autofocus: true,
            textCapitalization: TextCapitalization.words,
            decoration: const InputDecoration(labelText: 'Name'),
            onChanged: (_) => setState(() {}),
          ),
          if (existing == null) ...[
            const SizedBox(height: 8),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Currency'),
              subtitle: Text(_currencyCode ?? '…'),
              trailing: const Icon(Icons.arrow_drop_down),
              onTap: () async {
                final code = await showAccountCurrencyPicker(context);
                if (code != null && mounted) {
                  setState(() => _currencyCode = code);
                }
              },
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(
            key: const Key('account-rename-save'),
            // Add mode cannot save before the base-currency read lands:
            // `_currencyCode ?? 'USD'` would stamp USD on a EUR user while the
            // field still shows `…` — a silent wrong currency, and the kind of
            // thing only a walk catches (second reader, MAJOR).
            onPressed:
                _name.text.trim().isEmpty ||
                    (existing == null && _currencyCode == null)
                ? null
                : _save,
            child: Text(existing == null ? 'Add' : 'Save'),
          ),
          if (existing != null) ...[
            const SizedBox(height: 8),
            OutlinedButton(
              key: const Key('account-archive'),
              onPressed: _toggleArchived,
              child: Text(existing.isArchived ? 'Unarchive' : 'Archive'),
            ),
            const SizedBox(height: 8),
            TextButton(
              key: const Key('account-delete'),
              onPressed: _delete,
              child: const Text('Delete'),
            ),
            if (_refusal != null)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  _refusal!,
                  key: const Key('account-refusal'),
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Currency picker for a new account. Returns the chosen code or null if the
/// sheet was dismissed. Reuses `Currency.known` from core — the same list the
/// base-currency sheet shows.
Future<String?> showAccountCurrencyPicker(BuildContext context) async {
  return showModalBottomSheet<String>(
    context: context,
    useSafeArea: true,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    // Every known currency, on the shortest phone in the fleet: an
    // unconstrained sheet clips the ones at the bottom off the touch target
    // (second reader, MINOR; the height mirrors category_edit_sheet's picker).
    builder: (sheetContext) => ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.of(sheetContext).size.height * 0.86,
      ),
      child: ListView(
        shrinkWrap: true,
        children: [
          for (final entry in Currency.known.entries)
            ListTile(
              title: Text(entry.value.displayName),
              trailing: Text(entry.key),
              // Pop through the sheet's own context, not the caller's.
              onTap: () => Navigator.of(sheetContext).pop(entry.key),
            ),
        ],
      ),
    ),
  );
}

/// `1 entry` / `4 entries`. The count is read aloud in a snack and in a
/// dialog, and "has 1 entries" is exactly what a walk's screenshot adjudication
/// exists to catch.
String entriesPhrase(int n) => n == 1 ? '1 entry' : '$n entries';
