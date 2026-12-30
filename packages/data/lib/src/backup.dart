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

/// `.lzbak` container: manifest + consistent DB snapshot + every original,
/// PBKDF2-encrypted (E5 spec §3). Backup is free and never touches network.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:core/core.dart';
import 'package:data/src/attachment_store.dart';
import 'package:data/src/backup_crypto.dart';
import 'package:data/src/database.dart';
import 'package:data/src/integrity.dart';
import 'package:data/src/restore_gate.dart';
import 'package:sqlite3/sqlite3.dart';

/// Passphrase for the E6 §3 free→paid *transfer snapshot*: one pipeline, one
/// envelope, zero plaintext special-casing. It is obfuscation, not a secret
/// (compiled into both apps of the same family; the spec's threat model says
/// so out loud) — its job is format honesty, not confidentiality against a
/// rooted device.
const String transferPassphrase = 'localbudget-app-transfer-v1';

/// The four fields the spec promises in `manifest.json` — deliberately
/// minimal, all we need to explain and vet a restore before touching disk.
class BackupManifest {
  const BackupManifest({
    required this.appVersion,
    required this.schemaVersion,
    required this.createdAt,
    required this.attachmentCount,
  });

  final String appVersion;
  final int schemaVersion;
  final DateTime createdAt;
  final int attachmentCount;

  Map<String, Object> toJson() => {
    'appVersion': appVersion,
    'schemaVersion': schemaVersion,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'attachmentCount': attachmentCount,
  };

  static BackupManifest parse(String text) {
    Object? raw;
    try {
      raw = jsonDecode(text);
    } on FormatException {
      throw const BackupFormatException('manifest is not JSON');
    }
    if (raw is! Map) {
      throw const BackupFormatException('manifest is not an object');
    }
    final v = raw['appVersion'];
    final s = raw['schemaVersion'];
    final c = raw['createdAt'];
    final a = raw['attachmentCount'];
    if (v is! String || s is! int || c is! String || a is! int) {
      throw const BackupFormatException('manifest fields malformed');
    }
    final created = DateTime.tryParse(c);
    if (created == null) throw const BackupFormatException('bad createdAt');
    return BackupManifest(
      appVersion: v,
      schemaVersion: s,
      createdAt: created.toUtc(),
      attachmentCount: a,
    );
  }
}

/// A decrypted, tag-verified backup, ready to be shown to the user and then
/// applied: the `VACUUM INTO` snapshot plus attachments keyed exactly like
/// `transactions.imageRef` stores them (`attachments/<name>`).
class Backup {
  const Backup({
    required this.manifest,
    required this.databaseBytes,
    required this.attachments,
  });

  final BackupManifest manifest;
  final Uint8List databaseBytes;
  final Map<String, Uint8List> attachments;
}

/// A backup from a *newer* app cannot be opened by this build; the schema it
/// describes may carry columns we would silently drop on reopen.
/// A restore was asked for while another restore holds the interlock, or a
/// backup worker found one running. Typed so the caller can distinguish "not
/// now" from "this backup is broken" — the two need different words, and only
/// one of them is a fault.
class RestoreInProgressException implements Exception {
  const RestoreInProgressException();

  @override
  String toString() => 'RestoreInProgressException: a restore is in progress';
}

class BackupSchemaTooNewException implements Exception {
  const BackupSchemaTooNewException(this.fileSchema, this.buildSchema);
  final int fileSchema;
  final int buildSchema;
  @override
  String toString() =>
      'BackupSchemaTooNewException: backup schema v$fileSchema needs a '
      'newer app (this build is v$buildSchema)';
}

/// VisibleForTesting opt-out seam for the worker-isolate offload in
/// [createBackup]/[openBackup]. Widget tests drive these paths with a fake
/// clock that can never observe a real isolate completing (measured: flutter
/// test does not propagate declaration zones into test bodies either), so a
/// test file flips this flag once and keeps the crypto on the caller's
/// isolate — byte-for-byte the same seal/open functions, only the thread
/// changes. The isolate path is what ships, and it is tested unconditionally
/// by the data package (`test/backup_test.dart`) and the bench soak; no
/// production entry point ever touches this flag (each test file is its own
/// isolate, so the flag cannot leak across files).
bool backupSyncForTest = false;

