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

/// Account edit sheet (issue #64): rename field + Archive/Unarchive + Delete.
/// Null [existing] ⇒ "add" mode: a name field plus the currency picker; the
/// account's currency is chosen once and never changes afterwards. The picker
/// reuses `Currency.known` — the same list the base-currency sheet shows.
Future<void> showAccountEdit(
  BuildContext context, {
  required LedgerRepository repository,
  Account? existing,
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
    child: _AccountEdit(repository: repository, existing: existing),
  ),
);

class _AccountEdit extends StatefulWidget {
  const _AccountEdit({required this.repository, this.existing});

  final LedgerRepository repository;
  final Account? existing;

  @override
  State<_AccountEdit> createState() => _AccountEditState();
}

class _AccountEditState extends State<_AccountEdit> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name,
  );
  String? _currencyCode; // add mode only; resolved from base currency async.
  bool _saving = false;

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

  Future<void> _toggleArchived() async {
    final existing = widget.existing;
    if (existing == null) return;
    // Capture before awaiting: the sheet may be gone by the time the write
    // finishes.
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await widget.repository.setAccountArchived(
        existing.id,
        archived: !existing.isArchived,
      );
      if (mounted) navigator.pop();
    } on LastActiveAccountException {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('At least one account has to stay active.'),
        ),
      );
    }
  }

  Future<void> _delete() async {
    final existing = widget.existing;
    if (existing == null) return;
    // Capture before awaiting — the sheet may be gone by the time the dialog
    // or the write finishes.
    final navigator = Navigator.of(context);
    final messenger = ScaffoldMessenger.of(context);
    final preview = await widget.repository.previewAccountDelete(existing.id);
    if (!mounted || preview == null) return;
    if (preview.deletable) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          key: const Key('account-delete-confirm'),
          title: const Text('Delete account?'),
          content: Text(
            '"${preview.account}" holds no entries. '
            'Deleting it cannot be undone.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      try {
        await widget.repository.deleteAccount(existing.id);
        messenger.showSnackBar(
          SnackBar(content: Text('"${preview.account}" deleted.')),
        );
      } on LastActiveAccountException {
        messenger.showSnackBar(
          const SnackBar(
            content: Text('At least one account has to stay active.'),
          ),
        );
      } on AccountHasEntriesException catch (e) {
        messenger.showSnackBar(
          SnackBar(
            content: Text('"${e.account}" has ${entriesPhrase(e.entryCount)}.'),
          ),
        );
      }
      if (mounted) navigator.pop();
    } else {
      // The dialog must answer *which* button was pressed. Popping both
      // routes with null would make Cancel fall through into the archive
      // below — a destructive action behind a cancel (review lane, BLOCKER).
      final choseArchive =
          await showDialog<String>(
            context: context,
            builder: (dialogContext) => AlertDialog(
              key: const Key('account-in-use'),
              title: const Text('Account still in use'),
              content: Text(
                '"${preview.account}" has ${entriesPhrase(preview.entryCount)}. '
                'Deleting an account with history is not offered yet — '
                'archiving hides it and keeps every entry exactly where '
                'it is.',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(null),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  key: const Key('account-archive-confirm'),
                  onPressed: () => Navigator.of(dialogContext).pop('archive'),
                  child: const Text('Archive'),
                ),
              ],
            ),
          ) ==
          'archive';
      if (!choseArchive) return; // Cancel: the sheet stays open, nothing wrote
      if (!mounted) return;
      try {
        await widget.repository.setAccountArchived(existing.id, archived: true);
        messenger.showSnackBar(
          SnackBar(content: Text('"${preview.account}" archived.')),
        );
      } on LastActiveAccountException {
        messenger.showSnackBar(
          const SnackBar(
            content: Text('At least one account has to stay active.'),
          ),
        );
      }
      if (mounted) navigator.pop();
    }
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
