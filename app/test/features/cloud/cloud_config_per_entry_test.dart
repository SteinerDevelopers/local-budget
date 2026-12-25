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

// #100, the second half: `CloudDestination.fromJson` throws per entry, and
// `load()` caught it at file level, so one bad record made every good
// destination disappear from the Manage screen. These tests plant a bad
// record next to good ones and pin that the damage stops at the record. No
// database here, so no sqlite override.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/cloud/cloud_config.dart';

Map<String, Object?> _row(
  String id, {
  String? url = 'https://nas.example/dav',
}) => <String, Object?>{
  'id': id,
  'label': 'NAS $id',
  'url': url,
  'user': 'steiner',
  'folder': 'localbudget',
  'autoBackup': false,
  'autoFails': 0,
};

void main() {
  late Directory dir;
  late File file;
  late CloudConfigStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('cloudcfg-entry');
    file = File('${dir.path}/cloud-destinations.json');
    store = CloudConfigStore(file);
  });
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  void writeRows(List<Object?> rows) =>
      file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(rows));

  test('one entry missing a required field loses itself, not the file', () {
    // The exact row shape from #100's measurement: entry 0 has no `url`, the
    // other two are intact. Old behaviour: `load()` returned 0 destinations.
    writeRows([
      {'id': 'broken', 'label': 'Broken', 'user': 'steiner'},
      _row('nas1'),
      _row('nas2'),
    ]);

    expect(store.load().map((d) => d.id), ['nas1', 'nas2']);
  });

  test('a wrong-typed field loses itself, not the file', () {
    writeRows([
      _row('nas1'),
      {..._row('nas2'), 'user': 7},
    ]);

    expect(store.load().map((d) => d.id), ['nas1']);
  });

  test('a wrong-typed url loses itself, not the file', () {
    // `url` is read through the same required-string helper as `id` and
    // `label`, so a present-but-wrong type throws on the same path as an
    // absent one; pin it rather than assume symmetry.
    writeRows([
      _row('nas1'),
      {..._row('nas2'), 'url': 42},
      _row('nas3'),
    ]);

    expect(store.load().map((d) => d.id), ['nas1', 'nas3']);
  });

  test('a wrong-typed id or label loses its entry too', () {
    writeRows([
      _row('nas1'),
      {..._row('nas2'), 'id': 7},
      {
        ..._row('nas3'),
        'label': ['NAS 3'],
      },
    ]);

    expect(store.load().map((d) => d.id), ['nas1']);
  });

  test('a non-object element is dropped alongside the valid entries', () {
    writeRows([_row('nas1'), 'junk', 3, null, _row('nas2')]);

    expect(store.load().map((d) => d.id), ['nas1', 'nas2']);
  });

  test('a file of only broken entries loads as empty without throwing', () {
    writeRows([
      {'id': 'broken'},
      {'label': 'no id'},
    ]);

    expect(store.load(), isEmpty);
  });

  test('reading never rewrites the file', () {
    // Losing an entry silently would be invisible even in the file; the store
    // must not "repair" a file by dropping records on a read path.
    writeRows([
      {'id': 'broken', 'label': 'Broken', 'user': 'steiner'},
      _row('nas1'),
    ]);
    final before = file.readAsStringSync();

    expect(store.load().length, 1);
    expect(file.readAsStringSync(), before);
  });

  test(
    'an unreadable file still loads empty rather than bricking the screen',
    () {
      // The contract the old comment protected is kept: truncated JSON is not a
      // crash. Making this state visible to the user is option C in #100 and the
      // owner's call, so behaviour here is unchanged and pinned as unchanged.
      file.writeAsStringSync('[{"id": "nas1", "lab');
      expect(store.load(), isEmpty);

      file.writeAsStringSync('{"not": "a list"}');
      expect(store.load(), isEmpty);

      expect(store.load(), isEmpty, reason: 'a missing file also loads empty');
    },
  );

  test('defaults still apply to a valid entry that omits optional fields', () {
    writeRows([
      {
        'id': 'min',
        'label': 'Min',
        'url': 'https://min.example/dav',
        'user': 'steiner',
      },
    ]);

    final d = store.load().single;
    expect(d.folder, 'localbudget');
    expect(d.autoBackup, isFalse);
    expect(d.autoFails, 0);
  });
}
