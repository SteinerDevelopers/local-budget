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

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AttachmentStore store;
  final t = DateTime(2026, 11, 2, 14, 22, 1);
  // Magic-correct on purpose since finding H: the store refuses a payload
  // that contradicts its extension, and these tests are about names and
  // paths, not signatures.
  final bytes = Uint8List.fromList([0xFF, 0xD8, 0xFF, 1, 2, 3]);
  final pdfBytes = Uint8List.fromList([0x25, 0x50, 0x44, 0x46, 0x2d, 4]);

  setUp(() {
    root = Directory.systemTemp.createTempSync('attachments');
    store = AttachmentStore(root);
  });
  tearDown(() => root.deleteSync(recursive: true));

  group('saveOriginal', () {
    test('name = yyyymmddhhmmss-source.ext under attachments/', () {
      final rel = store.saveOriginal(
        bytes,
        extension: 'jpg',
        source: TransactionSource.cameraScan,
        now: t,
      );
      expect(rel, 'attachments/20261102142201-camera_scan.jpg');
      expect(File('${root.path}/$rel').readAsBytesSync(), bytes);
    });

    test('directory is created lazily; pdf/screenshot sources name-clean', () {
      final rel = store.saveOriginal(
        pdfBytes,
        extension: 'PDF',
        source: TransactionSource.pdfImport,
        now: t,
      );
      expect(rel, 'attachments/20261102142201-pdf_import.pdf');
    });

    test('same-second burst never overwrites: -2, -3 …', () {
      final a = store.saveOriginal(
        bytes,
        extension: 'jpg',
        source: TransactionSource.cameraScan,
        now: t,
      );
      final b = store.saveOriginal(
        bytes,
        extension: 'jpg',
        source: TransactionSource.cameraScan,
        now: t,
      );
      final c = store.saveOriginal(
        bytes,
        extension: 'jpg',
        source: TransactionSource.cameraScan,
        now: t,
      );
      expect(a, isNot(b));
      expect(b.endsWith('-2.jpg'), isTrue);
      expect(c.endsWith('-3.jpg'), isTrue);
      expect(Directory('${root.path}/attachments').listSync().length, 3);
    });

    test('bogus extensions rejected before any write', () {
      expect(
        () => store.saveOriginal(
          bytes,
          extension: 'jpg/../../etc/passwd',
          source: TransactionSource.cameraScan,
          now: t,
        ),
        throwsArgumentError,
      );
      expect(
        () => store.saveOriginal(
          bytes,
          extension: '',
          source: TransactionSource.cameraScan,
          now: t,
        ),
        throwsArgumentError,
      );
      expect(root.listSync(), isEmpty);
    });
  });

  group('resolve / delete path safety', () {
    test('resolve is absolute inside the store', () {
      final rel = store.saveOriginal(
        bytes,
        extension: 'jpg',
        source: TransactionSource.screenshotImport,
        now: t,
      );
      final f = store.resolve(rel);
      expect(f.isAbsolute, isTrue);
      expect(f.path, startsWith(root.path));
      expect(f.readAsBytesSync(), bytes);
    });

    test('delete removes; missing file is a no-op', () {
      final rel = store.saveOriginal(
        bytes,
        extension: 'jpg',
        source: TransactionSource.cameraScan,
        now: t,
      );
      store.delete(rel);
      expect(File('${root.path}/$rel').existsSync(), isFalse);
      expect(() => store.delete(rel), returnsNormally);
    });

    for (final bad in [
      '',
      '/etc/passwd',
      'attachments/../../secret.txt',
      'attachments/../attachments/x.jpg',
      r'attachments\evil.jpg',
      'C:/x',
      'other/x.jpg',
    ]) {
      test('rejects "$bad"', () {
        expect(() => store.resolve(bad), throwsArgumentError);
        expect(() => store.delete(bad), throwsArgumentError);
      });
    }
  });

  group('naming follows the payload, not the picker (review 2026-12-12)', () {
    test('a PNG arriving on the jpg path is stored as .png', () {
      // Regression the app suite caught: CaptureChoice.fileExtension answers
      // 'jpg' for every image picker row, while an Android screenshot or a
      // shared image is a PNG. The signature guard then refused the capture.
      final dir = Directory.systemTemp.createTempSync('att-naming');
      addTearDown(() => dir.deleteSync(recursive: true));
      final store = AttachmentStore(dir);
      final png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);
      final ext = AttachmentStore.detectExtension(png, fallback: 'jpg');
      expect(ext, 'png');
      final rel = store.saveOriginal(
        png,
        extension: ext,
        source: TransactionSource.screenshotImport,
      );
      expect(rel, endsWith('.png'));
    });

    test('an unknown shape keeps the requested name', () {
      final bytes = Uint8List.fromList([9, 9, 9, 9, 9]);
      expect(AttachmentStore.detectExtension(bytes, fallback: 'jpg'), 'jpg');
    });

    test('detection and the guard never disagree', () {
      // Whatever detectExtension returns must be acceptable to checkAccepted —
      // otherwise a name chosen by payload could still be refused as a lie.
      final samples = {
        'jpg': [0xFF, 0xD8, 0xFF, 1],
        'png': [0x89, 0x50, 0x4E, 0x47, 1],
        'pdf': [0x25, 0x50, 0x44, 0x46, 1],
      };
      for (final s in samples.entries) {
        final bytes = Uint8List.fromList(s.value);
        final detected = AttachmentStore.detectExtension(
          bytes,
          fallback: 'bin',
        );
        expect(detected, s.key);
        expect(
          () => AttachmentStore.checkAccepted(bytes, detected),
          returnsNormally,
        );
      }
    });
  });
}
