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

// Finding Q (review 2026-12-12): the "already asked for notification
// permission" flag lived in flutter_secure_storage. It is not a secret — it is
// one bit of app state — and this app's durable state is one SQLite file the
// user backs up. Keeping the flag here means a restored phone remembers what
// the user answered, exactly like it remembers the ledger.
import 'package:data/data.dart';

import 'package:local_budget/features/bills/bill_notifier.dart';

/// [NotifAskedStore] over the settings table.
class SettingsNotifAsked implements NotifAskedStore {
  const SettingsNotifAsked(this._repo);

  final LedgerRepository _repo;

  @override
  Future<String?> read() => _repo.setting(BillNotifier.notifAskedKey);

  @override
  Future<void> write(String value) =>
      _repo.setSetting(BillNotifier.notifAskedKey, value);
}
