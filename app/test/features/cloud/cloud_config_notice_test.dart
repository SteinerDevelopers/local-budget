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
// The last group is what the next save does to such a record. It was written as
// a characterisation test of an erasure (#103's follow-up, filed as #105) and it
// was flipped when that fix landed: `save` now carries what no incoming list can
// speak for. The group keeps both directions — the carry, and the whole-file
// case the carry cannot reach — so the remaining hole is a named expectation
// rather than something a later reader rediscovers.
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

  /// The copies #108 D2 leaves behind, by their content-address suffix. Listed
  /// from the directory rather than from the store, because the whole point is
  /// what exists on disk after a blind write.
  List<String> preserved() {
    const marker = '.unreadable-';
    return tmp
        .listSync()
        .whereType<File>()
        .map((f) => f.path)
        .where((p) => p.startsWith('${file.path}$marker'))
        .map((p) => p.substring('${file.path}$marker'.length))
        .toList()
      ..sort();
  }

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

  // ---- #105: what the next write does to a skipped record ----------------

  /// The file parsed back the way the store reads it. A count taken here is a
  /// count of elements; counting a substring such as `"id":` would also count one
  /// nested inside a carried record's unknown fields.
  List<Object?> fileElements() =>
      (jsonDecode(file.readAsStringSync()) as List).cast<Object?>();

  /// Top-level elements carrying [id], decodable or not — which is the point: the
  /// repair rule and the deletion rule are both argued about ids, and the store
  /// cannot always read the record behind one.
  int elementsWithId(String id) => fileElements()
      .whereType<Map<String, Object?>>()
      .where((e) => e['id'] == id)
      .length;

  test('the next save carries the record the read just reported', () async {
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    expect(store.read().unreadableCount, 1);

    // Exactly what CloudHub.upsert/remove and the auto-backup tick do: rewrite
    // the file from the decoded list. Before #105 this deleted the skipped
    // record, and the tick did it with nobody touching the phone.
    await store.save(store.load());

    final after = store.read();
    expect(after.destinations.map((d) => d.id), ['a']);
    // Still unreadable, still counted: preserving bytes is not decoding them,
    // and the #103 banner has to keep saying the same true sentence.
    expect(after.unreadableCount, 1);
    expect(after.onlyUnreadableLabel, 'Nas box');
    // The bytes survive in the file they came from — credential-looking URL
    // included — and in nothing the app renders.
    expect(file.readAsStringSync(), contains('hunter2'));
  });

  test('unknown fields inside a skipped record survive the rewrite', () async {
    // The point of carrying raw elements rather than re-serialising a best guess:
    // fields this app has never heard of are not fields this app may delete.
    writeJson(
      '[{"id":"nas9","label":"Odd box","url":"https://x.example/dav","user":42,"custom":{"kept":true}}]',
    );
    expect(store.read().unreadableCount, 1);
    await store.save(store.load());
    final text = file.readAsStringSync();
    expect(text, contains('"custom"'));
    expect(text, contains('"kept": true'));
    expect(text, contains('"user": 42'));
    expect(store.read().unreadableCount, 1);
  });

  test('re-adding a destination under the skipped id repairs it', () async {
    // The one rule that gives invisible cruft an exit: the readable record wins.
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    await store.save([
      ...store.load(),
      const CloudDestination(
        id: 'nas2',
        label: 'Nas box, typed again',
        url: 'https://nas2.example/dav',
        user: 'u-nas2',
        folder: 'localbudget',
      ),
    ]);
    final after = store.read();
    expect(after.unreadableCount, 0);
    expect(after.destinations.map((d) => d.id), ['a', 'nas2']);
    expect(elementsWithId('nas2'), 1);
    expect(file.readAsStringSync(), isNot(contains('hunter2')));
  });

  test(
    'a removed destination stays removed — carrying never resurrects',
    () async {
      // The failure mode an inertness rule could introduce: a deletion is a list
      // that no longer mentions an id, and "carry what the list cannot explain"
      // read loosely would put it back. A decodable element is governed by the
      // incoming list, always.
      writeJson('[${_obj('a', 'One')},${_obj('b', 'Two')}]');
      await store.save(store.load().where((d) => d.id != 'b').toList());
      expect(elementsWithId('b'), 0);
      expect(store.read().destinations.map((d) => d.id), ['a']);
      expect(store.read().unreadableCount, 0);
    },
  );

  test('saving twice does not accumulate carried records', () async {
    writeJson('[${_obj('a', 'One')},$_badWithLabel]');
    await store.save(store.load());
    final once = elementsWithId('nas2');
    await store.save(store.load());
    await store.save(store.load());
    expect(once, 1);
    expect(elementsWithId('nas2'), 1);
    expect(store.read().unreadableCount, 1);
  });

  test('a non-object element is carried too: no list can explain it', () async {
    writeJson('[${_obj('a', 'One')},3,null,"junk"]');
    expect(store.read().unreadableCount, 3);
    await store.save(store.load());
    final text = file.readAsStringSync();
    expect(text, contains('3'));
    expect(text, contains('null'));
    expect(text, contains('"junk"'));
    expect(store.read().unreadableCount, 3);
  });

  test('a clean file comes back as exactly its own records', () async {
    // Guard against the carry being applied to decodable elements: a healthy
    // file must not grow a shadow copy of itself.
    writeJson('[${_obj('a', 'One')},${_obj('b', 'Two')}]');
    await store.save(store.load());
    expect(fileElements().length, 2);
    expect(store.read().unreadableCount, 0);
  });

  test(
    'PINNED boundary: a decodable record still loses fields this build has no model for',
    () async {
      // Where the carry stops, said out loud. It reaches records this build cannot
      // parse; a record it *can* parse is re-serialised from the model, so a field
      // a future build adds is dropped by this one. That is forward-compatibility,
      // not #105, and widening it means making every save a merge of raw bytes and
      // model — a bigger blast radius than the erasure being fixed here. Pinned so
      // the boundary is a named expectation for whoever widens it.
      writeJson(
        '[{"id":"a","label":"One","url":"https://a.example/dav","user":"u-a","folder":"localbudget","retention":30}]',
      );
      expect(store.read().destinations.map((d) => d.id), ['a']);
      expect(store.read().unreadableCount, 0);
      await store.save(store.load());
      expect(file.readAsStringSync(), isNot(contains('retention')));
    },
  );

  test(
    'save([]) deletes every destination the app can see and keeps what it cannot read',
    () async {
      // The highest-stakes cell of the matrix: "remove the last destination"
      // arrives as an empty list. A-inert means the visible records go and the
      // unparseable bytes stay — a file that is not empty after deleting
      // everything, and a banner still naming one record. Written down as an
      // expectation so the trade is a decision on the record rather than a
      // surprise someone relaxes later.
      writeJson('[${_obj('a', 'One')},$_badWithLabel]');
      await store.save(const []);
      expect(store.read().destinations, isEmpty);
      expect(store.read().unreadableCount, 1);
      expect(store.read().onlyUnreadableLabel, 'Nas box');
      expect(fileElements().length, 1);
    },
  );

  test('two decodable records sharing an id both survive a save', () async {
    // Nothing enforces id uniqueness in this file, and both new rules match on
    // ids — the state where an id-argument could quietly collapse a record. It
    // cannot: decodable elements are never carried and never deduplicated, and the
    // incoming list came from load(), which returned both.
    writeJson('[${_obj('a', 'One')},${_obj('a', 'One again')}]');
    expect(store.load().length, 2);
    await store.save(store.load());
    expect(elementsWithId('a'), 2);
    expect(store.load().map((d) => d.label), ['One', 'One again']);
  });

  test(
    'a new destination under an unreadable record id wins — the documented loss',
    () async {
      // Not a repair: this record was never the unreadable one. The rule matches
      // the raw id string, and the readable record is the one the app obeys, so
      // these bytes go. Pinned because it is the only path in this fix that
      // deletes, and it needs an id collision to happen at all.
      writeJson('[${_obj('a', 'One')},$_badWithLabel]');
      await store.save(const [
        CloudDestination(
          id: 'nas2',
          label: 'Different box',
          url: 'https://other.example/dav',
          user: 'u-other',
          folder: 'localbudget',
        ),
      ]);
      expect(store.read().destinations.map((d) => d.id), ['nas2']);
      expect(store.read().unreadableCount, 0);
      expect(fileElements().length, 1);
    },
  );

  test(
    'PINNED: a whole-file failure is replaced, and its bytes are kept beside it '
    '(#105 D gated, #108 D2 shipped)',
    () async {
      writeJson('[{"id":"a","label"'); // truncated mid-record
      expect(store.read().fileUnreadable, isTrue);

      await store.save(
        store.load(),
      ); // load() is empty; there is nothing to carry

      expect(store.read().fileUnreadable, isFalse);
      expect(store.load(), isEmpty);
      // What changed since #105 was pinned: those bytes are gone from the path
      // but not from the disk. The write still lands — declining it while the
      // read was blind is D-refuse, still gated on an error sentence nobody has
      // written — but it no longer destroys the only copy of a record nobody can
      // see. The suffix is the content, so this is also the published FNV-1a
      // vector for these exact bytes, measured before it was typed.
      expect(preserved(), ['7a358f4d']);
      expect(
        File('${file.path}.unreadable-7a358f4d').readAsStringSync(),
        '[{"id":"a","label"',
      );
    },
  );

  test(
    'a top-level object is a whole-file failure, replaced and kept as its own '
    'copy',
    () async {
      // Same hole, different shape: `not a list` and `unreadable JSON` reach
      // _FileShape.unreadable together, so neither can be carried.
      writeJson('{"destinations":"not a list"}');
      expect(store.read().fileUnreadable, isTrue);
      await store.save(const [
        CloudDestination(
          id: 'a',
          label: 'One',
          url: 'https://a.example/dav',
          user: 'u-a',
          folder: 'localbudget',
        ),
      ]);
      expect(store.read().destinations.map((d) => d.id), ['a']);
      expect(store.read().fileUnreadable, isFalse);
      expect(preserved(), ['61e49f1a']);
      expect(
        File('${file.path}.unreadable-61e49f1a').readAsStringSync(),
        '{"destinations":"not a list"}',
      );
    },
  );

  // ---- #108 C: may a sentence say a copy was kept? ------------------------
  //
  // The banner can promise only what this flag vouches for, so the flag is what
  // has to be careful. Every copy below is made by the shipped mechanism
  // (`save` → `_preserveUnreadable`), never by naming a file the test wrote: a
  // fixture that hand-creates the sibling would pass even if the write and the
  // read disagreed about the name — the drift that makes a real copy invisible
  // and a missing one promised.

  test('unreadable bytes with nothing kept beside them report no copy', () {
    writeJson('[{"id":"a","label"');
    expect(store.read().fileUnreadable, isTrue);
    expect(store.read().unreadableCopyKept, isFalse);
    expect(preserved(), isEmpty);
  });

  test('the copy kept for these bytes is reported for these bytes', () async {
    writeJson('[{"id":"a","label"');
    await store.save(store.load()); // preserves 7a358f4d, then rewrites
    expect(store.read().unreadableCopyKept, isFalse, reason: 'it parses again');
    // The same corruption reaches the file again — an editor, a half-applied
    // sync, a restore. The copy from the earlier incident still holds exactly
    // these bytes, and that is the case a boolean handed back by `save` could
    // never cover: no save in this session made it.
    writeJson('[{"id":"a","label"');
    expect(store.read().fileUnreadable, isTrue);
    expect(store.read().unreadableCopyKept, isTrue);
  });

  test(
    'a copy of some other unreadable content does not vouch for these bytes',
    () async {
      writeJson('[{"id":"a","label"');
      await store.save(store.load()); // keeps 7a358f4d
      // A different whole-file failure. The sibling on disk is real and holds
      // real unreadable bytes — of a state this file is no longer in. Naming by
      // content keeps the sentence honest; naming by proximity would promise
      // this person a copy of something they no longer have.
      writeJson('{"destinations":"not a list"}');
      expect(store.read().fileUnreadable, isTrue);
      expect(store.read().unreadableCopyKept, isFalse);
      expect(preserved(), ['7a358f4d']);
    },
  );

  test('a repaired file does not inherit the copy as a present fact', () async {
    writeJson('[{"id":"a","label"');
    await store.save(store.load());
    expect(store.read().fileUnreadable, isFalse);
    expect(
      store.read().unreadableCopyKept,
      isFalse,
      reason: 'the copy is on disk; a readable file is not an incident',
    );
    expect(preserved(), ['7a358f4d']);
  });

  test('a sibling whose bytes were edited afterwards is not a copy', () async {
    // The lane's BLOCK on the first cut, which trusted `existsSync()`. A person
    // told a copy was kept will open that file to recover; a name that outlives
    // its content is exactly the promise that breaks.
    writeJson('[{"id":"a","label"');
    await store.save(store.load());
    writeJson('[{"id":"a","label"');
    File('${file.path}.unreadable-7a358f4d').writeAsStringSync('edited');
    expect(store.read().fileUnreadable, isTrue);
    expect(
      store.read().unreadableCopyKept,
      isFalse,
      reason: 'the name survived; the copy under it did not',
    );
  });

  test('a directory on the copy name is not a copy', () {
    writeJson('[{"id":"a","label"');
    Directory('${file.path}.unreadable-7a358f4d').createSync();
    expect(store.read().fileUnreadable, isTrue);
    expect(store.read().unreadableCopyKept, isFalse);
  });

  test('a symlink on the copy name is not a copy, even to these bytes', () {
    // The bytes behind the link compare equal, and there is no second copy of
    // anything: if the file goes, the "copy" goes with it. An independent copy
    // is what the sentence promises, so a link is not one.
    writeJson('[{"id":"a","label"');
    Link('${file.path}.unreadable-7a358f4d').createSync(file.path);
    expect(store.read().unreadableCopyKept, isFalse);
  });

  test('a 0-byte unreadable file reports its own copy, and only that', () async {
    // The case an `if (bytes.isEmpty) return false` shortcut would survive. Empty
    // bytes are still the bytes, kept under FNV-1a's published empty-input
    // vector — the same name the #108 D2 pin above emits.
    writeJson('');
    expect(store.read().unreadableCopyKept, isFalse);
    await store.save(store.load());
    expect(preserved(), ['811c9dc5']);
    writeJson('');
    expect(store.read().fileUnreadable, isTrue);
    expect(store.read().unreadableCopyKept, isTrue);
  });

  // ---- what a blind write leaves behind (#108 D2) -------------------------

  test('the same unreadable file saved against twice keeps one copy', () async {
    writeJson('[{"id":"a","label"');
    await store.save(store.load());
    // The first save left a readable `[]` behind; restoring the corrupt bytes and
    // saving again must not pile up. Skipping on identical content is what makes
    // this safe to call from every writer that exists today.
    writeJson('[{"id":"a","label"');
    await store.save(store.load());
    expect(preserved(), ['7a358f4d']);
  });

  test('two different unreadable states each keep their own bytes', () async {
    writeJson('[{"id":"a","label"');
    await store.save(store.load());
    writeJson('{"destinations":"not a list"}');
    await store.save(store.load());
    expect(preserved(), ['61e49f1a', '7a358f4d']);
    // The names are not the property; the two payloads are. A timestamp would
    // have put both saves in one second and let the skip guard swallow the state
    // that mattered.
    expect(
      File('${file.path}.unreadable-7a358f4d').readAsStringSync(),
      '[{"id":"a","label"',
    );
    expect(
      File('${file.path}.unreadable-61e49f1a').readAsStringSync(),
      '{"destinations":"not a list"}',
    );
  });

  test('a readable file is written without leaving a copy of anything', () async {
    // D2 must not turn every save into a file-multiplying operation. The copy is
    // for bytes the app could not read, and for nothing else — including the
    // ordinary second save of a healthy file.
    await store.save(const [
      CloudDestination(
        id: 'a',
        label: 'One',
        url: 'https://a.example/dav',
        user: 'u-a',
        folder: 'localbudget',
      ),
    ]);
    await store.save(store.load());
    expect(preserved(), isEmpty);
    expect(
      tmp.listSync().map((e) => e.path).toList(),
      [file.path],
      reason: 'a healthy save must leave the directory exactly as it was',
    );
  });

  test(
    'a 0-byte config file is unreadable, and its copy carries the empty-input hash',
    () async {
      // The half-written file of every horror story, reached here by something
      // outside the app — our own writes cannot produce it since #100 moved to
      // write-and-rename. `""` is not valid JSON, so it is a whole-file failure,
      // and the name it gets is FNV-1a's published empty-input vector. That is
      // the discriminator pinned against the reference implementation through
      // the store, which is the only route a private function allows.
      writeJson('');
      expect(store.read().fileUnreadable, isTrue);
      await store.save(store.load());
      expect(preserved(), ['811c9dc5']);
      expect(
        File('${file.path}.unreadable-811c9dc5').readAsBytesSync(),
        isEmpty,
      );
    },
  );

  test(
    'a file the OS refuses to read is still written, as before #105 (D, gated)',
    () async {
      // #105 gave `save` a read. So "the read fails at the OS level" is a state
      // this fix has to have an opinion about, and the opinion is: a save that used
      // to work must not start throwing. Deciding that state differently is option
      // D, gated on an error sentence — so the carry falls back to "nothing to
      // carry": before #105 a save never read this file, so it wrote over states
      // it could not read either.
      writeJson('[${_obj('a', 'One')}]');
      Process.runSync('chmod', ['000', file.path]);
      try {
        try {
          file.readAsBytesSync();
          // A runner whose uid ignores permission bits cannot produce this state;
          // say so rather than assert a shape the file never took.
          markTestSkipped('chmod 000 did not deny the read (uid 0?)');
          return;
        } on FileSystemException {
          // The state under test.
        }
        await store.save(const [
          CloudDestination(
            id: 'a',
            label: 'One',
            url: 'https://a.example/dav',
            user: 'u-a',
            folder: 'localbudget',
          ),
        ]);
        final after = store.read();
        expect(after.destinations.map((d) => d.id), ['a']);
        expect(after.fileUnreadable, isFalse);
        // Nothing was carried: the fallback reported "cannot inspect", and the
        // file is now exactly the incoming list. Whether the fallback ran is also
        // in its debugPrint; a file this unreadable cannot be inspected by the
        // test either, so the element count is the assertion available here.
        expect(fileElements().length, 1);
        // And D2 preserved nothing, which is the honest half of this state: the
        // bytes were never readable, so there was nothing to copy. The save still
        // succeeded, as it must.
        expect(preserved(), isEmpty);
      } finally {
        Process.runSync('chmod', ['644', file.path]);
      }
    },
  );

  test(
    'a file the OS refuses to read answers fileUnreadable instead of throwing',
    () async {
      // `read()` used to let the FileSystemException escape into the
      // screen's initializer, crashing the widget that owed the user an
      // explanation. An OS-level refusal is the same claim as the
      // whole-file case — the bytes cannot be split into elements — so
      // `read` now answers that shape, with no count and no copy claim.
      writeJson('[${_obj('a', 'One')}]');
      Process.runSync('chmod', ['000', file.path]);
      try {
        try {
          file.readAsBytesSync();
          // A runner whose uid ignores permission bits cannot produce
          // this state; say so rather than assert a shape the file
          // never took.
          markTestSkipped('chmod 000 did not deny the read (uid 0?)');
          return;
        } on FileSystemException {
          // The state under test.
        }
        final read = store.read();
        expect(read.fileUnreadable, isTrue);
        expect(read.destinations, isEmpty);
        expect(read.unreadableCount, 0);
        expect(read.unreadableCopyKept, isFalse);
      } finally {
        Process.runSync('chmod', ['644', file.path]);
      }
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

  /// The banner's own text, and nothing else on the screen — so an assertion
  /// about a number in the notice means a number the *notice* claimed.
  String notice(WidgetTester tester) => tester
      .widgetList<Text>(
        find.descendant(
          of: find.byKey(const Key('unreadable-dest-banner')),
          matching: find.byType(Text),
        ),
      )
      .map((t) => t.data ?? '')
      .join(' ');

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

  testWidgets('two skipped records go plural and name neither', (tester) async {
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

  testWidgets('a file that failed as a whole says the count-free sentence', (
    tester,
  ) async {
    // The silence this test used to pin is #108 C's target: a blind app that
    // rendered the "set up your first destination" state in front of a file
    // full of destinations it could not read. What replaces the silence is a
    // sentence with no number in it, because these bytes cannot say how many
    // destinations they held.
    writeJson('{not json at all');
    await pumpScreen(tester);
    expect(find.byKey(const Key('unreadable-dest-banner')), findsOneWidget);
    expect(
      notice(tester),
      'The file your saved destinations live in couldn’t be read, '
      'so none are listed. Nothing was changed on your server.',
    );
    expect(notice(tester), isNot(matches(RegExp(r'\d'))));
  });

  testWidgets('the copy clause appears when a copy of these bytes exists', (
    tester,
  ) async {
    writeJson('{not json at all');
    // `save` is real file I/O and a `testWidgets` body runs in fake async:
    // awaited directly it never completes — measured, the first cut of this
    // test hung until the harness's 10-minute timeout. `runAsync` is the seam.
    await tester.runAsync(() => store.save(store.load())); // keeps a copy
    writeJson('{not json at all'); // and the same corruption comes back
    await pumpScreen(tester);
    expect(
      notice(tester),
      'The file your saved destinations live in couldn’t be read, '
      'so none are listed. Nothing was changed on your server. '
      'A copy of the unreadable file was kept next to it.',
    );
  });

  testWidgets('a copy of different bytes buys the notice no copy clause', (
    tester,
  ) async {
    // The case the sentence would get wrong if it guessed: a copy is on disk,
    // and it is not a copy of what is in front of the app now. Saying "a copy
    // was kept" here would send a person to a file holding something else.
    writeJson('{not json at all');
    await tester.runAsync(() => store.save(store.load()));
    writeJson('[{"id":"a","label"');
    await pumpScreen(tester);
    expect(find.byKey(const Key('unreadable-dest-banner')), findsOneWidget);
    expect(notice(tester), isNot(contains('copy')));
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
    (tester) async {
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
