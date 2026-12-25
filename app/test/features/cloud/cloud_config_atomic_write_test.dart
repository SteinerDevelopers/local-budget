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

// #100 — `save()` used to open the destination file in truncate mode, so the
// old bytes were gone before the new ones existed and any reader in that
// window saw an empty list. These tests pin the write-and-rename contract:
// the target is only ever replaced, never emptied, and a write that fails
// leaves the previous list intact. No database here, so no sqlite override.
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/cloud/cloud_config.dart';

CloudDestination _dest(int i) => CloudDestination(
  id: 'nas$i',
  label: 'NAS $i',
  url: 'https://nas$i.example/dav',
  user: 'steiner',
  folder: 'localbudget',
);

void main() {
  late Directory dir;
  late File file;
  late CloudConfigStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('cloudcfg');
    file = File('${dir.path}/cloud-destinations.json');
    store = CloudConfigStore(file);
  });
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('a saved list round-trips and leaves no temp file behind', () async {
    await store.save([_dest(1), _dest(2)]);

    expect(store.load().map((d) => d.id), ['nas1', 'nas2']);
    expect(File('${file.path}.tmp').existsSync(), isFalse);
    expect(file.lengthSync(), greaterThan(0));
  });

  test('a save that cannot write leaves the previous list readable', () async {
    // Crash injection: an intact two-destination file on disk, then the write
    // is made impossible by occupying the temp name with a directory. Under
    // truncate-in-place the target is already 0 bytes by the time the failure
    // surfaces, so the user's destinations are destroyed by an attempt that
    // never completed. With write-and-rename the target is never opened for
    // writing, so the old list survives the failed call.
    await store.save([_dest(1), _dest(2)]);
    final before = file.readAsStringSync();

    Directory('${file.path}.tmp').createSync();
    try {
      await store.save([_dest(9)]);
      fail('save() succeeded while its temp path was a directory');
    } on FileSystemException {
      // expected: this is the crash being injected
    }

    expect(file.readAsStringSync(), before);
    expect(store.load().map((d) => d.id), ['nas1', 'nas2']);
  });

  test('a reader never observes a hole while a save is in flight', () async {
    // A wide payload so the write spans real time; the loop reads the target
    // through the public path (`load()`) for as long as the save is pending.
    final many = List.generate(4000, _dest);
    await store.save([_dest(1), _dest(2)]);

    var inFlight = 0;
    var empty = 0;
    var partial = 0;
    var done = false;
    final pending = store.save(many).whenComplete(() => done = true);
    while (!done) {
      inFlight++;
      final seen = store.load().length;
      if (seen == 0) {
        empty++;
      } else if (seen != 2 && seen != many.length) {
        partial++;
      }
      await Future<void>.delayed(Duration.zero);
    }
    await pending;

    // The interesting claim is the absence of both counters, whatever the
    // machine's timing did; `inFlight` is reported because a zero would mean
    // this test read nothing during the window and proved only the first case.
    debugPrint('in-flight reads: $inFlight, empty: $empty, partial: $partial');
    expect(empty, 0, reason: 'a reader saw the destination file as empty');
    expect(partial, 0, reason: 'a reader saw a torn destination file');
    expect(store.load().length, many.length);
  });

  test('a half-written temp file from a crash does not affect load', () async {
    await store.save([_dest(1), _dest(2)]);
    File('${file.path}.tmp').writeAsStringSync('[{"id": "nas9", "lab');

    expect(store.load().map((d) => d.id), ['nas1', 'nas2']);

    // The next save reclaims the name rather than failing on it.
    await store.save([_dest(1), _dest(2), _dest(3)]);
    expect(store.load().map((d) => d.id), ['nas1', 'nas2', 'nas3']);
    expect(File('${file.path}.tmp').existsSync(), isFalse);
  });
}
