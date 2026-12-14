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

// Shared plumbing for the §6 golden surface. Lives in test_goldens/ so the
// default `flutter test` (test/ only) never runs goldens locally — refs are
// CI-generated on the pinned Flutter (see .gitlab-ci.yml goldens jobs);
// rendering on the dev machine's SDK would produce false diffs.
//
// The image pins the rasterizer and loadRoboto() pins the glyphs. The third
// input — the date the fixtures are built from — is pinned by pinGoldenClock()
// through AppClock, so a ref means the same thing in January as in November.
// The environment-level alternative was measured and rejected: libfaketime
// froze `date` correctly and wedged the Dart toolchain in the CI image (see
// pinGoldenClock below).
import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/design/theme.dart';

/// Loads the exact Roboto TTFs that ship inside the Flutter SDK cache
/// (`bin/cache/artifacts/material_fonts`) under the family 'Roboto', which
/// the host themes below select explicitly. Determinism rationale: refs are
/// generated and compared inside the same pinned CI image, so the TTF bytes
/// and the rasterizer are identical in both runs; production Android text
/// *is* Roboto, so the goldens stay faithful.
Future<void> loadRoboto() async {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) {
    throw StateError(
      'FLUTTER_ROOT unset — goldens must run under `flutter test`',
    );
  }
  final loader = FontLoader('Roboto');
  for (final file in const [
    'Roboto-Light.ttf',
    'Roboto-Regular.ttf',
    'Roboto-Medium.ttf',
    'Roboto-Bold.ttf',
    'Roboto-Black.ttf',
  ]) {
    final bytes = File(
      '$root/bin/cache/artifacts/material_fonts/$file',
    ).readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();

  // Icons.* resolve to family 'MaterialIcons'; without this the glyphs are
  // tofu boxes in flutter_test.
  final icons = FontLoader('MaterialIcons');
  icons.addFont(
    File(
      '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    ).readAsBytes().then(ByteData.sublistView),
  );
  await icons.load();
}

/// Phone viewport every golden renders at (§6 pins the phone layout).
void usePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

ThemeData goldTheme(Brightness brightness) {
  final theme = brightness == Brightness.light
      ? AppTheme.light()
      : AppTheme.dark();
  return theme.copyWith(textTheme: theme.textTheme.apply(fontFamily: 'Roboto'));
}

/// The instant every golden ref is cut at: **2026-11-24 12:00 UTC**, the day
/// the first ref set was generated (f103406), so the pinned calendar is the one
/// the refs on disk already show rather than a new arbitrary date.
///
/// The pin fixes the date; it does not fix the **zone**, and the zone is an
/// input to these pixels too. Measured on 2026-12-14 with everything else
/// identical: the bills list rendered `Due Mon 5 Oct` / `Due Mon 1 Mar` /
/// `Due Wed 30 Jun` under `TZ=Etc/UTC` and `Due Sun 4 Oct` / `Due Sun 28 Feb` /
/// `Due Tue 29 Jun` under `TZ=Asia/Kathmandu`, and both `_testImage.png` files
/// differ by md5 — due dates round-trip through epoch-day storage, so a zone
/// east of UTC maps the same instant onto the previous calendar day. (An earlier
/// version of this comment argued that pinning local components made the renders
/// zone-independent; this measurement is the retraction of that claim.)
///
/// So the golden jobs pin `TZ: UTC` in `.gitlab-ci.yml`, which is what cuts and
/// compares refs against, and [pinGoldenClock] prints the zone the process
/// actually has — that line is the evidence, per run, that a ref and a
/// comparison were made on the same calendar.
final DateTime goldenNow = DateTime.utc(2026, 11, 24, 12);

/// Pin the render clock, then prove the pin from inside the process that paints.
///
/// A golden pixel is a function of the image, the fonts and THE DATE: the
/// fixtures in `golden_test.dart` are built from the clock and several headers
/// print that month, so unpinned refs carry the day they were cut. The refs
/// committed 2026-11-24 failed every pipeline from 1 December on — 12 screens,
/// on `main` as much as on a feature branch, with no widget touched — and the
/// drift is not only labels: the reports screen views the previous month, so
/// its header moved October → November and its Daily average moved $41.06 →
/// $42.43 on an unchanged $1,273.15 total (the divisor is days-in-month), and
/// the budgets screens carry relative copy ("Copy November's budgets").
///
/// Freezing the clock with libfaketime was tried first and MEASURED to fail:
/// both golden jobs sat at "loading golden_test.dart" for 22 minutes against a
/// ~4-minute baseline (jobs 12595/12596, pipeline 1166, commit cb6bd62) while
/// `faketime … date` printed the pinned instant correctly — the wrapper worked
/// and the Dart toolchain under it stopped making progress. A pin that hangs the
/// runner is not a pin; the seam has to be visible to the code, which is what
/// `AppClock` is. Playbook: docs/ci-cd.md, "The clock of a golden cannot be
/// frozen with LD_PRELOAD".
///
/// The check below is the second half of that lesson: an earlier version proved
/// the pin from the job's shell, which demonstrates the wrapper and says nothing
/// about the VM producing the pixels. This runs in the same isolate that paints,
/// so a green `goldens` job means the compared pixels came from [goldenNow].
void pinGoldenClock() {
  AppClock.pinForTest(goldenNow);
  if (!AppClock.isPinned || AppClock.now() != goldenNow) {
    throw StateError(
      'the golden render is not on the pinned clock: this isolate reads '
      '${AppClock.now().toIso8601String()} but refs are cut at '
      '${goldenNow.toIso8601String()} — every diff from here on would be a '
      'calendar artifact, not a code one',
    );
  }
  // The zone a ref set was cut in belongs on the record: the pin is in local
  // components so the calendar should not depend on it, but a difference that
  // does come from a zone has to be visible in the log that produced the refs
  // instead of being reconstructed weeks later. Report-only by design — a
  // golden job must not fail on an environment fact nobody measured yet.
  final off = DateTime.now().timeZoneOffset.abs();
  final zone =
      'UTC${DateTime.now().timeZoneOffset.isNegative ? '-' : '+'}'
      '${off.inHours.toString().padLeft(2, '0')}'
      ':${(off.inMinutes % 60).toString().padLeft(2, '0')}';
  // ignore: avoid_print
  print(
    'golden clock: pinned at ${goldenNow.toIso8601String()} (AppClock), '
    'process zone $zone — refs must be generated on this same instant and '
    'zone; changing either invalidates every ref by design',
  );
}

/// Standalone-widget host (TransactionRow, BalanceStrip, EmptyMonth).
/// The RepaintBoundary is what `matchesGoldenFile(finder)` uses to crop the
/// shot tightly to the subject instead of grabbing the whole viewport — and
/// because the crop only contains this subtree, it must paint its own
/// background (transparent crops preview as black).
Widget goldHost({required Brightness brightness, required Widget child}) {
  return MaterialApp(
    theme: goldTheme(Brightness.light),
    darkTheme: goldTheme(Brightness.dark),
    themeMode: brightness == Brightness.light
        ? ThemeMode.light
        : ThemeMode.dark,
    home: Builder(
      builder: (context) => Scaffold(
        body: RepaintBoundary(
          child: ColoredBox(
            color: Theme.of(context).colorScheme.surface,
            child: child,
          ),
        ),
      ),
    ),
  );
}

String modeName(Brightness brightness) => brightness.name; // light / dark