/// Snapshots [db] with `VACUUM INTO` (atomic, consistent, WAL-free — safe
/// while the app keeps writing), packs it with [attachments] and a manifest,
/// and seals the zip under a PBKDF2/AES-256-GCM container.
///
/// The heavy half — zip encode + PBKDF2 + AES-GCM — runs on a worker
/// isolate. Release-mode ANR, 2026-11-18 soak bench: the production KDF
/// cost alone froze the UI isolate past the 5 s input-dispatch budget, and
/// the background cgroup's CPU share stretched the seal to ~30 s once the
/// user switched apps mid-copy. A user-facing computation longer than a
/// heartbeat may never run on the UI isolate (playbook device law). Only
/// the millisecond-scale `VACUUM INTO` snapshot stays here: it needs the
/// open database handle, which cannot cross isolates.
Future<Uint8List> createBackup({
  required AppDatabase db,
  required AttachmentStore attachments,
  required String passphrase,
  required String appVersion,
  int kdfIterations = backupDefaultKdfIterations,
  DateTime? now,
}) async {
  if (passphrase.isEmpty) {
    throw const BackupFormatException('backup needs a passphrase');
  }
  final snapDir = Directory.systemTemp.createTempSync('lzbak');
  final Uint8List dbBytes;
  try {
    // §7: a restore must never be missing recent commits — checkpoint WAL
    // before the snapshot (no-op on rollback-journal databases).
    await DbIntegrity.walCheckpoint(db);
    final target = '${snapDir.path}/ledger.db';
    await db.customStatement('VACUUM INTO ?', [target]);
    dbBytes = File(target).readAsBytesSync();
  } finally {
    snapDir.deleteSync(recursive: true);
  }

  final originals = attachments.listOriginals();
  final manifest = BackupManifest(
    appVersion: appVersion,
    schemaVersion: db.schemaVersion,
    createdAt: (now ?? AppClock.now()).toUtc(),
    attachmentCount: originals.length,
  );

  final job = _SealJob(
    // Insertion order is part of the format: manifest, ledger, attachments.
    files: {
      'manifest.json': Uint8List.fromList(
        utf8.encode(jsonEncode(manifest.toJson())),
      ),
      'ledger.db': dbBytes,
      ...originals,
    },
    passphrase: passphrase,
    iterations: kdfIterations,
    salt: backupRandomSalt(),
    nonce: backupRandomNonce(),
  );
  // The heavy half runs off the UI isolate (see the method doc); salt and
  // nonce are drawn here so the CSPRNG stays seeded by the platform.
  if (backupSyncForTest) return _sealBackup(job);
  return Isolate.run(() => _sealBackup(job));
}

class _SealJob {
  const _SealJob({
    required this.files,
    required this.passphrase,
    required this.iterations,
    required this.salt,
    required this.nonce,
  });
  final Map<String, Uint8List> files;
  final String passphrase;
  final int iterations;
  final Uint8List salt;
  final Uint8List nonce;
}

Uint8List _sealBackup(_SealJob job) {
  final zip = Archive();
  job.files.forEach(
    (name, data) => zip.addFile(ArchiveFile(name, data.length, data)),
  );
  final zipBytes = Uint8List.fromList(ZipEncoder().encode(zip));

  final header = backupBuildHeader(
    salt: job.salt,
    iterations: job.iterations,
    nonce: job.nonce,
  );
  final key = backupDeriveKey(
    passphrase: job.passphrase,
    salt: Uint8List.sublistView(header, 6, 22),
    iterations: job.iterations,
  );
  final body = backupSeal(
    plaintext: zipBytes,
    key: key,
    nonce: Uint8List.sublistView(header, 26, 38),
    aad: header,
  );
  final container = Uint8List(header.length + body.length);
  container.setRange(0, header.length, header);
  container.setRange(header.length, container.length, body);
  return container;
}

