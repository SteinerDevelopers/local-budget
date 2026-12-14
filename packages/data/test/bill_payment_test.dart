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

// Finding AA (review 2026-12-12): booking a recurring payment was three
// separate writes issued from the service layer, so a process killed between
// the transaction insert and the cursor advance left the rule due again and
// the next tap booked the same rent twice. Nothing detected it, because
// nothing remembered that the occurrence had been paid. These tests pin the
// marker — including the restore case a cursor alone could never cover.
import 'dart:ffi';

import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

typedef Fixture = ({
  AppDatabase db,
  LedgerRepository repo,
  int ruleId,
  int accountId,
});

void main() {
  // SQLite resolves as `libsqlite3.so.0` in the CI image and not as the default
  // `libsqlite3.so`; every file that opens a database has to set this in its own
  // isolate. Pipeline 1154 job data-test: five files did not, and the whole tier
  // went red on the runner while the same suite was green on a box that happens
  // to ship both names — which is the kind of bug that only CI can catch, and
  // the reason the fix is the stanza and not an excuse.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final usd = Currency.resolve('USD');
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('bill_payment');
  });
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  /// A monthly rule due on the 1st, first occurrence 2026-12-01 (epoch day
  /// 20453), booked from a file database so the writes are the real ones.
  Future<Fixture> fixture() async {
    final db = AppDatabase.openFile('${tmp.path}/ledger.db');
    addTearDown(db.close);
    final repo = LedgerRepository(db);
    final account = await repo.defaultAccount();
    final ruleId = await repo.addRule(
      name: 'Rent',
      amountMinor: -120000,
      currencyCode: 'USD',
      frequency: 'monthly',
      dayOfMonth: 1,
      start: DateTime.utc(2026, 12, 1),
      nextDue: DateTime.utc(2026, 12, 1),
      notify: false,
    );
    return (db: db, repo: repo, ruleId: ruleId, accountId: account.id);
  }

  Future<List<Transaction>> txs(AppDatabase db) =>
      db.select(db.transactions).get();

  Future<DateTime> cursor(Fixture f) async {
    final rows = await (f.db.select(
      f.db.recurringRules,
    )..where((t) => t.id.equals(f.ruleId))).get();
    return DateTime.fromMillisecondsSinceEpoch(
      rows.single.nextDueMs,
      isUtc: true,
    );
  }

  Future<bool> book(
    Fixture f, {
    required int dueEpochDay,
    required DateTime date,
    required DateTime nextDue,
  }) => f.repo.recordBillPayment(
    ruleId: f.ruleId,
    dueEpochDay: dueEpochDay,
    accountId: f.accountId,
    date: date,
    amount: Money(-120000, usd),
    nextDue: nextDue,
    note: 'Bill: Rent',
  );

  const dec1 = 20453; // 2026-12-01
  const jan1 = 20484; // 2027-01-01

  group('one occurrence, one booking', () {
    test(
      'the first booking writes the payment and advances the cursor',
      () async {
        final f = await fixture();
        expect(
          await book(
            f,
            dueEpochDay: dec1,
            date: DateTime.utc(2026, 12, 1),
            nextDue: DateTime.utc(2027, 1, 1),
          ),
          isTrue,
        );
        final rows = await txs(f.db);
        expect(rows, hasLength(1));
        expect(rows.single.note, 'Bill: Rent');
        expect(rows.single.amountMinor, -120000);
        expect(await cursor(f), DateTime.utc(2027, 1, 1));
      },
    );

    test('a second tap on the same occurrence writes nothing', () async {
      final f = await fixture();
      final attempt = () => book(
        f,
        dueEpochDay: dec1,
        date: DateTime.utc(2026, 12, 1),
        nextDue: DateTime.utc(2027, 1, 1),
      );
      expect(await attempt(), isTrue);
      expect(await attempt(), isFalse);
      expect(await txs(f.db), hasLength(1), reason: 'the rent was booked once');
      expect(await cursor(f), DateTime.utc(2027, 1, 1));
    });

    test('the marker, not the cursor, decides', () async {
      // The case a cursor could never cover: the user restores an older
      // backup and the rule reads as due on 2026-12-01 again, while that
      // occurrence is already in the ledger. Re-opening a paid occurrence is
      // exactly how the duplicate used to appear after a restore.
      final f = await fixture();
      await book(
        f,
        dueEpochDay: dec1,
        date: DateTime.utc(2026, 12, 1),
        nextDue: DateTime.utc(2027, 1, 1),
      );
      await f.repo.updateRuleDue(
        id: f.ruleId,
        nextDue: DateTime.utc(2026, 12, 1),
      );

      expect(
        await f.repo.isBillOccurrencePaid(ruleId: f.ruleId, dueEpochDay: dec1),
        isTrue,
      );
      expect(
        await book(
          f,
          dueEpochDay: dec1,
          date: DateTime.utc(2026, 12, 1),
          nextDue: DateTime.utc(2027, 1, 1),
        ),
        isFalse,
      );
      expect(await txs(f.db), hasLength(1));
    });

    test('the next occurrence still books', () async {
      final f = await fixture();
      await book(
        f,
        dueEpochDay: dec1,
        date: DateTime.utc(2026, 12, 1),
        nextDue: DateTime.utc(2027, 1, 1),
      );
      expect(
        await book(
          f,
          dueEpochDay: jan1,
          date: DateTime.utc(2027, 1, 1),
          nextDue: DateTime.utc(2027, 2, 1),
        ),
        isTrue,
      );
      expect(await txs(f.db), hasLength(2));
      expect(await cursor(f), DateTime.utc(2027, 2, 1));
    });

    test('two rules with the same due day are independent', () async {
      final f = await fixture();
      final other = await f.repo.addRule(
        name: 'Internet',
        amountMinor: -5900,
        currencyCode: 'USD',
        frequency: 'monthly',
        dayOfMonth: 1,
        start: DateTime.utc(2026, 12, 1),
        nextDue: DateTime.utc(2026, 12, 1),
        notify: false,
      );
      expect(
        await f.repo.recordBillPayment(
          ruleId: other,
          dueEpochDay: dec1,
          accountId: f.accountId,
          date: DateTime.utc(2026, 12, 1),
          amount: Money(-5900, usd),
          nextDue: DateTime.utc(2027, 1, 1),
        ),
        isTrue,
      );
      expect(await txs(f.db), hasLength(1));
    });
  });

  group('the marker keeps its own namespace', () {
    test('it is not an fx.* key', () {
      // Disabling live rates deletes every `fx.%` setting. A bill marker that
      // rode that prefix would forget paid occurrences on an opt-out.
      final key = LedgerRepository.billPaidKey(ruleId: 7, dueEpochDay: 20453);
      expect(key, 'bill.paid.7.20453');
      expect(key, isNot(startsWith('fx.')));
    });

    test('an FX opt-out leaves paid occurrences remembered', () async {
      final f = await fixture();
      await book(
        f,
        dueEpochDay: dec1,
        date: DateTime.utc(2026, 12, 1),
        nextDue: DateTime.utc(2027, 1, 1),
      );
      await FxService(f.db).setLiveRatesEnabled(false);
      expect(
        await f.repo.isBillOccurrencePaid(ruleId: f.ruleId, dueEpochDay: dec1),
        isTrue,
      );
    });
  });
}
