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

/// Shared classification of SQLite failures. Two places need to distinguish
/// "this row is already there" from "the store is failing", and getting that
/// wrong in either direction is a data-loss bug: treating a real failure as a
/// conflict silently writes less than the user approved, while treating a
/// conflict as fatal kills a batch over one row.
library;

import 'package:sqlite3/sqlite3.dart' show SqliteException;

/// A UNIQUE / PRIMARY KEY conflict, and only that (#81).
///
/// The extended code is authoritative when the driver reports it: 2067 is
/// `SQLITE_CONSTRAINT_UNIQUE` and 1555 is `SQLITE_CONSTRAINT_PRIMARYKEY`. Both
/// mean "this row is already present", which is the only thing this predicate is
/// for.
///
/// The primary code 19 (`SQLITE_CONSTRAINT`) is deliberately **not** accepted. It
/// is the *family* code, and every constraint violation reports it: measured on
/// this repo's own sqlite3 driver (probe, `sqlite3.openInMemory`, raw DDL, run
/// 2026-12-20) all four shapes arrive as `code=19` with distinct extended codes —
/// PRIMARY KEY `ext=1555`, UNIQUE `ext=2067`, CHECK `ext=275`, NOT NULL
/// `ext=1299`. Accepting 19 therefore called a failed CHECK and a null column
/// "already imported", which at the two call sites means a CSV row silently
/// dropped and reported as a duplicate of money the user already has, and an
/// Undo that returns normally while restoring nothing.
///
/// A wrapped exception is matched on its message because the wrapper still carries
/// the SQLite text; that half was always the safe one, since a PK violation's own
/// message reads `UNIQUE constraint failed: transactions.id`.
bool isUniqueConflict(Object e) {
  if (e is SqliteException) {
    return e.extendedResultCode == 2067 || e.extendedResultCode == 1555;
  }
  return e.toString().contains('UNIQUE constraint failed');
}
