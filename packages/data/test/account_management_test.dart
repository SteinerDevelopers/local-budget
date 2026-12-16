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

import 'dart:ffi';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );
  late AppDatabase db;
  late LedgerRepository repo;

  setUp(() {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
  });
  tearDown(() => db.close());

  Future<int> account(String name, {String currency = 'USD'}) =>
      repo.createAccount(name: name, currencyCode: currency);

  Future<int> cat(String name) => repo.addCategory(name, icon: 'label_outline');

  Future<int> entry({
    required int accountId,
    required int categoryId,
    DateTime? date,
    int minor = 1000,
    String currency = 'USD',
  }) => repo.addTransaction(
    accountId: accountId,
    date: date ?? DateTime(2026, 6, 1),
    amount: Money(minor, Currency.resolve(currency)),
    source: TransactionSource.manual,
    isIncome: false,
    categoryId: categoryId,
  );

  Future<List<Transaction>> rowsFor(int accountId) => (db.select(
    db.transactions,
  )..where((t) => t.accountId.equals(accountId))).get();

  group('renameAccount', () {
    test('writes the name and nothing else', () async {
      final id = await account('Checking');
      final before = (await repo.accounts()).singleWhere((a) => a.id == id);

      await repo.renameAccount(id, '  Everyday checking  ');

      final after = (await repo.accounts()).singleWhere((a) => a.id == id);
      expect(after.name, 'Everyday checking');
      // The rename must not be able to move an amount between currencies or
      // re-stamp the account's age; those columns are pinned, not assumed.
      expect(after.currencyCode, before.currencyCode);
      expect(after.createdAtMs, before.createdAtMs);
      expect(after.isArchived, before.isArchived);
    });

    test('a blank name is refused and changes nothing', () async {
      final id = await account('Checking');
      expect(
        () => repo.renameAccount(id, '   '),
        throwsA(isA<ArgumentError>()),
      );
      expect((await repo.accounts()).single.name, 'Checking');
    });

    test('renaming one account leaves the others alone', () async {
      final a = await account('Checking');
      final b = await account('Cash');
      await repo.renameAccount(a, 'Everyday');
      expect((await repo.accounts()).map((x) => x.name).toList(), [
        'Everyday',
        'Cash',
      ]);
      expect(
        (await repo.accounts()).singleWhere((x) => x.id == b).name,
        'Cash',
      );
    });
  });

  group('setAccountArchived', () {
    test('an archived account leaves the list and is still there', () async {
      final keep = await account('Checking');
      final gone = await account('Old card');
      await repo.setAccountArchived(gone, archived: true);

      expect((await repo.accounts()).map((a) => a.id).toList(), [keep]);
      final withArchived = await repo.accounts(includeArchived: true);
      // Order is createdAtMs, and two accounts created in the same millisecond
      // tie — assert membership, not sequence.
      expect(
        withArchived.map((a) => a.name),
        unorderedEquals(['Checking', 'Old card']),
      );
      expect(withArchived.singleWhere((a) => a.id == gone).isArchived, isTrue);
    });

    test('archiving touches no entry — history stays where it was', () async {
      await account('Checking'); // someone must stay active to archive this one
      final id = await account('Old card');
      final c = await cat('Food');
      await entry(accountId: id, categoryId: c, minor: 2500);
      await entry(accountId: id, categoryId: c, minor: 1500);

      await repo.setAccountArchived(id, archived: true);

      final rows = await rowsFor(id);
      expect(rows.length, 2);
      expect(rows.fold(0, (int s, r) => s + r.amountMinor), 4000);
    });

    test('unarchiving puts it back in the default list', () async {
      await account('Checking');
      final id = await account('Old card');
      await repo.setAccountArchived(id, archived: true);
      await repo.setAccountArchived(id, archived: false);
      expect((await repo.accounts()).map((a) => a.id), contains(id));
    });

    test(
      'the last active account cannot be archived (#64 gap, refused)',
      () async {
        final only = await account('Only account');
        expect(
          () => repo.setAccountArchived(only, archived: true),
          throwsA(isA<LastActiveAccountException>()),
        );
        // Refused, not silently reseeded: the row is still active.
        expect((await repo.accounts()).single.isArchived, isFalse);
      },
    );

    test('once a second account exists, the first may be archived', () async {
      final first = await account('Checking');
      await account('Cash');
      await repo.setAccountArchived(first, archived: true);
      expect((await repo.accounts()).map((a) => a.name).toList(), ['Cash']);
    });
  });

  group('accountEntryCounts', () {
    test('counts per account in one pass', () async {
      final a = await account('Checking');
      final b = await account('Cash');
      final c = await cat('Food');
      await entry(accountId: a, categoryId: c);
      await entry(accountId: a, categoryId: c);
      await entry(accountId: b, categoryId: c);

      final counts = await repo.accountEntryCounts();
      expect(counts[a], 2);
      expect(counts[b], 1);
    });

    test(
      'an account with no entries has no key, so the screen says zero',
      () async {
        // GROUP BY omits empty groups. Documented as a contract because a
        // screen that renders `counts[id]!` instead of `?? 0` would crash on
        // exactly the accounts a user most wants to delete.
        final empty = await account('Brand new');
        final counts = await repo.accountEntryCounts();
        expect(counts.containsKey(empty), isFalse);
        expect(counts[empty] ?? 0, 0);
      },
    );
  });

  group('deleteAccount takes the data with the account (owner ruling 2026-12-16)', () {
    test(
      'an empty account deletes and reports that nothing went with it',
      () async {
        final keeper = await account('Checking');
        final doomed = await account('Spare');
        final c = await cat('Food');
        await entry(accountId: keeper, categoryId: c, minor: 700);
        final rowsBefore = (await db.select(db.transactions).get()).length;

        final fell = await repo.deleteAccount(doomed);

        expect(fell, isNotNull);
        expect(fell!.account.name, 'Spare');
        expect(fell.entryCount, 0);
        expect(
          (await repo.accounts(includeArchived: true)).map((a) => a.id),
          isNot(contains(doomed)),
        );
        expect((await db.select(db.transactions).get()).length, rowsBefore);
        expect(
          (await rowsFor(keeper)).fold(0, (int s, r) => s + r.amountMinor),
          700,
        );
      },
    );

    test(
      'an account with history deletes that history too, counting it',
      () async {
        await account('Checking');
        final id = await account('Old card');
        final c = await cat('Food');
        await entry(accountId: id, categoryId: c, minor: 3100);
        await entry(accountId: id, categoryId: c, minor: 900);

        final fell = await repo.deleteAccount(id);

        expect(fell!.entryCount, 2);
        expect(await rowsFor(id), isEmpty);
        expect(
          (await repo.accounts(includeArchived: true)).map((a) => a.id),
          isNot(contains(id)),
        );
      },
    );

    test(
      'item lines go with their entries — the cascade leaves no orphan',
      () async {
        // drift declares no FOREIGN KEY clause, so the only thing standing
        // between this account and a table of orphans is the explicit delete
        // inside the transaction. If that statement is ever dropped, this test
        // is what notices — not the integrity report, which is report-only.
        await account('Checking');
        final id = await account('Old card');
        final c = await cat('Groceries');
        final t = await entry(accountId: id, categoryId: c, minor: 2500);
        for (var i = 0; i < 3; i++) {
          await db
              .into(db.lineItems)
              .insert(
                LineItemsCompanion.insert(
                  transactionId: t,
                  name: 'Item $i',
                  currencyCode: 'USD',
                ),
              );
        }
        expect((await db.select(db.lineItems).get()).length, 3);

        final fell = await repo.deleteAccount(id);

        expect(fell!.lineItems.length, 3);
        expect(await db.select(db.lineItems).get(), isEmpty);
        expect(await rowsFor(id), isEmpty);
      },
    );

    test(
      'restoreAccount puts the account, the entries and their ids back',
      () async {
        // Undo reuses the exact row ids (§2.1): a restored entry that came back
        // under a new id would be a different entry to any export that named it.
        await account('Checking');
        final id = await account('Old card');
        final c = await cat('Food');
        final t1 = await entry(accountId: id, categoryId: c, minor: 3100);
        final t2 = await entry(accountId: id, categoryId: c, minor: 900);
        await db
            .into(db.lineItems)
            .insert(
              LineItemsCompanion.insert(
                transactionId: t1,
                name: 'Roast',
                currencyCode: 'USD',
              ),
            );

        final fell = await repo.deleteAccount(id);
        expect(await rowsFor(id), isEmpty);

        await repo.restoreAccount(fell!);

        final back = await rowsFor(id);
        final backIds = back.map((r) => r.id).toList()..sort();
        final wanted = [t1, t2]..sort();
        expect(backIds, wanted);
        expect(back.fold(0, (int s, r) => s + r.amountMinor), 4000);
        final items = await db.select(db.lineItems).get();
        expect(items.length, 1);
        expect(items.single.transactionId, t1);
        expect(items.single.name, 'Roast');
        final a = (await repo.accounts(
          includeArchived: true,
        )).singleWhere((x) => x.id == id);
        expect(a.name, 'Old card');
        expect(a.isArchived, isFalse);
      },
    );

    test('the last remaining account cannot be deleted', () async {
      final only = await account('Only account');
      expect(
        () => repo.deleteAccount(only),
        throwsA(isA<LastActiveAccountException>()),
      );
      expect((await repo.accounts()).single.id, only);
    });

    test(
      'deleting an id that is already gone answers null, not a throw',
      () async {
        expect(await repo.deleteAccount(999999), isNull);
      },
    );

    test(
      'a goal-transfer row goes with the account like any other entry',
      () async {
        // Hidden from balances but stored, and `Transactions.accountId` is
        // non-null: leaving it behind would point a money row at an account that
        // no longer exists, which is the damage the count existed to prevent.
        final funding = await account('Funding');
        await account('Checking');
        final c = await cat('Food');
        final goal = await repo.addGoal(name: 'Holiday', currencyCode: 'USD');
        await repo.addTransaction(
          accountId: funding,
          date: DateTime(2026, 6, 1),
          amount: Money(900, Currency.resolve('USD')),
          source: TransactionSource.manual,
          categoryId: c,
          goalId: goal,
        );

        final fell = await repo.deleteAccount(funding);

        expect(fell!.entryCount, 1);
        expect(await rowsFor(funding), isEmpty);
      },
    );
  });

  group('archive and defaultAccount', () {
    test('the default never resolves to an archived account', () async {
      final first = await account('Oldest');
      final second = await account('Newer');
      expect((await repo.defaultAccount()).id, anyOf(first, second));

      await repo.setAccountArchived(first, archived: true);

      // `accounts()` orders by createdAtMs, so two accounts made in the same
      // millisecond tie for first — the contract that matters is not which
      // active account wins, but that the hidden one cannot.
      final next = await repo.defaultAccount();
      expect(next.id, isNot(first));
      expect(next.id, second);
    });

    test(
      'refusing the last archive is what stops defaultAccount inventing a row',
      () async {
        final only = await account('Only account');
        expect(
          () => repo.setAccountArchived(only, archived: true),
          throwsA(isA<LastActiveAccountException>()),
        );
        // Had the archive landed, defaultAccount() would have seeded a second
        // 'Cash' account in the base currency instead of asking — that silent
        // reseed is the thing the refusal exists to prevent.
        expect((await repo.defaultAccount()).id, only);
        expect((await repo.accounts(includeArchived: true)).length, 1);
      },
    );
  });

  // Adopted from the adversarial lane (lane-acct): both guards are stated over
  // the ACTIVE set, and the count is stated over every stored row.
  group('the guard shapes the review lane named', () {
    test(
      'deleting the last ACTIVE account is refused even with one archived',
      () async {
        // Leaving zero active accounts would make defaultAccount() seed a 'Cash'
        // row nobody asked for — the shape the archive guard already refuses.
        final active = await account('Active');
        final archived = await account('Old card');
        await repo.setAccountArchived(archived, archived: true);

        expect(
          () => repo.deleteAccount(active),
          throwsA(isA<LastActiveAccountException>()),
        );
        expect((await repo.accounts()).map((a) => a.id).toList(), [active]);
        expect((await repo.accounts(includeArchived: true)).length, 2);
      },
    );

    test(
      'an archived empty account still deletes — the guard is about the active set',
      () async {
        await account('Active');
        final archived = await account('Old card');
        await repo.setAccountArchived(archived, archived: true);
        expect(await repo.deleteAccount(archived), isNotNull);
        expect((await repo.accounts(includeArchived: true)).length, 1);
      },
    );

    test(
      'two accounts may hold the same name — no unique index, by contract',
      () async {
        final a = await account('Checking');
        await account('Checking');
        await repo.renameAccount(a, 'Checking');
        expect((await repo.accounts()).map((x) => x.name).toList(), [
          'Checking',
          'Checking',
        ]);
      },
    );
  });
}