/// Verifies magic → header sanity → derives → GCM tag → zip → manifest.
/// [currentSchemaVersion] is the caller's `AppDatabase.schemaVersion`; a
/// newer file is refused with [BackupSchemaTooNewException]. The PBKDF2
/// derive + GCM open run off the UI isolate like [createBackup] (same ANR
/// law); the refusal exceptions are plain data and cross the isolate
/// boundary unchanged.
Future<Backup> openBackup(
  Uint8List bytes, {
  required String passphrase,
  required int currentSchemaVersion,
}) {
  if (backupSyncForTest) {
    return Future.value(
      _openBackupSync(bytes, passphrase, currentSchemaVersion),
    );
  }
  return Isolate.run(
    () => _openBackupSync(bytes, passphrase, currentSchemaVersion),
  );
}

Backup _openBackupSync(
  Uint8List bytes,
  String passphrase,
  int currentSchemaVersion,
) {
  final header = backupParseHeader(bytes);
  final key = backupDeriveKey(
    passphrase: passphrase,
    salt: header.salt,
    iterations: header.iterations,
  );
  final zipBytes = backupOpen(
    sealed: Uint8List.sublistView(bytes, backupHeaderBytes),
    key: key,
    nonce: header.nonce,
    aad: Uint8List.sublistView(bytes, 0, backupHeaderBytes),
  );

  Archive archive;
  try {
    archive = ZipDecoder().decodeBytes(zipBytes);
  } catch (_) {
    throw const BackupFormatException('sealed payload is not a zip');
  }

  BackupManifest? manifest;
  Uint8List? dbBytes;
  final attachments = <String, Uint8List>{};
  for (final file in archive.files) {
    if (!file.isFile) continue;
    final data = file.content;
    if (file.name == 'manifest.json') {
      manifest = BackupManifest.parse(utf8.decode(data));
    } else if (file.name == 'ledger.db') {
      dbBytes = data;
    } else if (AttachmentStore.isSafeRel(file.name)) {
      // Restore input is hostile-by-default: only `attachments/<file>` lands.
      attachments[file.name] = data;
    }
  }
  if (manifest == null || dbBytes == null) {
    throw const BackupFormatException('manifest or ledger.db missing');
  }
  if (manifest.schemaVersion > currentSchemaVersion) {
    throw BackupSchemaTooNewException(
      manifest.schemaVersion,
      currentSchemaVersion,
    );
  }
  if (manifest.attachmentCount != attachments.length) {
    throw const BackupFormatException('attachment count mismatch');
  }
  return Backup(
    manifest: manifest,
    databaseBytes: dbBytes,
    attachments: attachments,
  );
}

/// Where the replaced state went, so the caller can say so truthfully instead
/// of implying the previous ledger simply vanished.
final class RestoreSafety {
  const RestoreSafety({
    required this.databaseCopy,
    this.attachmentsReplaced = false,
  });

  /// Path of the copy of the ledger that was live before this restore.
  final String databaseCopy;

  /// True when the previous attachment tree was replaced (its leftovers are
  /// removed on success; the incoming set is the whole truth by spec §3).
  final bool attachmentsReplaced;
}

