// Steiner Budget — #103 on the device: the notice comes from the file the app
// actually reads.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Why this is in the e2e lane and not only in app-test.
// `app/test/features/cloud/cloud_config_notice_test.dart` proves the four states
// against `CloudConfigStore(File(systemTemp…))` and a hand-built `CloudHub`.
// That is the right home for the copy, the counting and the label rules, and it
// is not the same property as "the screen a person opens reads the file the app
// writes". The 2026-12-25 field walk on a Coosea SL219A (Android 14, kit
// 9974f4771) confirmed all four states render on hardware; what no host test can
// certify is the composition — that `path_provider`'s documents dir, the one
// production factory `cloudHubFor` (auto_backup.dart:38, called by
// main.dart:435 and by the §3.3 background isolate), and this screen all mean
// the same `cloud-destinations.json`. If those ever drift apart, every widget
// test keeps passing while the banner explains a file nobody reads.
//
// So this file uses the production factory over the real documents dir and adds
// nothing the host suite already holds: no copy catalogue, no label-rule matrix.
// Where it overlaps it overlaps by one assertion, on purpose, because that
// assertion is what a device can falsify and a host cannot.
//
// Why the screen is pumped rather than navigated to.
// The lane builds `--flavor free` (.gitlab-ci.yml:1627), where the Manage tile
// is gated `FeatureFlags.proTrio && widget.cloud != null`. A tap-driven walk
// would therefore either no-op behind an `if` and certify nothing, or fail for
// a reason that has nothing to do with #103. The flavor gate is the finding, not
// an obstacle: do not "fix" this into navigation.
//
// Why the file IO is synchronous.
// Only `getApplicationDocumentsDirectory()` needs the real event loop — it is a
// platform channel, so it goes through `tester.runAsync`. Every file call here
// is a `*Sync` variant, which dart:io runs inline and which therefore also works
// inside `addTearDown`, where `runAsync` would be a use of the tester after the
// test body has ended. Mixing the two is the classic way an integration
// fixture's cleanup never runs.
//
// Teardown law, paid for on the phone the same day: this suite can be played
// against a physical device (`flutter test integration_test -d <id>`), where
// that file may hold a real person's saved destinations. A fixture that deletes
// it to make a point is not a test, it is a loss. So a case borrows the file:
// whatever was there is held in memory and written back, and only a file the
// suite itself created is removed. `borrowFile` returns its own restore, and the
// last case exercises both branches of it — because CI only ever takes the
// "nothing was there" branch, and the unexercised branch is the one standing
// between this suite and someone's data.

// Cost to the lane, stated because the job runs under `timeout -s QUIT -k 30
// 1500` and has come close to that wall: no app boot, no database, no keystore,
// no navigation — six cases of synchronous writes and one pump each. On-device
// cover is worth seconds; cover that needs a cold app per case is a different
// trade and is not this file.

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:local_budget/features/cloud/auto_backup.dart';
import 'package:local_budget/features/cloud/cloud_backup_screen.dart';
import 'package:path_provider/path_provider.dart';

/// A record `CloudDestination.fromJson` rejects (`user` is a number, not a
/// String) while its `label` stays readable — the exact shape #103 is about.
const _badWithLabel =
    '{"id":"nas2","label":"Nas box","url":"https://user:hunter2@broken.example/dav","user":42,"folder":"localbudget"}';

/// Skipped with nothing usable to name it by, so the count sentence is the only
/// thing the person gets.
const _badNoLabel = '{"id":"nas3","url":"https://x.example/dav","user":42}';

String _obj(String id, String label) => jsonEncode({
  'id': id,
  'label': label,
  'url': 'https://$id.example/dav',
  'user': 'u-$id',
  'folder': 'localbudget',
});

