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

import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart' show AppClock, TransactionSource;

/// On-device original receipts (e2-capture.md §4). Files live under a single
/// flat `attachments/` directory; the database column `transactions.imageRef`
/// stores the *relative* path this class returns (schema v1, no migration).
///
/// Names are sortable and human-scannable, never content-hashed:
/// `yyyymmddhhmmss-<source>.<ext>`, collisions get `-2`, `-3`, … so a
/// same-second burst can never overwrite. Deleting the transaction deletes
/// the file via an app-layer hook *after* the DB commit — this class only
/// knows files, never rows.
class AttachmentStore {
  AttachmentStore(this.root);

  /// App documents directory; `attachments/` is created lazily.
  final Directory root;

  static const String dirName = 'attachments';
  static final RegExp _extRe = RegExp(r'^[A-Za-z0-9]{1,8}$');
  static final RegExp _traversal = RegExp(r'(^|/)\.\.(/|$)');

  /// Largest single attachment the store accepts (review 2026-12-12, findings
  /// H + owner cap). Nothing bounded the size before: `saveOriginal` wrote any
  /// byte count, and a backup later pulls *every* original into memory at once
  /// (`listOriginals`) to seal it, so one mislabelled 400 MB file on the device
  /// was enough to OOM the app during a backup — a self-inflicted denial of the
  /// user's own safety net. Twelve megabytes is far above any camera-quality
  /// receipt this app produces and far below anything that can hurt.
  static const int maxOriginalBytes = 12 * 1024 * 1024;

  /// Magic bytes per extension we know how to recognise. A stored file whose
  /// payload contradicts its extension is refused at save time, so the backup
  /// path never meets a surprise it has to guess about. Extensions not listed
  /// are accepted as before — this guard tightens the known shapes rather than
  /// inventing a new rejection surface.
  static final Map<String, List<List<int>>> _magic = {
    'jpg': [
      [0xFF, 0xD8, 0xFF],
    ],
    'jpeg': [
      [0xFF, 0xD8, 0xFF],
    ],
    'png': [
      [0x89, 0x50, 0x4E, 0x47],
    ],
    'pdf': [
      [0x25, 0x50, 0x44, 0x46], // %PDF
    ],
    'webp': [
      [0x52, 0x49, 0x46, 0x46], // RIFF (WEBP is checked at offset 8 below)
    ],
    'heic': [
      [0x66, 0x74, 0x79, 0x70], // 'ftyp' at offset 4
    ],
    'heif': [
      [0x66, 0x74, 0x79, 0x70],
    ],
  };

  /// Offset each magic signature starts at (only HEIC/HEIF are offset-4).
  static const Map<String, int> _magicOffset = {'heic': 4, 'heif': 4};

  /// Throws when [bytes] is too big to store, or its payload contradicts its
  /// extension. Kept separate from [saveOriginal] so the capture path can ask
  /// before it writes anything.
  static void checkAccepted(Uint8List bytes, String extension) {
    if (bytes.length > maxOriginalBytes) {
      throw AttachmentTooLargeException(bytes.length, maxOriginalBytes);
    }
    final sigs = _magic[extension.toLowerCase()];
    if (sigs == null) return; // unknown shape: not this guard's business
    final off = _magicOffset[extension.toLowerCase()] ?? 0;
    if (bytes.length < off + sigs.first.length) {
      throw AttachmentSignatureException(extension);
    }
    for (final sig in sigs) {
      var ok = true;
      for (var i = 0; i < sig.length; i++) {
        if (bytes[off + i] != sig[i]) {
          ok = false;
          break;
        }
      }
      if (ok) return;
    }
    throw AttachmentSignatureException(extension);
  }

  /// The extension this payload actually *is*, or [fallback] when it matches
  /// none of the shapes above.
  ///
  /// Naming follows bytes. `CaptureChoice.fileExtension` answers `jpg` for
  /// every image picker row because that is what the camera plugin returns,
  /// but an Android screenshot — and any image shared into the app — is a PNG,
  /// and labelling one `.jpg` is exactly the label-versus-payload lie
  /// [checkAccepted] exists to refuse. The first cut of that guard refused the
  /// user's capture instead of correcting the name, which was the wrong half of
  /// the fix: a screenshot receipt is the feature, and a misnamed file is the
  /// bug. The guard stays; the name is what moves.
  static String detectExtension(Uint8List bytes, {required String fallback}) {
    for (final entry in _magic.entries) {
      final off = _magicOffset[entry.key] ?? 0;
      for (final sig in entry.value) {
        if (bytes.length < off + sig.length) continue;
        var ok = true;
        for (var i = 0; ok && i < sig.length; i++) {
          if (bytes[off + i] != sig[i]) ok = false;
        }
        if (ok) return entry.key;
      }
    }
    return fallback;
  }

