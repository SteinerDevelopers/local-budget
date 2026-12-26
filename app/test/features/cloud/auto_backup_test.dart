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

// E7b §3.3 — automatic backups. The tick is pure Dart (no plugin), so
// the retry budget, key enrolment, and schedule sync are unit-testable
// end to end; the Workmanager scheduler itself is only reachable on a
// device and stays behind the CloudAutoScheduler seam tested here.
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data';

import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/cloud/auto_backup.dart';
import 'package:local_budget/features/cloud/cloud_backup_screen.dart';
import 'package:local_budget/features/cloud/cloud_config.dart';
import 'package:local_budget/features/cloud/cloud_hub.dart';
import 'package:local_budget/features/cloud/secret_store.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

import '../support/real_settle.dart';

class _FakeTarget implements CloudTarget {
  final Map<String, Uint8List> files = {};
  bool failing = false;

  @override
  Future<void> ensureCollection(String relPath) async {}

  @override
  Future<List<CloudObject>> list(String relPath) async => [
    for (final e in files.entries)
      if (e.key.startsWith('$relPath/'))
        CloudObject(
          name: e.key.substring(relPath.length + 1),
          path: e.key,
          size: e.value.length,
          modified: DateTime.utc(2026, 10),
        ),
  ];

  @override
  Future<void> put(String relPath, Uint8List bytes) async {
    if (failing) throw StateError('webdav 503');
    files[relPath] = bytes;
  }

  @override
  Future<Uint8List> get(String relPath) async => files[relPath]!;

  @override
  Future<void> delete(String relPath) async => files.remove(relPath);
}

/// Records every reconcile so the widget test can assert the scheduler
/// saw exactly the toggle changes the user made.
class _FakeScheduler implements CloudAutoScheduler {
  final List<List<String>> syncs = [];

  @override
  Future<void> sync({
    required List<CloudDestination> destinations,
    required String? docsDir,
  }) async {
    syncs.add([
      for (final d in destinations)
        if (d.autoBackup) d.id,
    ]);
  }
}