/// Replaces the live device state wholesale (spec §3: a coherent rollback —
/// files created after the backup go too, by design). The caller **must**
/// close its `AppDatabase` first and cold-restart the UI stack afterwards;
/// this is the only destructive path in the app and the UI asks once,
/// explicitly, naming both casualties before calling it.
///
/// The replacement is staged, and nothing is destroyed before the incoming
/// bytes have proved themselves (review 2026-12-12, finding F). The old
/// sequence was `delete WAL/SHM` → `overwrite ledger` → `rm -rf attachments` →
/// `write attachments`: a container that opens (every member passed GCM) but
/// whose ledger snapshot is garbage cost the user their database *and* every
/// receipt photo, with no way back. Now the incoming database is written to a
/// staging file and checked (`integrity_check`, plus that it is recognisably a
/// ledger), the live ledger is copied into `restore-safety/` first, and the
/// attachments are written into a sibling directory that is swapped in by
/// rename. Anything failing before the swap leaves the device exactly as it
/// was; a failure afterwards rolls the ledger copy back.
Future<RestoreSafety> applyRestore(
  Backup backup, {
  required String dbPath,
  required Directory root,
  DateTime? now,
}) async {
  // Interlock (review 2026-12-12). The nightly upload is a WorkManager
  // isolate with its own connection to this file, so a restore in progress is
  // a fact the other side has to be able to see. The marker is held for the
  // whole operation and released on every exit path, including a throw.
  final gate = RestoreGate(root);
  if (!gate.acquire()) {
    throw const RestoreInProgressException();
  }
  try {
    return await _applyRestoreStaged(
      backup,
      dbPath: dbPath,
      root: root,
      now: now,
    );
  } finally {
    gate.release();
  }
}

Future<RestoreSafety> _applyRestoreStaged(
  Backup backup, {
  required String dbPath,
  required Directory root,
  DateTime? now,
}) async {
  // The seam read from main survives the extraction: the stamp on a safety
  // copy is a calendar value, and `AppClock.now()` is `DateTime.now()` whenever
  // nothing pins it.
  final stamp = _safetyStamp(now ?? AppClock.now());

  // 1. Stage and validate the incoming ledger while nothing is at risk.
  final stage = File('$dbPath.lzb-stage');
  try {
    await stage.writeAsBytes(backup.databaseBytes, flush: true);
    _assertUsableLedger(stage.path);
  } catch (_) {
    if (stage.existsSync()) stage.deleteSync();
    rethrow;
  }

  // 2. Safety copy of what is live right now (the three newest are kept).
  final safetyDir = Directory('${root.path}/restore-safety')
    ..createSync(recursive: true);
  final dbCopy = '${safetyDir.path}/ledger-$stamp.db';
  final live = File(dbPath);
  if (live.existsSync()) live.copySync(dbCopy);

  // Journal before any swap: a crash between the attachment swap and the
  // ledger rename would otherwise leave new attachments beside the old
  // ledger with nothing to say so. recoverInterruptedRestore() reads it
  // at boot and rolls the attachments back when the ledger never landed.
  _writeRestoreJournal(root, dbPath: dbPath, stamp: stamp, dbSwapped: false);

  // 3. Write the incoming attachments beside the live tree, then swap.
  const dirName = AttachmentStore.dirName;
  final dir = Directory('${root.path}/$dirName');
  final incoming = Directory('${root.path}/$dirName.new');
  if (incoming.existsSync()) incoming.deleteSync(recursive: true);
  incoming.createSync(recursive: true);
  try {
    for (final entry in backup.attachments.entries) {
      // Names were vetted at open; re-assert before touching the filesystem.
      if (!AttachmentStore.isSafeRel(entry.key)) {
        throw ArgumentError.value(entry.key, 'attachments', 'not a path');
      }
      final rel = entry.key.startsWith('$dirName/')
          ? entry.key.substring(dirName.length + 1)
          : entry.key;
      final out = File('${incoming.path}/$rel');
      out.parent.createSync(recursive: true);
      await out.writeAsBytes(entry.value, flush: true);
    }
  } catch (_) {
    if (incoming.existsSync()) incoming.deleteSync(recursive: true);
    _writeBackSafety(dbPath, dbCopy);
    rethrow;
  }

  Directory? displaced;
  try {
    if (dir.existsSync()) {
      final old = Directory('${root.path}/$dirName.old-$stamp');
      dir.renameSync(old.path);
      displaced = old;
    }
    incoming.renameSync(dir.path);
  } catch (_) {
    if (incoming.existsSync()) incoming.deleteSync(recursive: true);
    if (displaced != null && !dir.existsSync()) {
      displaced.renameSync(dir.path);
    }
    _writeBackSafety(dbPath, dbCopy);
    rethrow;
  }

  // 4. Success: retire the staging file, replace the ledger, prune.
  if (stage.existsSync()) stage.deleteSync();
  for (final side in ['$dbPath-wal', '$dbPath-shm']) {
    final f = File(side);
    if (f.existsSync()) f.deleteSync();
  }
  // The ledger goes in by rename, not by overwriting the path in place.
  // `writeAsBytes` on the live path streams over a file another isolate may
  // hold open — including the upload worker that started a moment before this
  // restore cancelled its work — and a `VACUUM INTO` reading half-written
  // bytes produces a container that fails `integrity_check` at restore time,
  // which is the exact damage finding F was about. A rename inside the same
  // directory is atomic on the filesystem: a connection opened earlier keeps
  // reading the ledger it opened (stale, but whole), and every open after it
  // sees the restored one.
  final swap = File('$dbPath.lzb-swap');
  await swap.writeAsBytes(backup.databaseBytes, flush: true);
  try {
    swap.renameSync(dbPath);
  } on FileSystemException {
    // Roll the attachments back too: leaving the new tree beside the old
    // ledger is exactly the mixed-generation state the journal exists to
    // prevent. The safety copy still holds the pre-restore ledger.
    if (swap.existsSync()) swap.deleteSync();
    _rollBackAttachments(root, stamp: stamp);
    _deleteRestoreJournal(root);
    rethrow;
  }
  _writeRestoreJournal(root, dbPath: dbPath, stamp: stamp, dbSwapped: true);
  var replaced = false;
  if (displaced != null) {
    replaced = true;
    try {
      displaced.deleteSync(recursive: true);
    } catch (_) {
      // A leftover `attachments.old-*` costs disk and nothing else; the next
      // restore's prune sweeps it.
    }
  }
  _pruneSafety(safetyDir);
  _deleteRestoreJournal(root);
  return RestoreSafety(databaseCopy: dbCopy, attachmentsReplaced: replaced);
}

