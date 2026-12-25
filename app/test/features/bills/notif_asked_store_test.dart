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

// Finding Q (review 2026-12-12): the notification "already asked" marker was
// kept in flutter_secure_storage, outside the one file the user backs up. The
// point of moving it is not tidiness — it is that the marker now travels with
// the ledger, so a restored phone does not re-ask a question the user answered
// before the loss.
import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/bills/bill_notifier.dart';
import 'package:local_budget/features/bills/notif_asked_store.dart';
import '../support/host_sqlite.dart';

void main() {
  useHostSqliteLibrary();
  test('the marker is a settings row, readable by the same key', () async {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final repo = LedgerRepository(db);
    final store = SettingsNotifAsked(repo);

    expect(await store.read(), isNull, reason: 'a fresh install has not asked');
    await store.write('asked');
    expect(await store.read(), 'asked');

    // The same row, read the way any other setting is read: proof this is
    // ledger state rather than a parallel store that a backup would miss.
    expect(await repo.setting(BillNotifier.notifAskedKey), 'asked');
  });

  test('a granted answer is remembered as granted', () async {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final store = SettingsNotifAsked(LedgerRepository(db));
    await store.write('granted');
    expect(await store.read(), 'granted');
  });

  test('the marker is not swept by the live-rates opt-out', () async {
    // Disabling live FX rates deletes every `fx.*` setting. A marker that rode
    // that prefix would forget the user's answer on an unrelated toggle.
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final repo = LedgerRepository(db);
    final store = SettingsNotifAsked(repo);
    await store.write('asked');
    await FxService(db).setLiveRatesEnabled(false);
    expect(await store.read(), 'asked');
  });

  test('the marker sits in the same database as the ledger', () async {
    // No export/import round trip is invented here — this app's backup *is* a
    // file copy, so the property that matters is that the marker and the
    // transactions it describes live in one database, which is what a .lzbak
    // container takes with it.
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final repo = LedgerRepository(db);
    await repo.ensureDefaults();
    await SettingsNotifAsked(repo).write('asked');
    final account = await repo.defaultAccount();
    await repo.addTransaction(
      accountId: account.id,
      date: DateTime.utc(2026, 12),
      amount: Money(-120000, Currency.resolve('USD')),
      source: TransactionSource.manual,
    );

    final keys = (await db.select(db.settings).get())
        .map((r) => r.key)
        .toList();
    expect(keys, contains(BillNotifier.notifAskedKey));
    expect(await db.select(db.transactions).get(), hasLength(1));
  });
}
