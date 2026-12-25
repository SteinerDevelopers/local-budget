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

// #103 — a destination record the app cannot decode is a *visible* skip.
//
// Two halves, tested where they live: `CloudConfigRead` counts the skips (and
// hands back a label only when exactly one record was skipped), and the Cloud
// backups screen says one quiet line. `cloud_config_per_entry_test.dart`
// already proves a bad record loses only itself (#100); nothing here re-tests
// that list contents — this file is about what the user is *told*.
//
// The last group pins what the next save does to such a record today. It is a
// characterisation test, not an endorsement: it exists so the follow-up fix
// (preserving undecodable bytes through a write) has to change a named
// expectation instead of discovering the behaviour by accident.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/cloud/cloud_backup_screen.dart';
import 'package:local_budget/features/cloud/cloud_config.dart';
import 'package:local_budget/features/cloud/cloud_hub.dart';
import 'package:local_budget/features/cloud/secret_store.dart';

/// A record `fromJson` rejects — `user` is a number, not a String. The
/// credentials inside the URL are the shape a person pastes into the URL field
/// by accident (the same reason `checkWebdavUrl` rejects userinfo), so they are
/// the exact string a passive banner must never echo.
const _badWithLabel =
    '{"id":"nas2","label":"Nas box", '
    '"url":"https://user:hunter2@broken.example/dav","user":42,'
    '"folder":"localbudget"}';

/// Skipped with nothing usable to name it by.
const _badNoLabel = '{"id":"nas3","url":"https://x.example/dav","user":42}';

String _obj(String id, String label) => jsonEncode({
  'id': id,
  'label': label,
  'url': 'https://$id.example/dav',
  'user': 'u-$id',
  'folder': 'localbudget',
});