  /// Stores [bytes] and returns the relative path to persist in `imageRef`
  /// (always `attachments/<file>`, forward slashes — a wire format).
  String saveOriginal(
    Uint8List bytes, {
    required String extension,
    required TransactionSource source,
    DateTime? now,
  }) {
    final ext = extension.toLowerCase();
    if (!_extRe.hasMatch(ext)) {
      throw ArgumentError.value(extension, 'extension', 'not a file extension');
    }
    checkAccepted(bytes, ext);
    final t = now ?? AppClock.now();
    final stamp =
        '${_two(t.year ~/ 100)}${_two(t.year % 100)}'
        '${_two(t.month)}${_two(t.day)}'
        '${_two(t.hour)}${_two(t.minute)}${_two(t.second)}';
    final dir = Directory('${root.path}/$dirName');
    if (!dir.existsSync()) dir.createSync(recursive: true);

    var name = '$stamp-${source.wireName}.$ext';
    for (var n = 2; File('${dir.path}/$name').existsSync(); n++) {
      name = '$stamp-${source.wireName}-$n.$ext';
    }
    File('${dir.path}/$name').writeAsBytesSync(bytes);
    return '$dirName/$name';
  }

  /// Absolute file for a stored relative path. Never trusts its input:
  /// traversal or absolute paths throw instead of touching the filesystem.
  File resolve(String rel) {
    _assertSafeRel(rel);
    return File('${root.path}/$rel');
  }

  /// Removes the file; a missing file is not an error (the row is already
  /// gone in the undo race, and crash-orphan cleanup may double-pass).
  void delete(String rel) {
    _assertSafeRel(rel);
    final f = File('${root.path}/$rel');
    if (f.existsSync()) f.deleteSync();
  }

  /// Only `attachments/<file>` relative paths — what `imageRef` stores and
  /// the only shape backup/restore is ever allowed to touch. Restore input
  /// (zip entry names from a user-picked file) is hostile by default.
  static bool isSafeRel(String rel) =>
      rel.isNotEmpty &&
      !rel.startsWith('/') &&
      !rel.contains(r'\') &&
      !rel.contains(':') &&
      !_traversal.hasMatch(rel) &&
      rel.startsWith('$dirName/');

  static void _assertSafeRel(String rel) {
    if (!isSafeRel(rel)) {
      throw ArgumentError.value(rel, 'rel', 'not an attachment path');
    }
  }

  /// All originals as `attachments/<name>` → bytes, name-sorted (the backup
  /// container input, E5 §3). Missing directory simply means "no originals".
  Map<String, Uint8List> listOriginals() {
    final dir = Directory('${root.path}/$dirName');
    if (!dir.existsSync()) return const {};
    final out = <String, Uint8List>{};
    final entries = dir.listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    for (final f in entries) {
      final rel = '$dirName/${f.path.substring(dir.path.length + 1)}';
      if (isSafeRel(rel)) out[rel] = f.readAsBytesSync();
    }
    return out;
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
}

/// An attachment bigger than [AttachmentStore.maxOriginalBytes]. A typed error
/// so the capture path can say "too large" instead of showing a raw exception
/// (review 2026-12-12, finding AI).
final class AttachmentTooLargeException implements Exception {
  const AttachmentTooLargeException(this.bytes, this.limitBytes);
  final int bytes;
  final int limitBytes;

  @override
  String toString() =>
      'AttachmentTooLargeException: $bytes bytes exceeds the '
      '$limitBytes byte cap';
}

/// A file whose first bytes are not what its extension claims.
final class AttachmentSignatureException implements Exception {
  const AttachmentSignatureException(this.extension);
  final String extension;

  @override
  String toString() =>
      'AttachmentSignatureException: payload is not a .$extension file';
}
