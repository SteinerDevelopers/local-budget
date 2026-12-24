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

  /// The 4th of the 7 expense defaults, chosen so three inserts have already
  /// landed when it fails — enough that an unwrapped seed leaves evidence.
  const killOn = 'Utilities';

  Future<void> sabotageSeed() => db.customStatement(
    'CREATE TRIGGER sabotage_seed BEFORE INSERT ON categories '
    "WHEN NEW.name = '$killOn' "
    "BEGIN SELECT RAISE(ABORT, 'seed sabotage'); END",
  );

  List<String> namesOf(List<Category> rows) => rows.map((c) => c.name).toList();

  group('ensureDefaults atomicity (#90)', () {
    test('a seed that dies halfway leaves no partial default list', () async {
      await sabotageSeed();

      Object? thrown;
      try {
        await repo.ensureDefaults();
      } catch (e) {
        thrown = e;
      }
      expect(
        thrown,
        isNotNull,
        reason: 'the trigger has to fire, or this test proves nothing',
      );

      // The defect in one assertion. `ensureDefaults` opens with "does any
      // category exist", so whatever survived the abort is not a transient
      // state: the next launch sees a non-empty table, returns, and the four
      // defaults that never arrived are missing for the life of the store.
      // Nothing repairs it — no version stamp, no retry, no error the user
      // would ever see.
      final rows = await repo.categories();
      expect(
        namesOf(rows),
        isEmpty,
        reason:
            'a half-seeded default list is permanent damage, and what '
            'survived here was ${namesOf(rows)}',
      );
    });

    test('the rolled-back seed leaves no half-made default account', () async {
      // The account is part of the same first-launch act, so it belongs inside
      // the same boundary. Left outside, an aborted seed would commit a Cash
      // account with no category list behind it — the same half state, and the
      // kind of row a later "does the store exist?" check would read as done.
      await sabotageSeed();
      await expectLater(repo.ensureDefaults(), throwsA(anything));

      expect(
        await repo.accounts(),
        isEmpty,
        reason:
            'the account insert is part of the seed, so the abort takes '
            'it back with the categories',
      );

      // And it is a rollback, not a deletion: the next launch recreates the
      // account it never got to keep, then seeds.
      await db.customStatement('DROP TRIGGER sabotage_seed');
      await repo.ensureDefaults();
      expect(await repo.accounts(), hasLength(1));
    });

    test('the next launch completes the seed the abort interrupted', () async {
      await sabotageSeed();
      await expectLater(repo.ensureDefaults(), throwsA(anything));
      await db.customStatement('DROP TRIGGER sabotage_seed');

      // The recovery the first test's emptiness makes possible: with nothing
      // written, the guard still admits the seed, and the whole list arrives.
      await repo.ensureDefaults();
      final names = namesOf(await repo.categories());
      expect(
        names.toSet(),
        <String>{
          ...LedgerE1.defaultExpenseCategories.keys,
          ...LedgerE1.defaultIncomeCategories.keys,
        },
        reason: 'every default, not the prefix that happened to land',
      );
      expect(
        names.length,
        names.toSet().length,
        reason: 'the retry must not double-write the names it re-seeds',
      );
    });

    test('a default the user deleted is not resurrected', () async {
      // This pins what the fix deliberately does NOT do. The tempting repair —
      // "insert any default name that is missing" — would also re-add a
      // category the user deleted on purpose, on every launch, forever.
      // Deleting a default is a supported act (§2.4, and #64 built a whole
      // repointing story around removing categories), so an empty-ish list can
      // mean a choice and not a crash. The all-or-nothing transaction is the
      // half that can be fixed without overriding that choice.
      await repo.ensureDefaults();
      await (db.delete(
        db.categories,
      )..where((t) => t.name.equals('Food'))).go();

      await repo.ensureDefaults();
      expect(
        namesOf(await repo.categories()),
        isNot(contains('Food')),
        reason:
            'the guard is what respects a deletion; a name-based repair '
            'would bring it back on the next open',
      );
    });
  });
}
