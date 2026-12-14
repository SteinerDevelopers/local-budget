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

// Review 2026-12-12, restore ↔ auto-backup interlock. The nightly upload runs
// in a WorkManager isolate that opens its own connection to the ledger file;
// a restore replaced that file by writing over the path. These tests own the
// two properties that closes the window: the gate is visible across
// isolates-by-path, and the ledger is replaced by rename so no reader can
// observe half a database.
import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  const cheapKdf = 1024;
  final fixedNow = DateTime.utc(2026, 12, 1, 9);

  late Directory root;
  late AppDatabase db;

  setUp(() {
    root = Directory.systemTemp.createTempSync('lzb-interlock');
    db = AppDatabase.inMemory();
  });
  tearDown(() async {
    await db.close();
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  /// A ledger file with one merchant of [name] in it, closed and ready to be
  /// the live device state or the incoming container.
  Future<void> writeLedger(String path, String name) async {
    final d = AppDatabase.openFile(path);
    try {
      final r = LedgerRepository(d);
      final acc = await r.createAccount(name: 'Cash', currencyCode: 'USD');
      await r.addTransaction(
        accountId: acc,
        date: DateTime(2026, 11, 1),
        amount: Money.tryParse('1.00', Currency.resolve('USD'))!,
        source: TransactionSource.manual,
        merchant: name,
      );
    } finally {
      await d.close();
    }
  }

  Future<List<String>> merchantsOf(String path) async {
    final d = AppDatabase.openFile(path);
    try {
      final rows = await d.select(d.merchants).get();
      return rows.map((m) => m.name).toList()..sort();
    } finally {
      await d.close();
    }
  }

  /// Seals [path] into a container the app will accept, with no attachments
  /// (the backup's attachment set comes from `AttachmentStore(sourceRoot)`,
  /// which is a directory of its own).
  Future<Backup> seal(String path, Directory sourceRoot) async {
    final d = AppDatabase.openFile(path);
    try {
      final bytes = await createBackup(
        db: d,
        attachments: AttachmentStore(sourceRoot),
        passphrase: 'pw',
        appVersion: '1.2.3',
        kdfIterations: cheapKdf,
        now: fixedNow,
      );
      // Awaited, not returned: the finally below closes the database the
      // container was sealed from, and it must not do that mid-seal.
      return await openBackup(
        bytes,
        passphrase: 'pw',
        currentSchemaVersion: db.schemaVersion,
      );
    } finally {
      await d.close();
    }
  }

  group('RestoreGate', () {
    test('a claim is visible to another instance on the same folder', () {
      final holder = RestoreGate(root);
      expect(holder.isActive, isFalse, reason: 'nothing held yet');
      expect(holder.acquire(), isTrue);

      // The worker isolate builds its own instance from the same docs dir;
      // that is exactly the observation it makes before touching the database.
      expect(RestoreGate(root).isActive, isTrue);
      expect(RestoreGate(root).acquire(), isFalse);

      holder.release();
      expect(RestoreGate(root).isActive, isFalse);
      expect(
        File('${root.path}/${RestoreGate.fileName}').existsSync(),
        isFalse,
      );
    });

    test(
      'a marker from a dead process expires instead of wedging restores',
      () {
        final f = File('${root.path}/${RestoreGate.fileName}');
        final dead =
            DateTime.now()
                .subtract(const Duration(hours: 3))
                .millisecondsSinceEpoch
                .toString() +
            ' dead-process';
        f.writeAsStringSync(dead);

        final gate = RestoreGate(root);
        expect(gate.isActive, isFalse, reason: 'three hours is not a restore');
        expect(gate.acquire(), isTrue, reason: 'the stale marker is swept');
        gate.release();
      },
    );

    test('a marker whose token was never written ages from its mtime', () {
      // The window between winning the exclusive create and writing the
      // token: the file exists and says nothing. Reading that as "older than
      // the bound" lets a second restore sweep a live holder's marker out
      // from under it; reading it as "live" lets a process killed inside the
      // window deny every restore forever. mtime is the fact both cases
      // share, so both use it.
      final f = File('${root.path}/${RestoreGate.fileName}');
      f.createSync(recursive: true, exclusive: true);
      final gate = RestoreGate(root);
      expect(gate.isActive, isTrue, reason: 'a fresh marker is a restore');
      expect(gate.acquire(), isFalse, reason: 'so it is not swept');

      // Same empty marker, five hours old on disk: now it is a corpse.
      final old = DateTime.now().subtract(const Duration(hours: 5));
      Process.runSync('touch', ['-t', '202601010000.00', f.path]);
      expect(old.isBefore(DateTime.now()), isTrue); // sanity for the stamp
      expect(gate.acquire(), isTrue, reason: 'mtime says nobody is home');
      gate.release();
    });

    test('release never deletes a marker this instance does not own', () {
      final first = RestoreGate(root)..acquire();
      // Simulate the takeover: the file now carries somebody else's token.
      final f = File('${root.path}/${RestoreGate.fileName}');
      f.writeAsStringSync('${DateTime.now().millisecondsSinceEpoch} other');
      first.release();
      expect(f.existsSync(), isTrue, reason: 'not ours to delete');
      f.deleteSync();
    });
  });

  group('applyRestore interlock', () {
    test(
      'a second restore over the same folder is refused, not queued',
      () async {
        final dbPath = '${root.path}/localbudget.sqlite';
        await writeLedger(dbPath, 'Live');
        final srcRoot = Directory.systemTemp.createTempSync('lzb-src');
        final srcPath = '${srcRoot.path}/src.sqlite';
        await writeLedger(srcPath, 'Restored');
        final backup = await seal(srcPath, srcRoot);

        // applyRestore claims the gate synchronously, before its first await, so
        // starting a second restore here is a deterministic collision.
        final first = applyRestore(backup, dbPath: dbPath, root: root);
        final second = await applyRestore(
          backup,
          dbPath: dbPath,
          root: root,
        ).then<Object>((_) => 'completed', onError: (Object e) => e);

        expect(second, isA<RestoreInProgressException>());
        await first;
        expect(RestoreGate(root).isActive, isFalse, reason: 'released on exit');
        expect(await merchantsOf(dbPath), ['Restored']);
        srcRoot.deleteSync(recursive: true);
      },
    );

    test('the ledger is replaced by rename: the path is never overwritten '
        'in place', () async {
      final dbPath = '${root.path}/localbudget.sqlite';
      await writeLedger(dbPath, 'Live');
      final srcRoot = Directory.systemTemp.createTempSync('lzb-src');
      final srcPath = '${srcRoot.path}/src.sqlite';
      await writeLedger(srcPath, 'Restored');
      final backup = await seal(srcPath, srcRoot);

      // Dart exposes no inode number, so the swap is witnessed through a hard
      // link: a hard link follows the *inode*, not the path, so whatever the
      // link reads after the restore is what the original inode ended up
      // holding. `writeAsBytes` on the live path reuses that inode and the link
      // would read the restored ledger through it; a rename installs a new
      // inode and the link keeps the ledger that was there before — which is
      // precisely what a connection that is open across the swap keeps reading:
      // stale, but whole, never half a database. (A symlink would prove
      // nothing: it resolves the path again at open time.)
      // POSIX only, which is what every pipeline runner in this project is;
      // on a host without `ln` the exit-code expectation below fails loudly
      // rather than passing quietly.
      final witness = File('${dbPath}.witness');
      final linked = Process.runSync('ln', [dbPath, witness.path]);
      expect(linked.exitCode, 0, reason: linked.stderr.toString());
      await applyRestore(backup, dbPath: dbPath, root: root);

      expect(await merchantsOf(witness.path), [
        'Live',
      ], reason: 'the old inode was replaced, not overwritten in place');
      witness.deleteSync();
      expect(File('$dbPath.lzb-swap').existsSync(), isFalse);
      expect(File('$dbPath.lzb-stage').existsSync(), isFalse);
      expect(await merchantsOf(dbPath), ['Restored']);
      srcRoot.deleteSync(recursive: true);
    });

    test(
      'a refused restore leaves the live ledger exactly as it was',
      () async {
        final dbPath = '${root.path}/localbudget.sqlite';
        await writeLedger(dbPath, 'Live');
        final srcRoot = Directory.systemTemp.createTempSync('lzb-src');
        final srcPath = '${srcRoot.path}/src.sqlite';
        await writeLedger(srcPath, 'Restored');
        final backup = await seal(srcPath, srcRoot);

        final held = RestoreGate(root)..acquire();
        await expectLater(
          applyRestore(backup, dbPath: dbPath, root: root),
          throwsA(isA<RestoreInProgressException>()),
        );
        expect(await merchantsOf(dbPath), ['Live']);
        expect(File('$dbPath.lzb-stage').existsSync(), isFalse);
        held.release();
        srcRoot.deleteSync(recursive: true);
      },
    );
  });
}
