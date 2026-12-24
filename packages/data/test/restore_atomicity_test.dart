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

  /// One deleted entry with two item lines, in the state Undo receives it.
  Future<(int, EntryDeletion)> seedAndDelete() async {
    await repo.ensureDefaults();
    final cat = (await repo.categories()).first;
    final id = await repo.addEntry(
      date: DateTime(2026, 11, 3),
      amount: Money(1975, Currency.resolve('USD')),
      isIncome: false,
      categoryId: cat.id,
      note: 'groceries',
    );
    for (final (name, position) in [('Milk', 0), ('Bread', 1)]) {
      await db
          .into(db.lineItems)
          .insert(
            LineItemsCompanion.insert(
              transactionId: id,
              name: name,
              position: Value(position),
              unitPriceMinor: Value(name == 'Milk' ? 350 : 199),
              currencyCode: 'USD',
            ),
          );
    }
    final removed = await repo.deleteEntry(id);
    expect(removed, isNotNull);
    return (id, removed!);
  }

  Future<Map<String, Object?>> state(int id) async => {
    'entry': await (db.select(
      db.transactions,
    )..where((t) => t.id.equals(id))).getSingleOrNull(),
    'items': await (db.select(
      db.lineItems,
    )..where((li) => li.transactionId.equals(id))).get(),
  };

  group('restoreEntry atomicity (#89)', () {
    test(
      'an item line that cannot be written leaves no half-restored entry',
      () async {
        final (id, removed) = await seedAndDelete();
        expect(
          await state(id),
          {'entry': null, 'items': <Object?>[]},
          reason: 'the delete must really have cleared both tables first',
        );

        // Sabotage the second half of the undo. A trigger fires where a phone
        // loses the disk mid-call: it aborts the statement, and everything the
        // undo had already written is the question this test asks about.
        await db.customStatement('''
        CREATE TRIGGER sabotage_restore_item
        BEFORE INSERT ON line_items
        BEGIN
          SELECT RAISE(ABORT, 'mid-restore failure');
        END;
      ''');

        Object? thrown;
        try {
          await repo.restoreEntry(removed);
        } catch (e) {
          thrown = e;
        }
        expect(
          thrown,
          isNotNull,
          reason:
              'the sabotage has to actually fire, or this test proves nothing — '
              'INSERT OR IGNORE swallowing RAISE(ABORT) would be the way that '
              'happens: $thrown',
        );

        // The load-bearing assertion: the parent row must not be sitting in the
        // store on its own. A row that keeps its full amount while its item
        // lines are missing is the shape that silently disagrees with every
        // per-item aggregate.
        expect(
          await state(id),
          {'entry': null, 'items': <Object?>[]},
          reason: 'the undo aborted halfway and left the damage behind',
        );

        // And the same undo still completes once the blocker is gone — a
        // rollback that wedged the row out of reach would be its own bug.
        await db.customStatement('DROP TRIGGER sabotage_restore_item');
        await repo.restoreEntry(removed);
        final after = await state(id);
        expect(after['entry'], isNotNull, reason: 'the row came back');
        final items = after['items']! as List<LineItemRow>;
        expect(items.map((li) => li.name).toList()..sort(), ['Bread', 'Milk']);
      },
    );

    test(
      'the row still rolls back when a later item row is the failure',
      () async {
        // Same defect, aimed one statement deeper: with two item lines, the
        // first one landing and the second failing is the exact shape #89
        // describes — an entry whose totals no longer match its parts.
        final (id, removed) = await seedAndDelete();
        await db.customStatement('''
        CREATE TRIGGER sabotage_second_item
        BEFORE INSERT ON line_items
        WHEN NEW.name = 'Bread'
        BEGIN
          SELECT RAISE(ABORT, 'second item refused');
        END;
      ''');

        Object? thrown;
        try {
          await repo.restoreEntry(removed);
        } catch (e) {
          thrown = e;
        }
        expect(
          thrown,
          isNotNull,
          reason: 'the name-scoped trigger has to fire on the second row',
        );
        expect(
          await state(id),
          {'entry': null, 'items': <Object?>[]},
          reason:
              'an entry with one of its two item lines is the corruption this '
              'issue is about, not a partial success',
        );
      },
    );

    test('a re-import that took the bank id first keeps its row and still '
        'gets its item lines back', () async {
      // The pre-existing conflict path, pinned rather than changed: the parent
      // insert is skipped because the row is already back in the form the
      // import wrote, so undo must not throw five seconds after the tap and
      // must not overwrite what the import decided.
      final (id, removed) = await seedAndDelete();
      final original = removed.entry;
      await db
          .into(db.transactions)
          .insert(
            TransactionsCompanion.insert(
              id: Value(id),
              accountId: original.accountId,
              dateDays: original.dateDays,
              amountMinor: 4200,
              currencyCode: original.currencyCode,
              source: original.source,
              categoryId: Value(original.categoryId),
              note: const Value('re-imported'),
              externalId: const Value('FITID-duplicate'),
            ),
          );

      await expectLater(repo.restoreEntry(removed), completes);

      final row = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(
        row.note,
        're-imported',
        reason: 'undo did not clobber the import',
      );
      expect(row.amountMinor, 4200);
      // The conflict skips only the parent insert. The item lines are the rest
      // of the undo, and a loop that quietly stopped running would leave this
      // test green while Undo restored half a row (review lane, WARN).
      final items = await (db.select(
        db.lineItems,
      )..where((li) => li.transactionId.equals(id))).get();
      expect(items.map((li) => li.name).toSet(), {'Milk', 'Bread'});
    });
  });
}