const _bannerKey = Key('unreadable-dest-banner');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  /// The only step that needs the real event loop: `path_provider` is a channel.
  ///
  /// The null test is load-bearing, not defensive. `runAsync` is
  /// `Future<T?>` (flutter_test `binding.dart:1372`), and its documented
  /// behaviour at :1364-1366 is that *if the callback throws, the framework
  /// catches it, parks it in `takeException`, and completes with `null`*. So a
  /// refused permission or a missing documents dir arrives here as a null, and a
  /// test that carried on would write its fixture somewhere else and still be
  /// green. Turning it into a thrown StateError is the only way this suite fails
  /// loudly instead of certifying the wrong path.
  Future<Directory> docsDir(WidgetTester tester) async {
    final dir = await tester.runAsync(getApplicationDocumentsDirectory);
    if (dir == null) {
      throw StateError(
        'path_provider never answered — the channel threw and runAsync parked '
        'the error in takeException rather than returning it',
      );
    }
    return dir;
  }

  Future<File> storeFile(WidgetTester tester) async =>
      File('${(await docsDir(tester)).path}/cloud-destinations.json');

  /// Write [body] to the app's own store file and read it back: on a device a
  /// rejected write reports nothing, and every assertion that follows would then
  /// be about a file that was never there. `writeAsStringSync` closes the file,
  /// so the read-back is the whole of the verification — and it is the store's
  /// own later read that this makes trustworthy.
  Future<void> writeFixture(File f, String body) async {
    f.writeAsStringSync(body);
    expect(
      f.readAsStringSync(),
      body,
      reason: 'the fixture did not land at ${f.path}',
    );
  }

  /// Hold whatever the file was, restore it afterwards, and remove only a file
  /// this case created. Returns the restore so a test can run it inline too.
  ///
  /// The restore verifies its own result: a teardown whose write failed is the
  /// one failure mode this guard exists to prevent, and it is invisible unless
  /// the bytes are read back. An `addTearDown` that cannot fail loudly is not a
  /// guard, it is a hope.
  Future<Future<void> Function()> borrowFile(File f) async {
    final prior = f.existsSync() ? f.readAsBytesSync() : null;
    Future<void> restore() async {
      if (prior != null) {
        f.writeAsBytesSync(prior);
        expect(
          f.readAsBytesSync(),
          prior,
          reason: 'the borrowed cloud config was not restored at ${f.path}',
        );
      } else if (f.existsSync()) {
        f.deleteSync();
        expect(
          f.existsSync(),
          isFalse,
          reason: 'a fixture survived its own cleanup at ${f.path}',
        );
      }
    }

    addTearDown(restore);
    return restore;
  }

  /// Pump the screen over the production composition — the same
  /// `cloudHubFor(dir)` main.dart:435 builds. Not a test-shaped stand-in.
  Future<void> pumpScreen(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CloudBackupScreen(
          hub: cloudHubFor(await docsDir(tester)),
          // No db and no KDF: this suite is about a file being read, not about
          // crypto, and the fake keeps it off the keystore.
          buildBackup: (pw) async => Uint8List.fromList([1, 2, 3, 4]),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The banner's own sentence, read off the widget under its key — not off the
  /// page. A page-wide text scrape would let the app bar or the empty state
  /// satisfy an assertion about the banner, which is a test of the harness.
  String bannerText(WidgetTester tester) => tester
      .widget<Text>(
        find.descendant(
          of: find.byKey(_bannerKey),
          matching: find.byType(Text),
        ),
      )
      .data!;

  testWidgets('the production hub reads the file at the app’s own path', (
    tester,
  ) async {
    final dir = await docsDir(tester);
    final f = File('${dir.path}/cloud-destinations.json');
    await borrowFile(f);
    await writeFixture(f, '[${_obj('a', 'One')},$_badWithLabel]');

    // One `docsDir` round trip, one hub, one read. Comparing two path *strings*
    // derived from the same channel call would prove nothing, so the proof here
    // is behavioural: the production composition, handed the app's own
    // documents dir, sees the fixture this test wrote — one valid record and
    // the skip that explains the other.
    final r = cloudHubFor(dir).report();
    expect(r.destinations.map((d) => d.id), ['a']);
    expect(r.unreadableCount, 1);
    expect(r.onlyUnreadableLabel, 'Nas box');
    expect(r.fileUnreadable, isFalse);
  });

  testWidgets('one unreadable record names itself, on device', (tester) async {
    final f = await storeFile(tester);
    await borrowFile(f);
    await writeFixture(f, '[${_obj('a', 'One')},$_badWithLabel]');
    await pumpScreen(tester);

    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(
      bannerText(tester),
      '“Nas box” couldn’t be read, so it isn’t listed. '
      'Nothing was changed on your server.',
    );
    // The link the host suite structurally cannot make: the name on screen is
    // the name the production hub reports off the app's own file, read in this
    // same process. Without it the fixture and the banner are two readers that
    // merely happen to agree today.
    final report = cloudHubFor(await docsDir(tester)).report();
    expect(report.onlyUnreadableLabel, 'Nas box');
    expect(bannerText(tester), contains('“${report.onlyUnreadableLabel}”'));
    // The credentials the broken record carries must never reach the screen
    // (#100's leak rule, asserted here on the rendering side).
    expect(bannerText(tester), isNot(contains('hunter2')));
    expect(find.byKey(const Key('dest-a')), findsOneWidget);
  });

  testWidgets('two unreadable records count and name neither', (tester) async {
    final f = await storeFile(tester);
    await borrowFile(f);
    await writeFixture(f, '[$_badWithLabel,$_badNoLabel]');
    await pumpScreen(tester);

    expect(
      bannerText(tester),
      '2 saved destinations couldn’t be read, so they aren’t listed. '
      'Nothing was changed on your server.',
    );
    expect(bannerText(tester), isNot(contains('Nas box')));
    // The notice joins the empty state, it does not replace it. (The empty
    // state is a single Text carrying the whole paragraph, so it is matched by
    // content — an exact-match finder reads as "the empty state vanished".)
    expect(find.textContaining('Back up to storage you own'), findsOneWidget);
  });

  testWidgets('a whole file that will not decode says so, count-free', (
    tester,
  ) async {
    final f = await storeFile(tester);
    await borrowFile(f);
    // Run-unique unreadable bytes: a preserved copy is named by a hash
    // of its content, so a fixed fixture ('not json at all') could
    // collide with a copy a person preserved on this device for exactly
    // those bytes, and the copy clause would legitimately turn on. The
    // suffix makes the hash this run's own, without deleting a person's
    // files to make the assertion pass.
    final fixture = 'not json at all #${Random().nextInt(1 << 30)}';
    await writeFixture(f, fixture);
    await pumpScreen(tester);

    // The state #108 was filed for: unreadable as a *file*, so nothing could be
    // counted and the screen rendered a pristine install at someone who had
    // configured destinations years ago. The owner wrote the sentence for it
    // (ruling C, 2026-12-26). What stays on hardware is that the sentence is
    // what a person sees, that it carries no number the app cannot substantiate,
    // and that it claims no copy this run never preserved — no `save` happens in
    // this case, so the clause the store verifies has nothing to stand on.
    expect(find.byKey(_bannerKey), findsOneWidget);
    expect(
      bannerText(tester),
      'The file your saved destinations live in couldn’t be read, '
      'so none are listed. Nothing was changed on your server.',
    );
    expect(
      bannerText(tester),
      isNot(matches(RegExp(r'\d'))),
      reason: 'an unreadable file cannot be counted; the notice may not count',
    );
    expect(
      bannerText(tester),
      isNot(contains('copy')),
      reason: 'no save ran here, so a copy may not be promised',
    );
    // Recorded coupling, so a future red run here is diagnosed and not
    // re-derived: `borrowFile` guards the file it borrows, not the siblings
    // beside it, and a preserved copy is named by a hash of its content.
    // The fixture's random suffix is what keeps a pre-existing sibling
    // from colliding with this run's hash; if a sibling holding exactly
    // these bytes ever appears anyway, the clause above legitimately
    // turns on and this case goes red — correctly, because the banner
    // would then be telling the truth about a copy that exists.
    // Deleting stale siblings is not the fix on a device run: those
    // files are a person's, not fixture state.
    // The invitation stays beneath the notice, exactly as in the two-record case
    // above: a person can still add a destination to a file the app cannot read.
    // The silence was the defect, not the empty state.
    expect(find.textContaining('Back up to storage you own'), findsOneWidget);
    // The device-only half, and the reason this case earns a place on hardware:
    // this sentence is longer than the per-record one and longer still when the
    // copy clause rides on it, so Roboto's real metrics decide whether it fits.
    // A banner that cannot fit says so as a RenderFlex overflow through the
    // framework instead of clipping the reassurance off mid-word.
    expect(
      tester.takeException(),
      isNull,
      reason: 'the whole-file sentence did not fit the banner at real metrics',
    );
  });

  testWidgets('a wild label reaches the screen bounded and single-line', (
    tester,
  ) async {
    final f = await storeFile(tester);
    await borrowFile(f);
    // 345 code units with a bell, a newline and a tab inside: what a
    // hand-edited file, a synced file or a paste can carry. The bound belongs to
    // `cloud_config.dart`; what belongs to a device is that the rendered result
    // is one line, ends in the marker that says the name was cut, and carries no
    // control character into a text run.
    final wild =
        'Long-named destination ${String.fromCharCode(7)}x'
        '${String.fromCharCode(9)}${String.fromCharCode(10)}${'y' * 320}';
    await writeFixture(
      f,
      jsonEncode([
        {'id': 'z', 'label': wild, 'user': 42},
      ]),
    );
    await pumpScreen(tester);

    final text = bannerText(tester);
    final quoted = RegExp('\u201c(.*)\u201d').firstMatch(text);
    expect(quoted, isNotNull, reason: 'no quoted label in: $text');
    final label = quoted!.group(1)!;
    // `cloud_config.dart` bounds the name at `max = 80` code units plus the
    // ellipsis, and steps back one when the cut would split a surrogate pair —
    // so a cut label is 80 or 81 units, never a third thing. The exact
    // boundary and the surrogate rule are pinned once, in the host suite
    // (`cloud_config_notice_test.dart:210-248`); re-pinning 81 here would only
    // mean two files have to move when the bound moves. What a device can
    // falsify and a host cannot is that the rendered string stays inside the
    // ceiling, ends in the marker, and carries no control character into a run.
    expect(
      label.length,
      inInclusiveRange(80, 81),
      reason:
          'the bound is the banner contract: ${label.length} units rendered',
    );
    expect(
      label.runes.last,
      0x2026,
      reason: 'the cut must be marked, not silent',
    );
    expect(
      RegExp(
        '[\u0000-\u0008\u000b\u000c\u000e-\u001f\u2028\u2029]',
      ).hasMatch(label),
      isFalse,
      reason: 'a control character reached the rendered text',
    );
    expect(label, isNot(contains('\n')));
    // And the secret-shaped half of the same record still stays off screen.
    expect(text, isNot(contains('hunter2')));

    // The one property here that a host genuinely cannot certify. On the host
    // every glyph is a fixed box in the test font, so a long destination name
    // neither wraps nor overflows and a layout defect inside the banner is
    // invisible. On a phone Roboto's real metrics decide, and a banner that
    // cannot fit its sentence reports a RenderFlex overflow through the
    // framework. Reading the exception here turns that into a named failure at
    // the case that caused it instead of an opaque error at the end of the run.
    // (The 2026-12-25 walk measured 0 `RenderFlex overflowed` lines across
    // Manage, About and Cloud at 1555x720 on the SL219A — this is the cheap
    // standing version of that observation.)
    expect(
      tester.takeException(),
      isNull,
      reason:
          'a framework layout error was reported with the bounded label on screen',
    );
  });

  testWidgets('the borrowed file comes back, both branches', (tester) async {
    final f = await storeFile(tester);

    // Branch 1 — someone's destinations were already there. This is the branch
    // CI never takes and the one that stands between this suite and a person's
    // data, so it is created here rather than assumed.
    final theirs = '[${_obj('a', 'One')}]';
    f.writeAsStringSync(theirs);
    final restore = await borrowFile(f);
    await writeFixture(f, 'not json at all');
    await restore();
    expect(f.readAsStringSync(), theirs, reason: 'restore did not put it back');
    await restore();
    expect(f.readAsStringSync(), theirs, reason: 'restore is not idempotent');

    // Branch 2 — nothing was there, as on a fresh CI emulator: a case that made
    // a file must leave none behind.
    f.deleteSync();
    final restore2 = await borrowFile(f);
    await writeFixture(f, '[]');
    expect(f.existsSync(), isTrue);
    await restore2();
    expect(
      f.existsSync(),
      isFalse,
      reason:
          'cloud-destinations.json survived at ${f.path} — a fixture left on a '
          'device is state the next walk inherits and blames on the app',
    );
  });
}