const _base = CloudDestination(
  id: 'nas1',
  label: 'NAS',
  url: 'https://nas.example/dav',
  user: 'steiner',
  folder: 'localbudget',
);

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late MemoryCloudSecretStore store;
  late _FakeTarget target;
  late _FakeScheduler scheduler;
  late WriteTracker tracker;
  late CloudHub hub;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('autobak');
    store = MemoryCloudSecretStore();
    target = _FakeTarget();
    scheduler = _FakeScheduler();
    tracker = WriteTracker();
    hub = CloudHub(
      config: TrackedCloudConfigStore(
        File('${tmp.path}/cloud-destinations.json'),
        tracker: tracker,
      ),
      secrets: store,
      targets: (d, pw) => target,
      auto: scheduler,
    );
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  Future<void> enrol(CloudDestination d, {int autoFails = 0}) async {
    await hub.setBackupKey(d, 'daily key');
    await hub.upsert(d.copyWith(autoBackup: true, autoFails: autoFails));
  }

  Future<bool> tick() =>
      runAutoBackupTick(hub: hub, buildBackup: (k) async => Uint8List(16));

  CloudDestination dest() => hub.destinations().single;

  // ---- the tick (§3.3 retry budget) -------------------------------------

  test(
    'enrolled destination uploads; success keeps the counter at zero',
    () async {
      await enrol(_base);
      expect(await tick(), isTrue);
      expect(target.files.keys, hasLength(1));
      expect(
        target.files.keys.single.startsWith('localbudget/localbudget-default-'),
        isTrue,
      );
      expect(dest().autoFails, 0);
    },
  );

  test(
    'a success after failures resets the counter (§3.3 quiet badge off)',
    () async {
      await enrol(_base, autoFails: kAutoFailBadgeAfter);
      expect(await tick(), isTrue);
      expect(dest().autoFails, 0);
    },
  );

  test('failure inside the budget counts one and asks for a retry', () async {
    await enrol(_base);
    target.failing = true;
    expect(await tick(), isFalse); // WorkManager re-runs with backoff
    expect(dest().autoFails, 1);
    expect(target.files, isEmpty);
  });

  test('the third consecutive failure goes quiet — badge takes over', () async {
    await enrol(_base, autoFails: kAutoFailBadgeAfter - 1);
    target.failing = true;
    // Unbounded WorkManager retries would spam a dead server forever;
    // at the budget we return true and let the Settings badge speak.
    expect(await tick(), isTrue);
    expect(dest().autoFails, kAutoFailBadgeAfter);
  });

  test(
    'a destination without its enrolled key fails like a dead server',
    () async {
      await hub.upsert(_base.copyWith(autoBackup: true)); // toggle sans key
      expect(await tick(), isFalse);
      expect(dest().autoFails, 1);
      expect(target.files, isEmpty);
    },
  );

  test('destinations without the toggle are never touched', () async {
    await hub.upsert(_base);
    expect(await tick(), isTrue);
    expect(target.files, isEmpty);
    expect(dest().autoFails, 0);
  });

  test(
    'a whole-file-unreadable config is a failure, not a success',
    () async {
      // `destinations()` answers empty for a file that may hold
      // auto-enabled destinations; reporting success over it would be the
      // background half of the silence #108 C fixed on the screen. The
      // tick must say failure and must not overwrite the bytes it cannot
      // read.
      File('${tmp.path}/cloud-destinations.json').writeAsStringSync(
        'not json at all',
      );
      expect(await tick(), isFalse);
      expect(target.files, isEmpty);
      expect(
        File('${tmp.path}/cloud-destinations.json').readAsStringSync(),
        'not json at all',
      );
    },
  );

  test('the tick persists its outcome — survives a restart', () async {
    await enrol(_base);
    target.failing = true;
    await tick();
    // A fresh hub off the same file: the badge reads disk, not memory.
    final reopened = CloudHub(
      config: CloudConfigStore(File('${tmp.path}/cloud-destinations.json')),
      secrets: store,
      targets: (d, pw) => target,
    );
    expect(reopened.destinations().single.autoFails, 1);
  });

  // ---- config + key lifecycle -------------------------------------------

  test('legacy config without the auto fields loads untouched', () async {
    // The exact shape 5803be0 shipped — pre-§3.3 records must still load.
    File('${tmp.path}/cloud-destinations.json').writeAsStringSync('''
[{"id":"nas1","label":"NAS","url":"https://nas.example/dav","user":"steiner","folder":"localbudget"}]
''');
    final reopened = CloudHub(
      config: CloudConfigStore(File('${tmp.path}/cloud-destinations.json')),
      secrets: store,
    );
    expect(reopened.destinations().single.autoBackup, isFalse);
    expect(reopened.destinations().single.autoFails, 0);
  });

  test('removing a destination scrubs the backup key and re-syncs', () async {
    await enrol(_base);
    await hub.remove(_base);
    expect(await store.get('cloud-autokey-nas1'), isNull);
    expect(scheduler.syncs.last, isEmpty); // schedule cancelled
  });

  // ---- the Settings toggle -----------------------------------------------

  Future<void> pumpScreen(WidgetTester tester) => tester
      .pumpWidget(
        MaterialApp(
          home: CloudBackupScreen(
            hub: hub,
            docsDir: tmp,
            buildBackup: (pw) async => Uint8List.fromList([1]),
          ),
        ),
      )
      .then((_) => tester.pumpAndSettle());

  Future<void> tapReal(WidgetTester tester, Finder f) =>
      tester.runAsync(() async {
        await tester.ensureVisible(f);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tap(f);
        await tester.pumpAndSettle();
        await Future<void>.delayed(const Duration(milliseconds: 80));
        await tester.pumpAndSettle();
      });

  testWidgets('enrol: passphrase sheet → key stored, tile shows auto daily', (
    tester,
  ) async {
    await tester.runAsync(() => hub.upsert(_base, password: 'pw'));
    await pumpScreen(tester);

    await tapReal(tester, find.byKey(const Key('dest-nas1')));
    await tapReal(tester, find.byKey(const Key('cloud-auto')));

    await tester.enterText(find.byKey(const Key('passphrase-field')), 'dkey');
    await tester.enterText(
      find.byKey(const Key('passphrase-confirm-field')),
      'dkey',
    );
    await tapReal(tester, find.byKey(const Key('passphrase-next')));
    // Wait for all post-conditions the test asserts below — key in store,
    // scheduler synced, tile redrawn — not just the flag flip. On a
    // contended CI runner the writes land late and a flag-only wait made
    // the later expects flake.
    //
    // #69's repro says this comment over-claimed: the condition below waited
    // for the flag, the key and the sync — everything except the tile the two
    // render expects then look at. The screen rebuilds once the store settles,
    // so on a starved runner the last pump of the wait landed before that
    // frame and the expect read the pre-save tree. A wait must include what the
    // test claims, so the tile is part of the condition now — #104 kept that
    // and removed the elapsed-time bet: the loop advances on the config writes
    // themselves, so a slow runner costs wall clock, never a tick count.
    await settleReal(
      tester,
      tracker,
      done: () async {
        // Not `dest()`: this poll used to race a real hole — `save()`
        // truncated cloud-destinations.json before it wrote, and `load()`
        // swallowed that empty read as an empty list. #100 closed the hole
        // (write-and-rename), but the predicate stays exactly as written: the
        // poll still races a write, a call using `.single` across a transient
        // empty read still raises StateError "No element" — measured in 3 runs
        // of one contended wave, and it was this longer predicate that walked
        // into it. Zero destinations is not the post-condition; it is a retry.
        final ds = hub.destinations();
        return ds.length == 1 &&
            ds.single.autoBackup &&
            (await store.get('cloud-autokey-nas1')) != null &&
            scheduler.syncs.isNotEmpty &&
            // Mirrors the expects below rather than approximating them: they
            // want exactly one tile, so the wait asks for one. A duplicate
            // then fails on the expect, where a reader sees the "Found 2",
            // instead of slipping through an `isNotEmpty`.
            find.textContaining('auto: daily').evaluate().length == 1 &&
            find.byKey(const Key('auto-on-nas1')).evaluate().length == 1;
      },
      what: 'enrol: key stored + schedule synced + tile drawn',
    );

    expect(await store.get('cloud-autokey-nas1'), 'dkey'); // §3.3 enrol once
    expect(scheduler.syncs.last, ['nas1']);
    expect(find.textContaining('auto: daily'), findsOneWidget);
    expect(find.byKey(const Key('auto-on-nas1')), findsOneWidget);
  });

  testWidgets('cancel the sheet enrols nothing', (tester) async {
    await tester.runAsync(() => hub.upsert(_base, password: 'pw'));
    await pumpScreen(tester);
    await tapReal(tester, find.byKey(const Key('dest-nas1')));
    await tapReal(tester, find.byKey(const Key('cloud-auto')));
    await tester.tapAt(const Offset(5, 5)); // barrier dismiss → pop(null)
    await tester.pumpAndSettle();
    expect(dest().autoBackup, isFalse);
    expect(await store.get('cloud-autokey-nas1'), isNull);
  });

  testWidgets('switch off deletes the key and stops the schedule', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await hub.upsert(_base, password: 'pw');
      await hub.setBackupKey(_base, 'dkey');
      await hub.upsert(_base.copyWith(autoBackup: true));
    });
    await pumpScreen(tester);
    expect(find.byKey(const Key('auto-on-nas1')), findsOneWidget);

    await tapReal(tester, find.byKey(const Key('dest-nas1')));
    await tapReal(tester, find.byKey(const Key('cloud-auto'))); // off: no sheet
    // Wait for BOTH halves of the off-switch (#51): CI must not adjudicate
    // a race between the flag flip and the key scrub. The lib scrubs before
    // flipping, so this settles as one state change; the contract is
    // "off means off" — no moment where off and key-alive coexist.
    await settleReal(
      tester,
      tracker,
      done: () async {
        // Same guard as the enrol case: this predicate polls while the
        // off-switch is rewriting the config file, so `dest()` here is exactly
        // where StateError "No element" was measured. #100 removed the
        // truncate window; the retry predicate outlives it on purpose.
        final ds = hub.destinations();
        return ds.length == 1 &&
            !ds.single.autoBackup &&
            (await store.get('cloud-autokey-nas1')) == null &&
            // The tile leaving the tree is the third half of "off": the expect
            // at the bottom of this test reads the rendered tree, and a wait on
            // storage alone lets it see the tile still there (#69 — line 338,
            // `findsNothing` answered "Found 1").
            find.byKey(const Key('auto-on-nas1')).evaluate().isEmpty;
      },
      what: 'off: flag cleared, key scrubbed, tile removed',
    );

    expect(await store.get('cloud-autokey-nas1'), isNull); // off means off
    expect(scheduler.syncs.last, isEmpty);
    expect(find.byKey(const Key('auto-on-nas1')), findsNothing);
  });

  testWidgets('three failures render the quiet badge on the tile', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await hub.upsert(_base, password: 'pw');
      await hub.setBackupKey(_base, 'dkey');
      await hub.upsert(
        _base.copyWith(autoBackup: true, autoFails: kAutoFailBadgeAfter),
      );
    });
    await pumpScreen(tester);
    expect(find.byKey(const Key('auto-fail-nas1')), findsOneWidget);
    expect(find.textContaining('failing (3×)'), findsOneWidget);
  });
}
