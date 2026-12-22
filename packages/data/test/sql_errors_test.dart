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

/// #81: `isUniqueConflict` must mean "this row is already present" and nothing
/// else. Every SQLite constraint violation reports primary code 19, so a
/// classifier that accepts 19 calls a failed CHECK a duplicate — which at the two
/// call sites means a CSV row silently dropped and reported as already imported,
/// and an Undo that returns normally while restoring nothing.
library;

import 'dart:ffi';

import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  // Runtimes ship libsqlite3.so.0 (SONAME); the bare libsqlite3.so symlink only
  // exists with the -dev package, which CI images don't carry. This file opens a
  // database directly rather than through AppDatabase, so it needs the stanza too
  // — pipeline 1386 `data-test` failed all five tests here with "Failed to load
  // dynamic library 'libsqlite3.so'" while the same file was green locally, because
  // this box has the -dev symlink and the runner does not. The CI guard
  // (`tools/ci/sqlite-loader-stanza.sh`) only greps files that mention AppDatabase,
  // so it passed this one; the stanza cannot be shared because it is per-isolate
  // and must precede the first open.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  /// The DDL the probe used, so the codes under test are this driver's own and
  /// not a transcription. Measured 2026-12-20: PK ext=1555, UNIQUE ext=2067,
  /// CHECK ext=275, NOT NULL ext=1299 — all four with resultCode 19.
  late Database db;

  setUp(() {
    db = sqlite3.openInMemory();
    db.execute(
      'CREATE TABLE pk_t (id INTEGER PRIMARY KEY, v TEXT NOT NULL, '
      'c INTEGER CHECK (c > 0))',
    );
    db.execute("INSERT INTO pk_t VALUES (1, 'a', 5)");
    db.execute('CREATE TABLE uq_t (x TEXT)');
    db.execute("INSERT INTO uq_t VALUES ('z')");
    db.execute('CREATE UNIQUE INDEX ux ON uq_t(x)');
  });

  tearDown(() => db.dispose());

  SqliteException raise(void Function() f) {
    try {
      f();
    } on SqliteException catch (e) {
      return e;
    }
    throw StateError('expected a SqliteException');
  }

  test('a PRIMARY KEY duplicate is a conflict', () {
    final e = raise(() => db.execute("INSERT INTO pk_t VALUES (1, 'b', 5)"));
    expect(e.resultCode, 19);
    expect(e.extendedResultCode, 1555);
    expect(isUniqueConflict(e), isTrue);
  });

  test('a UNIQUE violation is a conflict', () {
    final e = raise(() => db.execute("INSERT INTO uq_t VALUES ('z')"));
    expect(e.resultCode, 19);
    expect(e.extendedResultCode, 2067);
    expect(isUniqueConflict(e), isTrue);
  });

  test('a CHECK violation is NOT a conflict (#81)', () {
    final e = raise(() => db.execute("INSERT INTO pk_t VALUES (2, 'c', -1)"));
    expect(e.resultCode, 19);
    expect(e.extendedResultCode, 275);
    expect(isUniqueConflict(e), isFalse);
  });

  test('a NOT NULL violation is NOT a conflict (#81)', () {
    final e = raise(
      () => db.execute('INSERT INTO pk_t (id, v, c) VALUES (3, NULL, 5)'),
    );
    expect(e.resultCode, 19);
    expect(e.extendedResultCode, 1299);
    expect(isUniqueConflict(e), isFalse);
  });

  test('a wrapped exception is matched on its message', () {
    // The wrapper carries the SQLite text and no codes; this half was always the
    // safe one and must stay so.
    expect(
      isUniqueConflict(StateError('UNIQUE constraint failed: transactions.id')),
      isTrue,
    );
    expect(
      isUniqueConflict(StateError('CHECK constraint failed: c > 0')),
      isFalse,
    );
  });
}
