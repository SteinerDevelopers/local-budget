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

/// The sqlite3 native library the tests load, in one place (#94).
///
/// drift's default resolver asks the dynamic loader for the bare
/// `libsqlite3.so`. That name is the *development* symlink, shipped by
/// `libsqlite3-dev`; the runtime image, the CI container, and a plain Debian
/// box carry only `libsqlite3.so.0`. So a database test that says nothing about
/// the library does not fail in a way that reads like a test problem: it fails
/// inside `_NativeDelegate._defaultResolver`, with a `dlopen` message naming a
/// `.so` nobody wrote, and every `test()` in the file goes down with it.
///
/// This file exists because sixty-odd files repeat the three lines by hand and
/// three of them forgot — `notif_asked_store_test.dart`, `warm_resume_test.dart`
/// and `transfer_restage_test.dart`, all green on a machine that happens to
/// provide the dev symlink, red everywhere else. Green-here-red-there is not a
/// mystery to be re-solved per file; it is a missing seam. Call this at the top
/// of `main()` instead of pasting the resolver again:
///
/// ```dart
/// void main() {
///   useHostSqliteLibrary();
///   // … tests that open databases
/// }
/// ```
///
/// Linux only, like the calls it replaces: on the mobile and macOS builds the
/// bindings come from the Flutter plugin (`sqlite3_flutter_libs`) and the
/// default resolver is already correct there, so an override would claim to be
/// fixing something that is not broken.
///
/// `test/sqlite_override_guard_test.dart` fails the suite when a database test
/// has neither this call nor a hand-written `open.overrideFor`, and when the call
/// it does have sits below the file's first database — which is a call that does
/// nothing, because sqlite3 resolves its library once. That is the point: the
/// omission should turn the next change red, not cost the next person a morning
/// on their loader.
library;

import 'dart:ffi';

import 'package:sqlite3/open.dart';

/// The native names worth trying, in order.
///
/// `.so.0` first because it is the name that exists on every Linux this project
/// runs on — the runtime package ships it, the CI image ships it, a plain Debian
/// box ships it. The bare `libsqlite3.so` is the `libsqlite3-dev` symlink, and it
/// is tried second only so a developer machine that has the symlink but not the
/// SONAME (an odd box, but one that exists) still runs the suite rather than
/// being told to install something its tests do not need. The order is the point:
/// resolving `.so.0` first is what makes the result the same here and in CI,
/// which is the whole reason this file was written.
const _sonames = ['libsqlite3.so.0', 'libsqlite3.so'];

/// Points drift at the host's sqlite3 on Linux, `.so.0` ahead of the dev symlink.
/// Idempotent — `overrideFor` replaces the registered override, so calling it
/// from several files in one test isolate is harmless.
///
/// If neither name loads, that is a host with no sqlite3 at all, and the tests
/// cannot say anything true about a database. It throws, naming both names,
/// rather than letting the failure arrive later as drift's own resolver message —
/// which is the confusing error this file exists to replace.
void useHostSqliteLibrary() {
  open.overrideFor(OperatingSystem.linux, () {
    Object? lastError;
    for (final soname in _sonames) {
      try {
        return DynamicLibrary.open(soname);
      } catch (error) {
        lastError = error;
      }
    }
    throw StateError(
      'no sqlite3 native library on this host: tried ${_sonames.join(', ')}. '
      'Install the runtime library (apt install libsqlite3-0) — the bare '
      '`libsqlite3.so` needs libsqlite3-dev. Last loader error: $lastError',
    );
  });
}
