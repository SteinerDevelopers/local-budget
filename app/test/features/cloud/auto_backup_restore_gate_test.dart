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

// Review 2026-12-12: the nightly upload isolate must not read the ledger
// folder while a restore is replacing it. Its own file, because it walks the
// real `autoBackupFromDisk` path against a real directory.
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:data/data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/cloud/auto_backup.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('autobak-gate'));
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('a tick that finds a restore in progress uploads nothing', () async {
    File(
      '${dir.path}/${RestoreGate.fileName}',
    ).writeAsStringSync('${DateTime.now().millisecondsSinceEpoch} holder');

    // `true` is the point, not just the absence of work: a `false` here is a
    // failed task to WorkManager and a `false` out of the tick counts a
    // failure into the destination's autoFails, which is what the "failing
    // (N×)" badge reads. Nothing failed, so the badge must not move.
    expect(await autoBackupFromDisk(dir.path), isTrue);
    expect(dir.listSync().map((e) => e.path.split('/').last), [
      RestoreGate.fileName,
    ], reason: 'the tick opened, read, and wrote nothing in the app folder');
  });

  // What makes the assertion above more than "a function returned true":
  // `auto_backup_test.dart` drives the same `runAutoBackupTick` over an
  // unmarked folder and observes it build and upload per destination, so the
  // tick is known to do work when nothing is held. The marker is the only
  // difference between that suite and this test.
  //
  // An ungated control call here was tried and dropped: on a bare folder with
  // no enrolled destination `autoBackupFromDisk` has nothing to do, and its
  // return value measured both true and false across runs of the same code.
  // A control that is not stable is not evidence, and the existing suite is
  // better evidence anyway.
}
