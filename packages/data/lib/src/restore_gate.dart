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
// in a WorkManager **isolate** — a separate Dart isolate that opens its own
// connection to the same SQLite file — while a restore replaces that file. An
// in-process flag cannot cover that, so the marker is a file in the app's own
// storage folder, which both sides can see and which survives the isolate that
// wrote it dying.
import 'dart:io';

/// A cross-isolate "a restore is running" marker.
///
/// The point is not mutual exclusion in the database sense — SQLite locks its
/// own pages. It is that a backup must not **read** the ledger folder while a
/// restore is between its steps, and must not upload a container assembled
/// from a state that existed for a few milliseconds. Reading a lock file is
/// enough for that, and unlike a socket or a named mutex it works on Android
/// across isolates without any new dependency.
///
/// A lock left behind by a killed process must never wedge restores forever,
/// so a marker older than [staleAfter] is taken over. The bound is generous
/// against a real restore (which is dominated by attachment writes on a phone's
/// storage) and short enough that a crash clears on its own within the same
/// day.
class RestoreGate {
  RestoreGate(this.root, {this.staleAfter = const Duration(minutes: 15)});

  /// The app's storage folder — the same directory the attachment tree and
  /// `restore-safety/` live in, because that is the directory both the UI and
  /// the backup isolate are given.
  final Directory root;

  /// How long before a marker is treated as damage from a dead process.
  final Duration staleAfter;

  static const fileName = 'restore-in-progress';

  File get _file => File('${root.path}/$fileName');

  /// Wall-clock marker of this acquisition. Written into the file so a takeover
  /// can tell a live restore from a corpse without trusting mtime (some
  /// Android storage backends refresh it on read).
  // A lock's age is a difference between two readings of the same wall clock
  // (this stamp, or the file's mtime) — see `_ageOf` for the other side.
  // clock-seam: allow — pinning one side of that difference invents an age.
  late final String _token =
      '${DateTime.now().millisecondsSinceEpoch} ${_instanceToken()}';

  /// Whether a restore is in progress right now, treating a stale marker as
  /// absent. Callers must not *create* anything through this getter: an
  /// observer that creates a lock it does not own would be a new bug.
  bool get isActive {
    final f = _file;
    if (!f.existsSync()) return false;
    return _ageOf(f) <= staleAfter;
  }

  /// The marker's raw contents, for logs and tests. Null when absent.
  String? peek() {
    try {
      return _file.readAsStringSync();
    } on FileSystemException {
      return null;
    }
  }

  /// Claims the gate. Returns true on success; false when a **live** restore
  /// already holds it. Never waits — a restore is interactive and a queue
  /// behind it would look like a hang.
  bool acquire() {
    final f = _file;
    // Bounded: three attempts cover the two races that exist (a release
    // landing between our check and our create, and a stale sweep), and a
    // fourth would mean the filesystem is fighting us, which is a refusal.
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        // exclusive: true is the atomic test-and-set; `createSync` throws
        // FileSystemException when the marker is already there.
        f.createSync(recursive: true, exclusive: true);
        f.writeAsStringSync(_token, flush: true);
        return true;
      } on FileSystemException {
        if (!f.existsSync()) continue; // raced with a release; retry
        if (_ageOf(f) > staleAfter) {
          // A marker from a process that is gone: sweep and retry.
          try {
            f.deleteSync();
          } on FileSystemException {
            return false;
          }
          continue;
        }
        return false;
      }
    }
    return false;
  }

  /// Releases the gate, and only if this instance still owns it: a marker that
  /// was taken over while we were running belongs to whoever took it.
  void release() {
    final f = _file;
    try {
      if (f.existsSync() && f.readAsStringSync() == _token) f.deleteSync();
    } on FileSystemException {
      // Nothing to do: an unreadable marker is already outside our ownership,
      // and it expires on its own.
    }
  }

  /// How old the marker looks. Every case that yields no usable timestamp
  /// falls back to the file's modification time — including a **zero-byte**
  /// marker, which is what a holder that has just won the exclusive create but
  /// not yet written its token leaves behind. Treating that as stale (the
  /// obvious first implementation, which defaulted to "older than the bound")
  /// lets a second restore sweep a marker out from under a live holder and put
  /// both of them in the same folder; treating it as unconditionally live lets
  /// a process killed inside that window deny every restore forever. mtime is
  /// the only fact either case has, so both use it.
  ///
  /// What no file-based bound can survive: a device clock that jumps forward
  /// by more than [staleAfter] while a restore runs (an NTP correction after a
  /// resume, say). The marker then looks old, a second restore is admitted, and
  /// both hold the folder. The first one's [release] will not delete the other's
  /// marker, so the damage is bounded to the overlap rather than permanent —
  /// and a lock that survived the clock would need a monotonic source shared
  /// across isolates, which Android does not offer a plain file. Stated rather
  /// than silently assumed.
  Duration _ageOf(File f) {
    // Both branches below measure elapsed time against a timestamp the seam
    // does not own: the marker's own stamp, or the file's mtime.
    try {
      final text = f.readAsStringSync();
      final ms = int.tryParse(text.split(' ').first);
      if (ms != null) {
        // clock-seam: allow — age against the marker's stamp, not a calendar.
        return DateTime.now().difference(
          DateTime.fromMillisecondsSinceEpoch(ms),
        );
      }
    } on FileSystemException {
      // Fall through to the modification time below.
    }
    try {
      // clock-seam: allow — same reason, against mtime this time.
      return DateTime.now().difference(f.statSync().modified);
    } on FileSystemException {
      return Duration
          .zero; // unstattable: treat as live, refuse rather than race
    }
  }
}

/// Distinguishes one holder from another in the takeover path, and is
/// deliberately neither a secret nor an identifier that leaves the device.
String _instanceToken() => Object().hashCode.toRadixString(16);