/// The ledger this app can open: a SQLite file that passes `integrity_check`
/// and carries the table the engine reads. Cheap to run on every restore, and
/// the difference between "restore failed, your data is unchanged" and
/// "restore failed, there is nothing left".
void _assertUsableLedger(String path) {
  final db = sqlite3.open(path);
  try {
    final check = db.select('PRAGMA integrity_check');
    final verdict = check.isEmpty ? 'no answer' : check.first[0] as String;
    if (verdict != 'ok') {
      throw BackupFormatException(
        'restore ledger failed integrity_check: $verdict',
      );
    }
    final tables = db.select(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'transactions'",
    );
    if (tables.isEmpty) {
      throw const BackupFormatException(
        'restore ledger has no transactions table — not a ledger snapshot',
      );
    }
  } on BackupFormatException {
    rethrow;
  } catch (e) {
    throw BackupFormatException('restore ledger is not a SQLite database: $e');
  } finally {
    db.dispose();
  }
}

/// Restore journal: written before any swap, deleted only when the restore
/// completes. A crash between the attachment swap and the ledger rename
/// leaves the journal behind; [recoverInterruptedRestore] rolls the
/// attachments back at boot so the store is never left mixed-generation.
File _journalFile(Directory root) =>
    File('${root.path}/restore-journal.json');

void _writeRestoreJournal(
  Directory root, {
  required String dbPath,
  required String stamp,
  required bool dbSwapped,
}) {
  _journalFile(root).writeAsStringSync(
    '{"dbPath":${_jsonString(dbPath)},"stamp":${_jsonString(stamp)},'
    '"dbSwapped":${dbSwapped ? 'true' : 'false'}}',
  );
}

void _deleteRestoreJournal(Directory root) {
  final f = _journalFile(root);
  if (f.existsSync()) f.deleteSync();
}

