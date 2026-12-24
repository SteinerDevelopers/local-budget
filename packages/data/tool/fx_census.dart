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

// Read-only census of the FX scale-factor defect (#87) against one database
// file. Run it on a COPY pulled from a device or kit:
//
//   adb exec-out run-as <pkg> cat app_flutter/localbudget.sqlite > /tmp/kit.sqlite
//   dart run packages/data/tool/fx_census.dart /tmp/kit.sqlite
//
// It opens the file read-only and hashes it before and after, so "this changed
// nothing" is printed as a measured fact rather than promised. It never repairs
// anything: on #87 the owner ruled option A, and the era column that makes a
// repair safe shipped in !139; the rewrite stays the owner's call, and rows
// written before schema v8 have no era to repair against at all.

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:data/data.dart' show FxCensus, FxCensusException;
import 'package:sqlite3/open.dart' as sqlite3_open;

Future<void> main(List<String> args) async {
  // The bare `libsqlite3.so` soname is a -dev-package artifact; CI images and
  // this container carry only libsqlite3.so.0. Same override the test files use.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  if (args.length != 1) {
    stderr.writeln(
      'usage: dart run packages/data/tool/fx_census.dart '
      '<path-to-localbudget.sqlite>',
    );
    exitCode = 64;
    return;
  }
  try {
    final census = await FxCensus.run(args.first);
    stdout.write(census.formatReport());
    if (!census.unchanged) {
      // Unreachable under a read-only open; if it ever prints, the guarantee
      // broke and the operator needs to know in the exit code, not the prose.
      stderr.writeln(
        'CENSUS MODIFIED THE FILE — investigate before trusting it.',
      );
      exitCode = 1;
    }
  } on FileSystemException catch (e) {
    stderr.writeln('cannot read ${e.path}: ${e.osError?.message ?? e.message}');
    exitCode = 66;
  } on FxCensusException catch (e) {
    stderr.writeln(e.message);
    exitCode = 66;
  }
}
