// Steiner Budget — shared SQLite test setup for drift tests.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ffi';
import 'package:sqlite3/open.dart' as sqlite3_open;

/// Configure SQLite3 to load the system library on Linux.
/// Call this once at the top of any test file that opens a drift database.
void configureSqliteForLinux() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );
}
