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

/// One read of the destination file, reported honestly (#103).
///
/// [CloudConfigStore.load] answers "which destinations can the app use?".
/// This answers the other question — "what did the file actually contain?" —
/// which is the one a person standing at the Cloud backups screen is asking
/// when a destination they set up months ago is simply not there.
///
/// Deliberately carries **no sentence**: the wording is user-facing copy and
/// lives with the widget that renders it, so a copy change cannot silently
/// alter what the store claims about a file.
class CloudConfigRead {
  const CloudConfigRead({
    required this.destinations,
    this.unreadableCount = 0,
    this.unreadableLabels = const [],
    this.fileUnreadable = false,
  });

  /// The records that decoded, in file order — identical to [load].
  final List<CloudDestination> destinations;

  /// Records the file contained that could not be decoded. Not "records that
  /// were deleted": nothing here removes anything.
  final int unreadableCount;

  /// The `label` of a skipped record, when the record was a JSON object whose
  /// `label` was itself a usable non-empty String, normalised for one-line
  /// quoting by [_noticeLabel]. Filled **only when exactly
  /// one** record was skipped, and never with `url` or `user`: a person who
  /// pastes credentials into a URL is a case this feature's own validator
  /// handles (`checkWebdavUrl` rejects userinfo in the URL), and a passive
  /// banner is not where such a string gets echoed.
  final List<String> unreadableLabels;

  /// The file exists and failed as a whole — unreadable JSON, or a top-level
  /// value that is not a list. How many destinations those bytes held is
  /// unknowable, so [unreadableCount] stays 0 and no per-record sentence may
  /// be built from this flag. It exists so the UI can decline to say anything
  /// rather than invent a number: #103 covers records, and whole-file wording
  /// is separate copy the owner has not written.
  final bool fileUnreadable;

  /// The one case in which naming a skipped record is both safe and useful.
  String? get onlyUnreadableLabel =>
      unreadableCount == 1 && unreadableLabels.length == 1
      ? unreadableLabels.single
      : null;
}

/// A skipped record's `label` is free text from a file, and it is quoted inside
/// a sentence the person has to read in one glance. The entry form carries no
/// `maxLength` either, so the bound is applied here instead of trusted from the
/// UI: control characters (newline included) collapse to spaces, whitespace
/// runs collapse, and a name longer than [max] is cut with an ellipsis. A
/// destination name that needs more than that is a description, and this notice
/// is not where a description gets read.
///
/// Two things this bound deliberately does not pretend to be. It counts UTF-16
/// code units, not graphemes — `length` is what a cut needs, so a name of 80
/// units can display as slightly fewer characters. And U+2028/U+2029 collapse to
/// a space with everything else, so a destination named across two lines loses
/// its break here; preserving it would mean a multi-line banner for characters
/// the entry form cannot produce.
String? _noticeLabel(Object? raw, {int max = 80}) {
  if (raw is! String) return null;
  final oneLine = raw
      .replaceAll(RegExp(r'[\u0000-\u001f\u007f\u2028\u2029]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (oneLine.isEmpty) return null;
  if (oneLine.length <= max) return oneLine;
  var cut = max;
  // Never cut through a surrogate pair: half an emoji is not the name, and a
  // lone surrogate is text the platform may not render at all.
  if ((oneLine.codeUnitAt(cut) & 0xFC00) == 0xDC00) cut--;
  return '${oneLine.substring(0, cut)}\u2026';
}

/// JSON list in the app support dir (§3.1: "no local manifest" applies to
/// versions — destinations are app configuration, not backup state).
class CloudConfigStore {
  CloudConfigStore(this._file);

  final File _file;

  /// The destinations the app can act on. Left as the primitive for every
  /// existing caller (the hub, the scheduler, the tests); the screen that owes
  /// the user an explanation uses [read]. Unmodifiable on purpose: every
  /// mutation in the feature builds a copy first (`upsert`, `remove`, the
  /// scheduler), and `CloudHub` has said so in a comment since before it was
  /// true. Making it true is cheaper than correcting the comment again.
  List<CloudDestination> load() => List.unmodifiable(read().destinations);

  /// [load] plus what was skipped on the way. Still read-only: touches nothing
  /// but [_file]. The next *write* is where a skipped record's real jeopardy
  /// lies — [save] persists the decoded list, so it drops what could not be
  /// decoded. Characterised by `cloud_config_notice_test.dart` ("the next save
  /// erases the record") and filed as its own issue; a notice about a skip is
  /// honest either way, a silent rewrite is not, and fixing that is a change to
  /// the store's data model rather than to its wording.
  CloudConfigRead read() {
    if (!_file.existsSync()) return const CloudConfigRead(destinations: []);
    final List<Object?> raw;
    try {
      final decoded = jsonDecode(utf8.decode(_file.readAsBytesSync()));
      if (decoded is! List) {
        debugPrint('cloud config: not a list, loaded as empty');
        return const CloudConfigRead(destinations: [], fileUnreadable: true);
      }
      raw = decoded;
    } on FormatException {
      // The file as a whole is unreadable. Keeping the Manage screen alive is
      // right. Making this visible too (#100 option C) stays a no: the count is
      // unknowable, so any sentence about those bytes would be invented, and
      // whole-file wording is the owner's to write. What #103 approved, and
      // what [unreadableCount] feeds, is the per-record case below.
      debugPrint('cloud config: unreadable file, loaded as empty');
      return const CloudConfigRead(destinations: [], fileUnreadable: true);
    }
    // Fault isolation per entry (#100). `fromJson` throws `FormatException`
    // for a missing or wrong-typed required field, and that used to escape the
    // comprehension into the file-level handler above: one bad record deleted
    // every good destination from the screen, silently. A bad record now loses
    // only itself — and since #103 it also reports itself, so the screen can
    // say one quiet line instead of showing fewer destinations than the user
    // configured.
    final out = <CloudDestination>[];
    final labels = <String>[];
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
        // Read the label off the *raw* map: the field that broke `fromJson`
        // may be `url` or `user`, and `label` is still whatever the person
        // typed. The one-record gate belongs here, not in the widget — with
        // two skips, naming one and not the other is worse than naming none.
        final label = _noticeLabel(e['label']);
        if (label != null) labels.add(label);
        debugPrint('cloud config: dropped entry (${err.message})');
      }
    }
    if (dropped > 0) {
      debugPrint('cloud config: $dropped of ${raw.length} entries unreadable');
    }
    return CloudConfigRead(
      destinations: out,
      unreadableCount: dropped,
      unreadableLabels: dropped == 1 && labels.length == 1
          ? List.unmodifiable(labels)
          : const [],
    );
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
