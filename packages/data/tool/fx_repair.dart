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

// Adjudicated repair for the FX scale-factor defect (#87), run against **a copy
// pulled from the device** the way the census is:
//
//   adb exec-out run-as <pkg> cat app_flutter/localbudget.sqlite > /tmp/kit.sqlite
//   dart run packages/data/tool/fx_repair.dart /tmp/kit.sqlite
//   dart run packages/data/tool/fx_repair.dart /tmp/kit.sqlite --apply --confirm=REPAIR
//
// With no `--apply` this is a read-only preview of exactly which rows would be
// rewritten, each labelled PROVABLE (the row records the base it was priced
// against) or ASSUMED (no era recorded, so the factor came from today's base).
// Nothing in the app calls this: no upgrade rewrites anyone's money. The
// rewrite is for an operator who has read the preview, and it copies the file
// first — see lib/src/fx_repair.dart for why a migration was the wrong shape.
//
// Exit codes: 64 bad arguments, 66 unreadable or refused (nothing written),
// 1 an invariant broke (rows dropped from the plan, or a second plan after
// applying still found work).

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:data/data.dart' show FxRepair, FxRepairException;
import 'package:sqlite3/open.dart' as sqlite3_open;

Future<void> main(List<String> args) async {
  // The bare `libsqlite3.so` soname is a -dev-package artifact; CI images and
  // this container carry only libsqlite3.so.0. Same override the tests use.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  String? path;
  var apply = false;
  String? confirm;
  for (final a in args) {
    if (a == '--apply') {
      apply = true;
    } else if (a.startsWith('--confirm=')) {
      confirm = a.substring('--confirm='.length);
    } else if (a.startsWith('-')) {
      stderr.writeln('unknown option: $a');
      exitCode = 64;
      return;
    } else if (path == null) {
      path = a;
    } else {
      stderr.writeln('unexpected extra argument: $a');
      exitCode = 64;
      return;
    }
  }
  if (path == null) {
    stderr.writeln(
      'usage: dart run packages/data/tool/fx_repair.dart '
      '<path-to-localbudget.sqlite> [--apply --confirm=REPAIR]',
    );
    exitCode = 64;
    return;
  }

  try {
    // Plan once, print once, and apply *that* plan: applyPlan re-verifies the
    // file digest, so the rows written are the rows shown above it.
    final plan = await FxRepair.plan(path);
    stdout.write(plan.formatPlan());
    if (!apply) {
      if (!plan.unchanged) {
        stderr.writeln(
          'PLAN MODIFIED THE FILE — investigate before trusting it.',
        );
        exitCode = 1;
      } else if (!plan.reconciles) {
        stderr.writeln(
          'PLAN DOES NOT RECONCILE — this tool dropped rows. Do not apply.',
        );
        exitCode = 1;
      }
      return;
    }
    if (!plan.unchanged || !plan.reconciles) {
      // Same invariants, checked before a rewrite rather than after a preview:
      // a tool that cannot account for every row must not be writing any.
      stderr.writeln(
        plan.unchanged
            ? 'refusing to apply: the plan does not account for every row.'
            : 'refusing to apply: planning modified the file.',
      );
      exitCode = 1;
      return;
    }

    final done = await FxRepair.applyPlan(plan, confirm: confirm ?? '');
    stdout.write(done.formatReport());
    if (done.rowsChanged != plan.count) {
      stderr.writeln(
        'rewrote ${done.rowsChanged} of ${plan.count} planned rows — restore '
        '${done.backupPath}.',
      );
      exitCode = 1;
    } else if (done.replanCount != 0) {
      stderr.writeln(
        'NOT IDEMPOTENT — a second plan still finds ${done.replanCount} rows. '
        'Restore ${done.backupPath} and investigate.',
      );
      exitCode = 1;
    }
  } on FileSystemException catch (e) {
    stderr.writeln('cannot read ${e.path}: ${e.osError?.message ?? e.message}');
    exitCode = 66;
  } on FxRepairException catch (e) {
    stderr.writeln(e.message);
    exitCode = 66;
  }
}