void main() {
  late Directory tmp;
  late File file;
  late CloudConfigStore store;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('cfgnotice');
    file = File('${tmp.path}/cloud-destinations.json');
    store = CloudConfigStore(file);
  });
  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  void writeJson(String body) => file.writeAsStringSync(body);

  // ---- what a read reports ----------------------------------------------

  test('a clean file reports nothing and loads the same list as load()', () {
    writeJson('[${_obj('a', 'One')},${_obj('b', 'Two')}]');
    final r = store.read();
    expect(r.unreadableCount, 0);
    expect(r.unreadableLabels, isEmpty);
    expect(r.fileUnreadable, isFalse);
    expect(r.onlyUnreadableLabel, isNull);
    expect(r.destinations.map((d) => d.id), store.load().map((d) => d.id));
  });

  test('a missing file is quiet, not a whole-file failure', () {
    final r = store.read();
    expect(r.destinations, isEmpty);
    expect(r.unreadableCount, 0);
    expect(r.fileUnreadable, isFalse, reason: 'no file is not a corrupt file');
  });

  test('one skipped record is counted and named by its own label', () {
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    final r = store.read();
    expect(r.destinations.map((d) => d.id), ['a']);
    expect(r.unreadableCount, 1);
    expect(r.onlyUnreadableLabel, 'Nas box');
  });

  test('the label comes off the raw record, whatever field broke it', () {
    // `user` is the field that breaks `fromJson` here (a number, not a
    // String); `label` is still whatever the person typed.
    writeJson('[$_badWithLabel]');
    expect(store.read().onlyUnreadableLabel, 'Nas box');
  });

  test('a skipped record with no usable label is counted, never named', () {
    writeJson('[${_obj('a', 'One')},$_badNoLabel]');
    final r = store.read();
    expect(r.unreadableCount, 1);
    expect(r.onlyUnreadableLabel, isNull);
    expect(r.unreadableLabels, isEmpty);
  });

  test('a blank or non-string label does not name the skip either', () {
    // Each shape a broken record's `label` can take: empty, whitespace,
    // a number, and absent-by-null.
    for (final labelJson in ['""', '"  "', '7', 'null']) {
      writeJson('[{"id":"z","label":$labelJson,"user":42}]');
      final r = store.read();
      expect(r.unreadableCount, 1, reason: 'label: $labelJson');
      expect(r.onlyUnreadableLabel, isNull, reason: 'label: $labelJson');
    }
  });

  test('two skipped records name neither of them', () {
    writeJson('[${_obj('a', 'One')},$_badWithLabel,$_badNoLabel]');
    final r = store.read();
    expect(r.destinations.map((d) => d.id), ['a']);
    expect(r.unreadableCount, 2);
    expect(r.unreadableLabels, isEmpty);
    expect(r.onlyUnreadableLabel, isNull);
  });

  test('a non-object entry is a skip with no name attached', () {
    writeJson('[${_obj('a', 'One')},"just a string",42]');
    final r = store.read();
    expect(r.destinations.map((d) => d.id), ['a']);
    expect(r.unreadableCount, 2);
    expect(r.onlyUnreadableLabel, isNull);
  });

  test('unreadable JSON is a whole-file failure with no invented count', () {
    writeJson('{not json at all');
    final r = store.read();
    expect(r.destinations, isEmpty);
    expect(r.unreadableCount, 0, reason: 'those bytes cannot be counted');
    expect(r.fileUnreadable, isTrue);
  });

  test('a top-level value that is not a list is the same failure', () {
    writeJson(jsonEncode({'destinations': <Object?>[]}));
    final r = store.read();
    expect(r.destinations, isEmpty);
    expect(r.unreadableCount, 0);
    expect(r.fileUnreadable, isTrue);
  });

  test('a read never carries a skipped record’s url or user', () {
    writeJson('[$_badWithLabel]');
    final r = store.read();
    // `CloudConfigRead` has no field that could hold them; the assertion is
    // that the *reportable* surface stays label-only.
    expect(r.unreadableLabels.join('|'), isNot(contains('hunter2')));
    expect(r.unreadableLabels.join('|'), isNot(contains('broken.example')));
    expect(r.unreadableLabels, ['Nas box']);
  });

  test('one unreadable record and no good ones is still a per-record skip', () {
    // The shape that used to look identical to "you never configured
    // anything": the list comes back empty, yet the file is well-formed JSON
    // holding one record. If the per-record path ever slid into the whole-file
    // branch, this is the assertion that notices.
    writeJson('[$_badWithLabel]');
    final r = store.read();
    expect(r.destinations, isEmpty);
    expect(r.unreadableCount, 1);
    expect(r.fileUnreadable, isFalse);
    expect(r.onlyUnreadableLabel, 'Nas box');
  });

  test('a single non-object entry is one skip and names nothing', () {
    writeJson('["just a string"]');
    final r = store.read();
    expect(r.unreadableCount, 1);
    expect(r.unreadableLabels, isEmpty);
    expect(r.onlyUnreadableLabel, isNull);
    expect(r.fileUnreadable, isFalse);
  });

  test('a whole-file failure loads as nothing rather than as an error', () {
    writeJson('{not json at all');
    // Every other caller in the feature calls load(), never read(); the
    // degrade has to stay "no destinations" for all of them.
    expect(store.load(), isEmpty);
    // Asserted against read() in the same test, because load() on its own would
    // also pass with the entire notice removed. The pair is the contract: the
    // caller that acts sees nothing, and the caller that explains knows the file
    // was unreadable instead of reporting a clean zero.
    final r = store.read();
    expect(r.fileUnreadable, isTrue);
    expect(r.unreadableCount, 0);
    expect(r.destinations, isEmpty);
  });

  test('the quoted label stays one bounded line', () {
    // A label is free text from a file (the entry form carries no maxLength
    // either) and the banner quotes it inside a sentence, so the store bounds
    // it: control characters and whitespace runs collapse, and 200 characters
    // become 80 plus the ellipsis that says the name was cut. The inputs are
    // built from code units, because a hand-edited config file can hold exactly
    // those bytes.
    final weird =
        'Nas${String.fromCharCode(10)}box${String.fromCharCode(7)}   home';
    writeJson(
      jsonEncode([
        {'id': 'z', 'label': weird, 'user': 42},
      ]),
    );
    expect(store.read().onlyUnreadableLabel, 'Nas box home');

    writeJson(
      jsonEncode([
        {'id': 'z', 'label': 'x' * 200, 'user': 42},
      ]),
    );
    final long = store.read().onlyUnreadableLabel!;
    expect(long.runes.last, 0x2026, reason: 'the cut is marked, not silent');
    expect(long.length, 81, reason: '80 kept plus the ellipsis');

    // The cut may not fall inside a surrogate pair: half a name is a wrong
    // name, and a lone surrogate is text a platform may not draw at all. The
    // pair here straddles the 80-character boundary on purpose.
    final filler = 'a' * 79;
    final straddling = '$filler${String.fromCharCodes([0xD83D, 0xDE00])}';
    writeJson(
      jsonEncode([
        {'id': 'z', 'label': straddling, 'user': 42},
      ]),
    );
    final cut = store.read().onlyUnreadableLabel!;
    expect(cut.runes.last, 0x2026);
    expect(cut, isNot(contains(String.fromCharCode(0xDE00))));
  });
  test('neither the report nor load() can be edited in place', () {
    // CloudHub has carried a comment claiming an unmodifiable hand-out since
    // before it was true. This is the sentence that keeps it true; every
    // mutation builds its own copy (upsert, remove, the scheduler).
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    expect(
      () => store.read().unreadableLabels.add('x'),
      throwsUnsupportedError,
    );
    expect(store.load(), hasLength(1));
    expect(() => store.load().add(store.load().first), throwsUnsupportedError);
  });
  // ---- characterisation: the next write (#103 follow-up) ----------------

  test(
    'PINNED: the next save erases the record the read just reported',
    () async {
      writeJson('[${_obj('a', 'One')},$_badWithLabel]');
      final before = store.read();
      expect(before.unreadableCount, 1);

      // Exactly what CloudHub.upsert/remove do: rewrite from the decoded list.
      await store.save(store.load());

      final after = store.read();
      expect(after.destinations.map((d) => d.id), ['a']);
      expect(after.unreadableCount, 0);
      expect(file.readAsStringSync(), isNot(contains('Nas box')));
      // Expectation, not wish: erasing an unattended record is why the notice
      // alone does not close the story, and why the follow-up must land with a
      // sentence of its own. Flip this test when records are preserved.
    },
  );

  // ---- the sentence on screen -------------------------------------------

  late MemoryCloudSecretStore secrets;
  late CloudHub hub;

  Future<void> pumpScreen(WidgetTester tester) => tester
      .pumpWidget(
        MaterialApp(
          home: CloudBackupScreen(
            hub: hub,
            // fake encrypt step — no db, no KDF (the seam CI's host needs)
            buildBackup: (pw) async => Uint8List.fromList([1, 2, 3, 4]),
          ),
        ),
      )
      .then((_) => tester.pumpAndSettle());

  setUp(() {
    secrets = MemoryCloudSecretStore();
    hub = CloudHub(config: store, secrets: secrets);
  });

  String rendered(WidgetTester tester) => tester
      .widgetList<Text>(find.byType(Text))
      .map((t) => t.data ?? '')
      .join('\n');

  testWidgets('one skipped record says so once, naming it', (tester) async {
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    await pumpScreen(tester);
    expect(find.byKey(const Key('unreadable-dest-banner')), findsOneWidget);
    expect(
      rendered(tester),
      contains(
        '“Nas box” couldn’t be read, so it isn’t listed. '
        'Nothing was changed on your server.',
      ),
    );
    // The good destination is still listed and still usable.
    expect(find.byKey(const Key('dest-a')), findsOneWidget);
  });

  testWidgets('two skipped records go plural and name neither', (
    tester,
  ) async {
    writeJson('[${_obj('a', 'One')},$_badWithLabel,$_badNoLabel]');
    await pumpScreen(tester);
    expect(
      rendered(tester),
      contains(
        '2 saved destinations couldn’t be read, so they aren’t listed. '
        'Nothing was changed on your server.',
      ),
    );
    expect(rendered(tester), isNot(contains('Nas box')));
  });

  testWidgets('the notice never repeats the credentials in a bad url', (
    tester,
  ) async {
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    await pumpScreen(tester);
    expect(find.byKey(const Key('unreadable-dest-banner')), findsOneWidget);
    expect(rendered(tester), isNot(contains('hunter2')));
    expect(rendered(tester), isNot(contains('broken.example')));
  });

  testWidgets('a file that failed as a whole says nothing it cannot know', (
    tester,
  ) async {
    writeJson('{not json at all');
    await pumpScreen(tester);
    expect(find.byKey(const Key('unreadable-dest-banner')), findsNothing);
  });

  testWidgets('a clean file shows no notice at all', (tester) async {
    writeJson('[${_obj('a', 'One')},${_obj('b', 'Two')}]');
    await pumpScreen(tester);
    expect(find.byKey(const Key('unreadable-dest-banner')), findsNothing);
    expect(find.byKey(const Key('dest-a')), findsOneWidget);
    expect(find.byKey(const Key('dest-b')), findsOneWidget);
  });

  testWidgets(
    'every record unreadable: the notice rides above the empty state',
    (
      tester,
    ) async {
      // The case that used to read as "you never configured anything".
      writeJson('[$_badWithLabel,$_badNoLabel]');
      await pumpScreen(tester);
      expect(find.byKey(const Key('unreadable-dest-banner')), findsOneWidget);
      expect(
        rendered(tester),
        contains('Back up to storage you own'),
        reason: 'the empty state stays; the notice joins it',
      );
      expect(rendered(tester), isNot(contains('hunter2')));
    },
  );

  testWidgets('the notice is passive — nothing to dismiss, nothing blocked', (
    tester,
  ) async {
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    await pumpScreen(tester);
    // Asserted here as well: every negative test can only see `findsNothing`,
    // so without a positive assertion in this one a *removed* banner would leave
    // the whole passive story passing.
    expect(find.byKey(const Key('unreadable-dest-banner')), findsOneWidget);
    // Not a dialog and not a snackbar: a surface inside the list, with the
    // destination row underneath it still answering. (The route's own
    // ModalBarrier is the page's, not this notice's — asserting it away would
    // only test the harness.)
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
    await tester.tap(find.byKey(const Key('dest-a')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('cloud-backup-now')), findsOneWidget);
  });
}