String _jsonString(String s) => '"${s.replaceAll('"', r'\"')}"';

/// Rolls the attachment tree back to its pre-restore state: the displaced
/// tree (renamed away before the swap) goes back into place, any
/// half-written incoming tree is removed. Used both when the ledger rename
/// fails and at boot after an interrupted restore.
void _rollBackAttachments(Directory root, {required String stamp}) {
  const dirName = AttachmentStore.dirName;
  final dir = Directory('${root.path}/$dirName');
  final displaced = Directory('${root.path}/$dirName.old-$stamp');
  final incoming = Directory('${root.path}/$dirName.new');
  if (incoming.existsSync()) incoming.deleteSync(recursive: true);
  if (displaced.existsSync()) {
    if (dir.existsSync()) {
      // The new tree is live; park it, restore the old one, drop the new.
      final parked = Directory('${root.path}/$dirName.rollback-$stamp');
      if (parked.existsSync()) parked.deleteSync(recursive: true);
      dir.renameSync(parked.path);
      displaced.renameSync(dir.path);
      parked.deleteSync(recursive: true);
    } else {
      displaced.renameSync(dir.path);
    }
  }
}

/// Boot-time recovery for a restore interrupted mid-swap. When the journal
/// shows the ledger rename never landed, the attachments are rolled back
/// and any temp files cleared; when it did land, both swaps are complete
/// and only the journal needs removing. Never throws: a wedged recovery
/// must not wedge the boot.
void recoverInterruptedRestore({
  required Directory root,
  required String dbPath,
}) {
  try {
    final journal = _journalFile(root);
    if (!journal.existsSync()) return;
    final parsed = _parseRestoreJournal(journal.readAsStringSync());
    if (parsed == null) {
      journal.deleteSync();
      return;
    }
    if (!parsed.dbSwapped) {
      _rollBackAttachments(root, stamp: parsed.stamp);
    }
    for (final side in [
      '$dbPath.lzb-stage',
      '$dbPath.lzb-swap',
      '$dbPath-wal',
      '$dbPath-shm',
    ]) {
      final f = File(side);
      if (f.existsSync()) f.deleteSync();
    }
    journal.deleteSync();
  } catch (_) {
    // Boot must not fail on recovery; the safety copy still holds the
    // pre-restore ledger for a manual restore.
  }
}

class _RestoreJournal {
  const _RestoreJournal({required this.stamp, required this.dbSwapped});
  final String stamp;
  final bool dbSwapped;
}

_RestoreJournal? _parseRestoreJournal(String raw) {
  try {
    final start = raw.indexOf('"stamp"');
    if (start < 0) return null;
    final stampStart = raw.indexOf('"', start + 8);
    final stampEnd = raw.indexOf('"', stampStart + 1);
    if (stampStart < 0 || stampEnd < 0) return null;
    final stamp = raw.substring(stampStart + 1, stampEnd);
    final dbSwapped = raw.contains('"dbSwapped":true');
    return _RestoreJournal(stamp: stamp, dbSwapped: dbSwapped);
  } catch (_) {
    return null;
  }
}

void _writeBackSafety(String dbPath, String dbCopy) {
  for (final side in ['$dbPath-wal', '$dbPath-shm']) {
    final f = File(side);
    if (f.existsSync()) f.deleteSync();
  }
  if (File(dbCopy).existsSync()) File(dbCopy).copySync(dbPath);
}

String _safetyStamp(DateTime at) {
  final t = at.toUtc();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${t.year}${two(t.month)}${two(t.day)}'
      '-${two(t.hour)}${two(t.minute)}${two(t.second)}';
}

/// Keeps the three newest safety copies; older states are the user's own
/// `.lzbak` files, not this directory's job.
void _pruneSafety(Directory dir) {
  final copies =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.contains('/ledger-'))
          .toList()
        ..sort((a, b) => b.path.compareTo(a.path));
  for (final f in copies.skip(3)) {
    try {
      f.deleteSync();
    } catch (_) {}
  }
}
