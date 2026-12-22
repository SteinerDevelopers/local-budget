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

import 'package:data/data.dart';
import 'package:flutter/material.dart';

import 'package:local_budget/features/manage/account_edit_sheet.dart';

/// Account management (issue #64): active accounts by default; archived ones
/// only behind the `account-show-archived` toggle. There is no stream for
/// accounts, so the list loads once and re-loads after every mutation via
/// [setState].
class AccountListScreen extends StatefulWidget {
  const AccountListScreen({required this.repository, super.key});

  final LedgerRepository repository;

  @override
  State<AccountListScreen> createState() => _AccountListScreenState();
}

class _AccountListScreenState extends State<AccountListScreen> {
  List<Account> _accounts = const <Account>[];
  Map<int, int> _counts = const <int, int>{};
  bool _showArchived = false;

  /// Toggle the archived rows twice before the first read resolves and two
  /// loads are in flight; whichever finishes last used to win, which could
  /// leave archived rows on screen under a toggle that says otherwise (second
  /// reader, MAJOR). A load that is no longer the newest one writes nothing.
  int _loadSeq = 0;

  // No "no accounts yet" state, on purpose: the data layer refuses to archive
  // or delete the last active account, so an empty list is not a state this
  // screen can reach. If that rule ever changes, this screen needs the copy.

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final seq = ++_loadSeq;
    final accounts = await widget.repository.accounts(
      includeArchived: _showArchived,
    );
    final counts = await widget.repository.accountEntryCounts();
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _accounts = accounts;
      _counts = counts;
    });
  }

  Future<void> _openEdit({Account? existing}) async {
    // The sheet owns its own mutations; the list re-reads when it closes — and
    // again if `Undo` is pressed after it closed, which is what [onChanged] is
    // for (the snack bar outlives the sheet).
    await showAccountEdit(
      context,
      repository: widget.repository,
      existing: existing,
      onChanged: () {
        if (mounted) _load();
      },
    );
    if (mounted) await _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Accounts')),
      floatingActionButton: FloatingActionButton(
        key: const Key('account-add'),
        onPressed: _openEdit,
        child: const Icon(Icons.add),
      ),
      body: Column(
        children: [
          SwitchListTile(
            key: const Key('account-show-archived'),
            title: const Text('Show archived'),
            value: _showArchived,
            onChanged: (on) {
              setState(() => _showArchived = on);
              _load();
            },
          ),
          Expanded(
            child: ListView.builder(
              itemCount: _accounts.length,
              itemBuilder: (context, index) {
                final a = _accounts[index];
                // Missing key ⇒ zero entries; never `counts[id]!`.
                final count = _counts[a.id] ?? 0;
                return ListTile(
                  key: ValueKey(a.id),
                  leading: const Icon(Icons.account_balance_wallet_outlined),
                  title: Text(a.name),
                  subtitle: Text(entriesPhrase(count)),
                  trailing: Text(a.currencyCode),
                  onTap: () => _openEdit(existing: a),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
