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

import 'account_edit_sheet.dart';

/// Account management (issue #64): active accounts by default; archived ones
/// only behind the `account-show-archived` toggle. There is no stream for
/// accounts, so the list loads once and re-loads after every mutation via
/// [setState].
class AccountListScreen extends StatefulWidget {
  const AccountListScreen({super.key, required this.repository});

  final LedgerRepository repository;

  @override
  State<AccountListScreen> createState() => _AccountListScreenState();
}

class _AccountListScreenState extends State<AccountListScreen> {
  List<Account> _accounts = const <Account>[];
  Map<int, int> _counts = const <int, int>{};
  bool _showArchived = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final accounts = await widget.repository.accounts(
      includeArchived: _showArchived,
    );
    final counts = await widget.repository.accountEntryCounts();
    if (!mounted) return;
    setState(() {
      _accounts = accounts;
      _counts = counts;
    });
  }

  Future<void> _openEdit({Account? existing}) async {
    // The sheet owns its own mutations; the list re-reads when it closes.
    await showAccountEdit(
      context,
      repository: widget.repository,
      existing: existing,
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
                  subtitle: Text('$count entries'),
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
