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

// #94 — the guard that keeps `support/host_sqlite.dart` from being forgotten.
//
// The failure this prevents is not a failing assertion. It is a whole file of
// tests dying inside drift's default resolver because the machine running them
// has `libsqlite3.so.0` and not the dev symlink `libsqlite3.so`. Three files
// sat in that state while passing locally, because one developer box carries a
// hand-made `libsqlite3.so` on `LD_LIBRARY_PATH` — the single configuration in
// the fleet that hides the defect. Measured before the fix, with that variable
// unset, `notif_asked_store_test.dart` alone lost 4 tests to
// `_NativeDelegate._defaultResolver`.
//
// So this is a file scan, not a runtime probe: it asks whether every test that
// opens a database says where the native library comes from, in either of the
// two accepted forms. It touches no database, so it runs wherever the rest of
// the suite runs.
//
// Two edges of this scan are stated rather than left implicit, because a guard
// that hides its own edges reads as coverage. It walks `*_test.dart` only, so a
// helper in a non-test file that opens a database is invisible to it — today
// the only such helper is `packages/data/test/utils/sqlite_test_setup.dart`,
// whose body carries its own `open.overrideFor` and therefore satisfies the
// accepted form if it is ever scanned, and a test that merely *calls* it would
// be flagged until it names the library itself. And it matches text, so a
// comment mentioning `AppDatabase` inside a file that opens a database counts.
// Both edges fail toward "add a sentence to a test file", not toward silence.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A file that constructs a database, by any route this repo uses.
final _opensDatabase = RegExp(
  r'\bAppDatabase\b|NativeDatabase|sqlite3\.open\(|\bopenFile\(|\binMemory\(',
);

/// Either the shared helper or a hand-written override. The files that predate
/// #94 keep their inline call; this guard is here to stop the count of omissions
/// from growing, not to churn a tree that already works.
bool _pinsTheLibrary(String text) =>
    text.contains('overrideFor') || text.contains('host_sqlite');

/// Whole-line comments removed, so prose about a database does not read as a
/// database. Trailing comments are kept: a file that mentions `AppDatabase` at
/// the end of a line still constructs one on that line, and being strict here
/// costs a sentence in a test file rather than missing a hole.
String _codeOf(String text) =>
    text.split('\n').where((l) => !l.trimLeft().startsWith('//')).join('\n');

void main() {
  test('every database test pins the sqlite soname (#94)', () {
    // Every path below is relative, so this guard's verdict is a function of the
    // directory it was run from. The app-test job does `cd app` before
    // `flutter test`; anywhere else yields zero roots, which the assertions
    // below do catch — but with a complaint about `../packages` when the mistake
    // is the cwd. Name the cause where it can be fixed.
    final appPubspec = File('pubspec.yaml');
    expect(
      appPubspec.existsSync() &&
          appPubspec.readAsStringSync().contains('name: local_budget'),
      isTrue,
      reason:
          'this guard walks `test/`, `test_goldens/` and `../packages` '
          'relative to the cwd; run it from the app/ directory, the way the '
          'app-test job does',
    );

    final packageRoots = Directory('../packages')
        .listSync()
        .whereType<Directory>()
        .map((d) => Directory('${d.path}/test'))
        .where((d) => d.existsSync())
        .toList();
    // The scan is evidence only if the roots it walked are the roots that
    // exist. A typo here would shrink the scan toward nothing and report green,
    // which is worse than no guard: it reads as coverage. So the shape of the
    // tree is asserted before its contents, and the number of database tests
    // found is asserted to be in the range the tree is actually in — 69 today,
    // counted excluding this file (34 in app/test, 34 in packages/data/test,
    // one in app/test_goldens; the other four packages open no databases).
    expect(
      packageRoots.length,
      greaterThanOrEqualTo(5),
      reason:
          'expected five sibling packages under ../packages to carry test/ '
          'directories; fewer means this guard is scanning the wrong tree',
    );

    // `test_goldens` is a root of its own, not a subdirectory of `test/`: the
    // goldens job runs `flutter test test_goldens` (`.gitlab-ci.yml`), and
    // golden_test.dart opens ten-odd in-memory databases with its own override
    // at :94. A guard that walked only `test/` would call that suite clean
    // because it never looked — which is the failure mode this file exists to
    // prevent, applied to the guard itself.
    final roots = [
      Directory('test'),
      Directory('test_goldens'),
      ...packageRoots,
    ];
    var databaseTests = 0;
    final offenders = <String>[];
    final misplacedPins = <String>[];
    for (final root in roots) {
      for (final entry in root.listSync(recursive: true).whereType<File>()) {
        if (!entry.path.endsWith('_test.dart') ||
            entry.path.endsWith('sqlite_override_guard_test.dart')) {
          continue;
        }
        final text = entry.readAsStringSync();
        if (!_opensDatabase.hasMatch(text)) continue;
        databaseTests++;
        if (!_pinsTheLibrary(text)) offenders.add(entry.path);

        final code = _codeOf(text);
        // The override is read once. sqlite3 caches its library on first use
        // (`sqlite3-2.9.4/lib/src/ffi/api.dart:12`: `_sqlite3 ??=
        // FfiSqlite3(open.openSqlite())`), so a call placed after the isolate's
        // first database does nothing at all — and does it quietly, which is how
        // a file ends up red again for the reason this guard was written for.
        // Text order stands in for execution order: enough to catch the call
        // pasted into a test body, and the import that was never called.
        if (code.contains('host_sqlite')) {
          final pinAt = code.indexOf('useHostSqliteLibrary(');
          final dbAt = _opensDatabase.firstMatch(code)?.start ?? -1;
          if (pinAt < 0 || (dbAt >= 0 && pinAt > dbAt)) {
            misplacedPins.add(entry.path);
          }
        }
      }
    }

    expect(
      databaseTests,
      greaterThan(50),
      reason:
          'the tree carries 69 database tests today; a much smaller count '
          'means the scan skipped a root rather than finding a clean tree',
    );
    expect(
      offenders,
      isEmpty,
      reason:
          'these tests open a database without saying which native sqlite '
          'to load: they pass on a box that happens to provide the dev symlink '
          "`libsqlite3.so` and die in drift's `_defaultResolver` everywhere "
          'else. Make `useHostSqliteLibrary();` from '
          'features/support/host_sqlite.dart the first statement of main().\n'
          '  ${offenders.join('\n  ')}',
    );
    expect(
      misplacedPins,
      isEmpty,
      reason:
          'these files import the helper but never call it, or call it after '
          'the first database reference in the file. sqlite3 resolves its '
          'library once, so a late call is a call that does nothing: the file '
          'looks pinned and still uses the default resolver. Put '
          '`useHostSqliteLibrary();` as the first statement of main(), above '
          'anything that touches a database.\n'
          '  ${misplacedPins.join('\n  ')}',
    );
  });
}
