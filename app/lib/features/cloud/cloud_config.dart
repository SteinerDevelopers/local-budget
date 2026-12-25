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

// E7b §3.1 — destination records. Everything here is non-secret (label,
// endpoint, user); the password goes through CloudSecretStore, so this
// JSON may sit in the app's support dir without leaking anything usable.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;

class CloudDestination {
  const CloudDestination({
    required this.id,
    required this.label,
    required this.url,
    required this.user,
    required this.folder,
    this.autoBackup = false,
    this.autoFails = 0,
  });

  final String id;
  final String label;
  final String url;
  final String user;

  /// Remote folder holding this destination's .lzbak objects (§3.2).
  final String folder;

  /// §3.3 — "Back up automatically" toggle (the enrolled backup key is a
  /// precondition; scheduling happens in auto_backup.dart).
  final bool autoBackup;

  /// Consecutive auto-backup failures; the quiet badge lights at 3 (§3.3).
  final int autoFails;

  CloudDestination copyWith({
    String? label,
    String? url,
    String? user,
    String? folder,
    bool? autoBackup,
    int? autoFails,
  }) => CloudDestination(
    id: id,
    label: label ?? this.label,
    url: url ?? this.url,
    user: user ?? this.user,
    folder: folder ?? this.folder,
    autoBackup: autoBackup ?? this.autoBackup,
    autoFails: autoFails ?? this.autoFails,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'url': url,
    'user': user,
    'folder': folder,
    'autoBackup': autoBackup,
    'autoFails': autoFails,
  };

  static CloudDestination fromJson(Map<String, Object?> j) {
    String s(String k) {
      final v = j[k];
      if (v is! String) throw FormatException('cloud destination: $k');
      return v;
    }

    return CloudDestination(
      id: s('id'),
      label: s('label'),
      url: s('url'),
      user: s('user'),
      folder: j['folder'] is String ? j['folder']! as String : 'localbudget',
      autoBackup: j['autoBackup'] == true,
      autoFails: j['autoFails'] is int ? j['autoFails']! as int : 0,
    );
  }
}

/// JSON list in the app support dir (§3.1: "no local manifest" applies to
/// versions — destinations are app configuration, not backup state).
class CloudConfigStore {
  CloudConfigStore(this._file);

  final File _file;

  List<CloudDestination> load() {
    if (!_file.existsSync()) return const [];
    final List<Object?> raw;
    try {
      final decoded = jsonDecode(utf8.decode(_file.readAsBytesSync()));
      if (decoded is! List) {
        debugPrint('cloud config: not a list, loaded as empty');
        return const [];
      }
      raw = decoded;
    } on FormatException {
      // The file as a whole is unreadable. Keeping the Manage screen alive is
      // right; making that state *visible* instead of silent is option C in
      // #100, which is the owner's call because it is user-facing wording.
      debugPrint('cloud config: unreadable file, loaded as empty');
      return const [];
    }
    // Fault isolation per entry (#100). `fromJson` throws `FormatException`
    // for a missing or wrong-typed required field, and that used to escape the
    // comprehension into the file-level handler above: one bad record deleted
    // every good destination from the screen, silently. A bad record now loses
    // only itself, and the count goes to the debug log — not to the UI, for
    // the same reason as above.
    final out = <CloudDestination>[];
    var dropped = 0;
    for (final e in raw) {
      if (e is! Map<String, Object?>) {
        dropped++;
        continue;
      }
      try {
        out.add(CloudDestination.fromJson(e));
      } on FormatException catch (err) {
        dropped++;
        debugPrint('cloud config: dropped entry (${err.message})');
      }
    }
    if (dropped > 0) {
      debugPrint('cloud config: $dropped of ${raw.length} entries unreadable');
    }
    return out;
  }

  Future<void> save(List<CloudDestination> destinations) async {
    await _file.parent.create(recursive: true);
    const enc = JsonEncoder.withIndent('  ');
    final text = enc.convert([for (final d in destinations) d.toJson()]);
    // Write-and-rename, never write-in-place (#100). `writeAsString` on the
    // target opens in truncate mode, so between open and close the file is
    // 0 bytes and any reader — this same process on the next screen, or a
    // crash — sees "no destinations" with no error anywhere. A rename inside
    // the same directory is atomic within the filesystem: a reader observes
    // the old bytes or the new ones, never the hole. `flush: true` completes
    // the write before the rename is issued — it is not an fsync — so a killed
    // process loses the rename rather than producing a half-written target.
    //
    // Honest limit: the directory entry itself is not fsynced — dart:io has
    // no way to do it — so on some filesystems a power loss can still lose the
    // rename. That is a smaller failure than the hole it replaces: nothing
    // observable can now be a 0-byte destination list.
    //
    // Second limit, recorded rather than fixed: the temp name is fixed, so two
    // writers into the same file (the Manage screen and an auto-backup tick)
    // can interleave on it and one loses its rename with a
    // `FileSystemException`. This store has no lock, and a lock is a larger
    // change than the hole being closed here. The losing write fails at its
    // caller rather than writing a mixture, which is the property that matters
    // while #100 option C decides what the user is told.
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(text, flush: true);
    await tmp.rename(_file.path);
  }
}
