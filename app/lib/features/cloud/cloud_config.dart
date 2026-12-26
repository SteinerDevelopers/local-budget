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
    this.unreadableCopyKept = false,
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

  /// These exact unreadable bytes have a preserved copy beside the file
  /// (`save` → [_preserveUnreadable], #108 D2), so a sentence may say a copy was
  /// kept. Verified by the state rather than remembered from a write: the copy is
  /// named by a discriminator over the bytes, and the name is then read, so this
  /// is true only when a **regular file** carrying **this** content exists — an
  /// older copy of some other unreadable state, a copy whose bytes were later
  /// edited, a directory or symlink on the name, and a file the OS will not let
  /// us read at all all report false.
  ///
  /// The invariant callers may rely on: it is never true while [fileUnreadable]
  /// is false. Copies left on disk after the file itself was repaired are not
  /// this file's business, and naming them would attach a past incident to a
  /// present that no longer has one.
  final bool unreadableCopyKept;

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

/// [CloudDestination.fromJson] without the exception: here "does not decode" is
/// an answer, not an error (#105).
CloudDestination? _tryDecode(Map<String, Object?> j) {
  try {
    return CloudDestination.fromJson(j);
  } on FormatException {
    return null;
  }
}

/// The three answers a destination file can give before any record is decoded.
///
/// Private, and deliberately *not* a [CloudConfigRead]: [CloudConfigStore.save]
/// needs the file's shape plus its undecoded elements, and a read report is the
/// wrong shape for that — a decoded list is exactly what cannot hold an opaque
/// record, which is the reason a rewrite dropped those records in the first
/// place (#105).
enum _FileShape {
  /// No file at all: nothing to carry, and not a corruption story.
  missing,

  /// The file exists and failed **as a whole** — unreadable JSON, or a top-level
  /// value that is not a list. Its bytes cannot be split into elements, so
  /// nothing can be carried from them; this is the case #105 leaves open, and
  /// #108 D2 preserves a copy of it rather than fixing the write
  /// ([CloudConfigStore.save] → [_preserveUnreadable]).
  unreadable,

  /// Parsed as a JSON list; [RawFile.entries] holds every element undecoded.
  ok,
}

class _RawFile {
  const _RawFile(this.shape, [this.entries = const []]);

  final _FileShape shape;
  final List<Object?> entries;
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

  /// Read the file once and answer with its shape plus, when it parsed, every
  /// element undecoded.
  ///
  /// Split out of [read] so that [save] can carry what [read] must skip, with
  /// both working from the same parse. Two readers of one file format is how a
  /// fix starts disagreeing with the thing it was meant to fix.
  _RawFile _readRaw() {
    try {
      if (!_file.existsSync()) return const _RawFile(_FileShape.missing);
      final decoded = jsonDecode(utf8.decode(_file.readAsBytesSync()));
      if (decoded is! List) {
        debugPrint('cloud config: not a list, loaded as empty');
        return const _RawFile(_FileShape.unreadable);
      }
      return _RawFile(_FileShape.ok, decoded);
    } on FormatException {
      // The file as a whole is unreadable. Keeping the Manage screen alive is
      // right. Making this visible too (#100 option C) stays a no: the count is
      // unknowable, so any sentence about those bytes would be invented, and
      // whole-file wording is the owner's to write. What #103 approved, and
      // what [unreadableCount] feeds, is the per-record case below.
      debugPrint('cloud config: unreadable file, loaded as empty');
      return const _RawFile(_FileShape.unreadable);
    } on FileSystemException catch (err) {
      // The OS will not let us read the file at all. That is the same claim as
      // the whole-file case — the bytes cannot be split into elements — so it
      // answers the same shape instead of escaping into the screen's
      // initializer, where it crashed the widget that owed the user an
      // explanation. [read] reports it as `fileUnreadable` (and
      // [_unreadableCopyKept] re-reads and answers false, since unreadable
      // bytes have no verifiable copy); [save] reaches the same shape through
      // [_readRawForSave] and preserves nothing, as before.
      debugPrint('cloud config: unreadable file, OS read failed ($err)');
      return const _RawFile(_FileShape.unreadable);
    }
  }

