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

// Review 2026-12-12, findings F and H — the two places where the app could
// destroy the user's own data. F: `applyRestore` deleted WAL/SHM, overwrote the
// ledger, then `rm -rf`'d the attachment tree before writing anything new, so
// a container that opened cleanly but carried a garbage ledger snapshot left
// the device with neither a database nor a single receipt photo. H: nothing
// bounded an attachment's size, and a backup reads *every* original into
// memory at once, so one oversized file on the device meant an OOM during the
// very backup the user was running to protect themselves.
import 'dart:ffi';

import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

void main() {
  // SQLite resolves as `libsqlite3.so.0` in the CI image and not as the default
  // `libsqlite3.so`; every file that opens a database has to set this in its own
  // isolate. Pipeline 1154 job data-test: five files did not, and the whole tier
  // went red on the runner while the same suite was green on a box that happens
  // to ship both names — which is the kind of bug that only CI can catch, and
  // the reason the fix is the stanza and not an excuse.
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final usd = Currency.resolve('USD');
  final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 1, 2, 3]);
  late Directory root;
  late String dbPath;
  late AppDatabase db;
  late AttachmentStore store;

  Future<void> openLive() async {
    db = AppDatabase.openFile(dbPath);
    store = AttachmentStore(root);
  }

  Future<void> addRow(AppDatabase at, String merchant, int cents) async {
    final repo = LedgerRepository(at);
    final a = await repo.createAccount(name: 'Cash', currencyCode: 'USD');
    await repo.addTransaction(
      accountId: a,
      date: DateTime(2026, 11, 1),
      amount: Money(cents, usd),
      source: TransactionSource.manual,
      merchant: merchant,
    );
  }

  Future<List<String>> merchantsIn(AppDatabase at) async {
    final rows = await at.select(at.merchants).get();
    return rows.map((m) => m.name).toList()..sort();
  }

  Backup forged({required Uint8List databaseBytes}) => Backup(
    manifest: BackupManifest(
      appVersion: '1.0.0',
      schemaVersion: db.schemaVersion,
      createdAt: DateTime.utc(2026, 11, 3),
      attachmentCount: 0,
    ),
    databaseBytes: databaseBytes,
    attachments: const {},
  );

  setUp(() async {
    root = Directory.systemTemp.createTempSync('restore-safety');
    dbPath = '${root.path}/ledger.db';
    await openLive();
    await addRow(db, 'Live', 1234);
    store.saveOriginal(
      png,
      extension: 'png',
      source: TransactionSource.cameraScan,
    );
    await db.close();
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  group('a restore that cannot succeed destroys nothing (finding F)', () {
    test(
      'a ledger snapshot that is not a database is refused before damage',
      () async {
        final before = File(dbPath).readAsBytesSync();

        await expectLater(
          applyRestore(
            forged(databaseBytes: Uint8List.fromList(List.filled(4096, 0x41))),
            dbPath: dbPath,
            root: root,
          ),
          throwsA(isA<BackupFormatException>()),
        );

        // Byte-identical ledger, attachment still on disk, no staging residue.
        expect(File(dbPath).readAsBytesSync(), before);
        expect(store.listOriginals().values.single, png);
        expect(Directory('${root.path}/attachments.new').existsSync(), isFalse);
        expect(File('$dbPath.lzb-stage').existsSync(), isFalse);
        expect(
          Directory('${root.path}/restore-safety').existsSync(),
          isFalse,
          reason: 'nothing was at risk, so nothing needed backing up',
        );
      },
    );

    test('a valid SQLite file that is not a ledger is refused too', () async {
      final before = File(dbPath).readAsBytesSync();
      // An intact database with the wrong tables: integrity_check passes, so
      // only the schema probe catches it.
      final otherPath = '${root.path}/other.db';
      final foreign = sqlite3.open(otherPath);
      foreign.execute('CREATE TABLE not_a_ledger (x INTEGER)');
      foreign.dispose();

      await expectLater(
        applyRestore(
          forged(databaseBytes: File(otherPath).readAsBytesSync()),
          dbPath: dbPath,
          root: root,
        ),
        throwsA(isA<BackupFormatException>()),
      );
      expect(File(dbPath).readAsBytesSync(), before);
      expect(store.listOriginals(), hasLength(1));
    });

    test(
      'a good restore keeps the state it replaced as a safety copy',
      () async {
        await openLive();
        final bytes = await createBackup(
          db: db,
          attachments: store,
          passphrase: 'pw',
          appVersion: '1.0.0',
          kdfIterations: 1024,
          now: DateTime.utc(2026, 11, 3),
        );
        // Life goes on after the backup.
        await addRow(db, 'Post', 99);
        await db.close();
        store.saveOriginal(
          Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 9, 9]),
          extension: 'png',
          source: TransactionSource.screenshotImport,
        );

        final opened = await openBackup(
          bytes,
          passphrase: 'pw',
          currentSchemaVersion: db.schemaVersion,
        );
        final safety = await applyRestore(
          opened,
          dbPath: dbPath,
          root: root,
          now: DateTime.utc(2026, 11, 4),
        );

        expect(File(safety.databaseCopy).existsSync(), isTrue);
        expect(safety.attachmentsReplaced, isTrue);
        expect(
          Directory('${root.path}/restore-safety').listSync(),
          hasLength(1),
        );

        await openLive();
        try {
          // The device rolled back to the snapshot ("Live", not "Post")…
          expect(await merchantsIn(db), ['Live']);
          // …and the safety copy is the pre-restore state, which still had both.
          final copyPath = safety.databaseCopy;
          final probe = sqlite3.open(copyPath);
          try {
            final names =
                probe
                    .select('SELECT name FROM merchants')
                    .map((r) => r['name'] as String)
                    .toList()
                  ..sort();
            expect(names, containsAll(['Live', 'Post']));
          } finally {
            probe.dispose();
          }
        } finally {
          await db.close();
        }
      },
    );
  });

  group('attachments are bounded at the door (finding H)', () {
    test('an oversized original is refused with a typed error', () {
      final tooBig = Uint8List(AttachmentStore.maxOriginalBytes + 1);
      expect(
        () => AttachmentStore.checkAccepted(tooBig, 'png'),
        throwsA(isA<AttachmentTooLargeException>()),
      );
      expect(
        () => store.saveOriginal(
          tooBig,
          extension: 'png',
          source: TransactionSource.cameraScan,
        ),
        throwsA(isA<AttachmentTooLargeException>()),
      );
      // Nothing was written for the rejected file.
      expect(store.listOriginals(), hasLength(1));
    });

    test('a payload that contradicts its extension is refused', () {
      expect(
        () => AttachmentStore.checkAccepted(
          Uint8List.fromList([1, 2, 3, 4, 5, 6]),
          'png',
        ),
        throwsA(isA<AttachmentSignatureException>()),
      );
      expect(
        () => AttachmentStore.checkAccepted(
          Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2d]), // %PDF-
          'png',
        ),
        throwsA(isA<AttachmentSignatureException>()),
      );
      expect(
        () => AttachmentStore.checkAccepted(
          Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1]),
          'jpg',
        ),
        returnsNormally,
      );
      // An extension we do not recognise is left alone: the guard tightens the
      // known shapes rather than inventing a new rejection surface.
      expect(
        () => AttachmentStore.checkAccepted(
          Uint8List.fromList([7, 7, 7, 7]),
          'cbin',
        ),
        returnsNormally,
      );
    });
  });
}
