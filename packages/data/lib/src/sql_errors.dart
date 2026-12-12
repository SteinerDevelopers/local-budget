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
import 'package:sqlite3/sqlite3.dart' show SqliteException;

/// A UNIQUE / PRIMARY KEY conflict, and only that. `SQLITE_CONSTRAINT_UNIQUE`
/// is 2067; 19 is the primary `SQLITE_CONSTRAINT` code for drivers that do not
/// report the extended variant. A wrapped exception is matched on its message
/// because the wrapper still carries the SQLite text.
bool isUniqueConflict(Object e) {
  if (e is SqliteException) {
    return e.extendedResultCode == 2067 || e.resultCode == 19;
  }
  return e.toString().contains('UNIQUE constraint failed');
}