  /// [load] plus what was skipped on the way. Still read-only: touches nothing
  /// but [_file].
  ///
  /// A skip reported here used to be a death sentence: [save] persisted only the
  /// decoded records, so the next rewrite deleted whatever this read had just
  /// said it could not parse. #105 closed that — [save] carries the elements no
  /// incoming list can speak for — which makes this report a statement about the
  /// file's future as well as its present. The whole-file case below is the
  /// exception, and [save] records why it stays open.
  CloudConfigRead read() {
    final file = _readRaw();
    if (file.shape != _FileShape.ok) {
      // Missing → quiet and not a corruption; unreadable → the flag, no count,
      // plus whether these exact bytes have a copy beside them (#108 C).
      final unreadable = file.shape == _FileShape.unreadable;
      return CloudConfigRead(
        destinations: const [],
        fileUnreadable: unreadable,
        unreadableCopyKept: unreadable && _unreadableCopyKept(),
      );
    }
    final raw = file.entries;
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

  /// `_readRaw` for [save]: an OS-level read failure becomes "nothing to carry",
  /// never an exception.
  ///
  /// Kept as a separate wrapper even though [_readRaw] now maps an OS-level
  /// read failure to [_FileShape.unreadable] itself: the save consequence is
  /// the other way round. [save] did not read this file at all before #105,
  /// so letting a read error escape would quietly turn a save-time
  /// `FileSystemException` into a new way for the user's Add/Save to fail —
  /// an accidental, ungated copy of option D. Carrying nothing keeps the
  /// outcome that file already had: before #105 a save never looked at the
  /// file, so it wrote over states it could not read either. A path that
  /// cannot be renamed onto (a directory sitting where the config belongs)
  /// fails at `rename` here and failed the same way before this change — the
  /// fix adds no new failure and repairs no old one.
  _RawFile _readRawForSave() {
    try {
      return _readRaw();
    } on FileSystemException catch (err) {
      debugPrint(
        'cloud config: save could not inspect the file ($err); '
        'writing without a carry',
      );
      return const _RawFile(_FileShape.unreadable);
    }
  }

  /// D2 on #108: keep the bytes [save] is about to replace when the file failed
  /// **as a whole**, so that a blind write is at least an evidence-preserving
  /// one.
  ///
  /// The rule: if the file could not be split into elements, copy its current
  /// bytes to `<path>.unreadable-<discriminator>` before the new bytes land. One
  /// copy per distinct content, never a delete, and nothing else about [save]
  /// moves — the file is still replaced, [read] still reports the same
  /// `fileUnreadable` while it lasts, and no sentence is shown. That is why this
  /// half needed no owner copy ruling while the *saying* half does: it turns an
  /// impossible recovery into a possible one and buys no visibility whatsoever.
  ///
  /// Content-addressed rather than timestamped, deliberately. A timestamp needs
  /// a wall-clock read — a `clock-seam: allow` inside a ±2-line window the
  /// formatter can eat, spent on a filename — and two corrupt states saved in
  /// the same second would share a name, at which point the "already there, skip
  /// it" guard would silently drop the snapshot that mattered. Content addresses
  /// both: two different unreadable files get two names, the same unreadable file
  /// saved against twice gets one.
  ///
  /// A failure here is logged and swallowed, and **only** a failure here is
  /// swallowed. The caller keeps its own write path untouched, so a full disk
  /// still fails the save exactly as it failed before this method existed,
  /// instead of hiding behind a best-effort copy. The catch is `Object`, not a
  /// list of filesystem types, because the promise this method makes is
  /// unconditional — no save may fail that used to succeed — and a type list is
  /// only as wide as the enumeration someone thought of. Same reasoning as
  /// `auto_backup.dart:99`, where one destination's failure is caught as
  /// `Object` so it cannot take the whole tick with it.
  void _preserveUnreadable() {
    final List<int> bytes;
    try {
      // Re-read rather than reuse a parse: there is no parse. A file the OS
      // refuses to read reaches here too (the `FileSystemException` arm of
      // [_readRawForSave]) and fails again below, which is the honest outcome —
      // nothing was readable, so nothing can be preserved, and the save proceeds
      // exactly as it did before #105 gave it a read.
      bytes = _file.readAsBytesSync();
    } on Object catch (err) {
      debugPrint(
        'cloud config: unreadable bytes not preserved, read failed ($err)',
      );
      return;
    }
    final sibling = _siblingFor(bytes);
    try {
      // "Already kept, don't write a second copy." Recorded limit: this trusts
      // the *name*, so something that is not a file (a directory someone made)
      // reads as kept. Reaching it means creating a path whose suffix is the
      // hash of bytes that do not exist yet; the read side does not trust the
      // name, so the worst that can come of it is a lost snapshot and a banner
      // that says nothing about a copy, never a promise of one.
      if (sibling.existsSync()) return; // these exact bytes are already kept
      sibling.writeAsBytesSync(bytes, flush: true);
      debugPrint('cloud config: unreadable bytes preserved at ${sibling.path}');
    } on Object catch (err) {
      debugPrint(
        'cloud config: unreadable bytes NOT preserved (${sibling.path}: $err)',
      );
    }
  }

  /// The name a preserved copy of [bytes] takes: the config path, plus a
  /// discriminator over its content. **One definition on purpose** — the write
  /// that keeps a copy and the read that reports one have to agree, and two
  /// spellings of the same name is how a real copy gets reported as missing.
  File _siblingFor(List<int> bytes) =>
      File('${_file.path}.unreadable-${_discriminator(bytes)}');

  /// Whether the unreadable bytes on disk right now have a preserved copy: a
  /// **regular file** at the sibling name whose bytes are identical to the ones
  /// in front of us.
  ///
  /// Existence is not the claim, content is. A person who reads "a copy was kept
  /// next to it" will go to that file to recover, so an edited copy, a directory
  /// parked on the name, a symlink through to something else, and a name that
  /// collides under the 32-bit discriminator all have to answer false — and each
  /// of them exists, which is why `existsSync()` alone was not enough. The
  /// content-addressed name makes a mismatch rare; it does not make the name a
  /// substitute for reading what is under it.
  ///
  /// Reads the file a second time, and only on the whole-file-failure path: there
  /// is no parse to reuse. The answer comes from the filesystem rather than from
  /// something [save] handed back, because by the time this screen is open the
  /// save that made the copy belongs to an earlier session — and after a
  /// *successful* save the file parses again, so there would be no banner left
  /// for a remembered boolean to describe.
  ///
  /// Every failure answers false, which is the direction that cannot over-promise:
  /// bytes the OS will not let us read have no verifiable copy, whatever is
  /// sitting beside them.
  bool _unreadableCopyKept() {
    final List<int> bytes;
    try {
      bytes = _file.readAsBytesSync();
    } on Object {
      return false;
    }
    final sibling = _siblingFor(bytes);
    try {
      // `followLinks: false` so a symlink — to this very file, which would
      // compare equal — is not mistaken for an independent copy.
      if (FileSystemEntity.typeSync(sibling.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      return _sameBytes(sibling.readAsBytesSync(), bytes);
    } on Object {
      return false;
    }
  }

  /// Byte equality without a package for it: this compares a few hundred bytes
  /// once, on a path that only runs when a file already failed to parse.
  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// FNV-1a over 32 bits as 8 hex digits — a **discriminator for a filename**,
  /// not an integrity digest. `package:crypto` is transitive-only in
  /// `app/pubspec.lock`, and declaring it to name a backup file would churn the
  /// lock and re-render the goldens (their `changes:` rule watches
  /// `app/pubspec.lock`) to buy a value with no security property attached. A
  /// collision here needs bytes crafted against this function, and its cost is
  /// one missing snapshot of the second state — recorded rather than hidden.
  ///
  /// The multiply is split in two on purpose. The 64-bit form tripped
  /// `avoid_js_rounded_ints` on its offset basis, and this repo carries no
  /// `// ignore:` line at all, so the arithmetic was made exact on both backends
  /// rather than suppressed: each product stays under 2^42, which the VM wraps
  /// faithfully at 64 bits and JavaScript holds without rounding.
  ///
  /// Verified against the published FNV-1a 32 vectors — `""` → `811c9dc5`,
  /// `"a"` → `e40c292c`, `"foobar"` → `bf9cf968` — and pinned through the store
  /// itself in `cloud_config_notice_test.dart`, where a name is asserted against
  /// the exact bytes that produced it.
  String _discriminator(List<int> bytes) {
    var h = 0x811c9dc5;
    for (final b in bytes) {
      h ^= b;
      // h *= 0x01000193 (mod 2^32), as lo*p + (((hi*p) & 0xffff) << 16).
      final hi = (h >>> 16) & 0xffff;
      final lo = h & 0xffff;
      h =
          ((lo * 0x01000193) + (((hi * 0x01000193) & 0xffff) << 16)) &
          0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// Persist [destinations], carrying forward every element of the current file
  /// that the incoming list cannot speak for (#105).
  ///
  /// Why here and not in the writers: `save` is the only place that turns
  /// records into bytes, and its public input is `List<CloudDestination>` — a
  /// type that cannot express an undecodable record. So each writer
  /// (`cloud_hub.dart` upsert and remove, `auto_backup.dart` after every
  /// scheduler tick, on both result branches) built its list from [load], and
  /// every rewrite deleted the records [read] had just reported skipping. The
  /// tick was the quiet one: it needed nobody to touch the phone.
  ///
  /// The rule, in full:
  ///  - an element that **decodes** is governed by the incoming list — kept if
  ///    its `id` appears (possibly edited), gone if it does not. A deletion
  ///    stays a deletion: this fix must not resurrect a destination the user
  ///    removed, which is the one way an inertness rule could become a bug.
  ///  - an element that does **not** decode is carried verbatim, unless its own
  ///    `id` matches a record in the incoming list — then the readable record
  ///    wins, which is what makes re-adding a destination the repair path. The
  ///    match is the raw `id` string alone, so a *different* destination created
  ///    under that id wins too, and the undecodable bytes go. Ids are
  ///    `DateTime.now().microsecondsSinceEpoch` (`cloud_backup_screen.dart:691`),
  ///    so reaching that through the UI means two creations in one microsecond;
  ///    the realistic route is a hand-edited or restored file, where the readable
  ///    record is still the one the app must obey.
  ///  - a non-object element (`3`, `null`, a stray string) is carried too. No
  ///    list can explain it, and inert means not destroying what you cannot
  ///    parse.
  ///
  /// One consequence, chosen rather than overlooked: if an unreadable element
  /// shares an `id` with a destination the user removes, those bytes stay and the
  /// banner goes on naming them, because a removal can only speak for the record
  /// the app could read. Clearing it means re-adding under that id. The
  /// alternative — an id match deleting bytes the app never parsed — is the exact
  /// move this fix exists to stop.
  ///
  /// `save([])` is that rule with an empty list, and it reads as the sentence it
  /// is: everything the app can see is deleted, everything it cannot parse stays.
  /// So removing the last destination can leave a file that is not empty and a
  /// banner still naming a record nobody can see. A-inert accepts that cost: the
  /// alternative is deleting bytes on the strength of a list that cannot say what
  /// they were. Pinned by a test, because "delete all" looking like "delete all"
  /// is exactly where an inertness rule would be quietly relaxed.
  ///
  /// Carried elements land after the decoded ones, in file order, and are never
  /// surfaced: [read] still skips them, still counts them, still hands the
  /// screen the same #103 sentence. Preserving content is not preserving
  /// display — the app cannot use a record it cannot parse and says so no more
  /// than it did before. Privacy is unchanged: bytes go back into the same file
  /// they came from, and the banner still names at most a `label`.
  ///
  /// "Verbatim" means content, not bytes. An element is re-encoded from its
  /// parsed value, so unknown fields and key insertion order survive while
  /// whitespace and escapes normalise to this encoder's style. Saving twice does
  /// not accumulate: a carried element that still fails to decode is carried
  /// once again, not copied.
  ///
  /// The carry read sits outside the write-and-rename below, so none of this
  /// makes the two writers atomic — the fixed-temp-name limitation recorded there
  /// still stands, and a lost rename can now also restore an element the other
  /// writer had just dropped. Look at what that can restore: only elements no list
  /// can explain, never a destination the user can see and delete a second time.
  ///
  /// The hole this leaves, narrowed by #108 D2 and still open: when the file
  /// fails **as a whole** ([_FileShape.unreadable]) its bytes cannot be split
  /// into elements, so the next save still replaces them — [_preserveUnreadable]
  /// now copies them aside first, which makes that loss recoverable. It was never
  /// *visible*, and #108 C (ruled 2026-12-26) is the owner's answer to that: this
  /// commit adds the fact — [CloudConfigRead.unreadableCopyKept], read off the
  /// filesystem rather than remembered from a write — and the next commit in the
  /// same branch gives it a consumer in the Manage banner, so a blind app stops
  /// presenting as an empty one. The other direction stays closed: declining the
  /// write while the read is blind (D-refuse, which
  /// turns today's silent success into a failure the user must be told about,
  /// with no way out: the Manage screen offers no reset affordance, so refusing
  /// strands the user against a file they cannot see). `save` invents neither
  /// sentence. Both directions are pinned by `cloud_config_notice_test.dart`.
  Future<void> save(List<CloudDestination> destinations) async {
    await _file.parent.create(recursive: true);
    const enc = JsonEncoder.withIndent('  ');
    final ids = {for (final d in destinations) d.id};
    final carried = <Object?>[];
    final existing = _readRawForSave();
    // The one thing this store must never do is overwrite bytes it could not
    // read with a clean list and leave nothing behind. Elements it can see are
    // carried by the rules above; a file that failed as a whole has no elements,
    // so it gets copied aside instead (#108 D2).
    if (existing.shape == _FileShape.unreadable) _preserveUnreadable();
    if (existing.shape == _FileShape.ok) {
      for (final e in existing.entries) {
        if (e is Map<String, Object?>) {
          // Decodes → the incoming list owns it: kept if listed, deleted if not.
          if (_tryDecode(e) != null) continue;
          final id = e['id'];
          // Re-added under the same id: the readable record is the repair.
          if (id is String && ids.contains(id)) continue;
        }
        carried.add(e);
      }
    }
    final text = enc.convert([
      for (final d in destinations) d.toJson(),
      ...carried,
    ]);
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
