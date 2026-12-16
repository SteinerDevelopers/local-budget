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

import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/help/help_articles.dart';
import 'package:local_budget/undo_window.dart';

/// #72, and the drift that caused it. Help said "five seconds of Undo" in
/// two articles and in the About tour while three different bars ran four
/// (the archive bar's unset default), five and nine seconds; the sentence
/// and the widget lived in different files, so the merge that widened one
/// never touched the other.
///
/// `lib/undo_window.dart` makes the number one constant. This file is what
/// keeps it one: the copy is checked as *rendered strings*, and the bars are
/// checked as *source*, because a widget assertion only covers the bars some
/// test happens to open. The per-bar "this SnackBar's duration IS the
/// standard" assertions live with the bars themselves — `widget_test.dart`
/// (ledger swipe), `account_management_test.dart` (archive and delete) and
/// `category_delete_test.dart` (category delete) — where the bar is already
/// on screen.
///
/// Deliberate limit: an informational bar ("Saved", a refusal, an export
/// result) is NOT part of the standard and must not inherit it — holding a
/// status message on screen for nine seconds is its own nuisance. The
/// count below is the population of undo bars; a fifth `duration:
/// undoWindow` means a new undo bar (good, extend the widget pins) and a
/// literal duration on an Undo bar means the drift is back.
void main() {
  test('the standard is nine seconds (owner ruling, 2026-12-16)', () {
    expect(undoWindowSeconds, 9);
    expect(undoWindow, const Duration(seconds: 9));
  });

  test('every Help sentence that promises a window states the standard', () {
    // Matched on "Undo" plus "second", not on one phrase: an article that
    // promises the window as "for nine seconds" or "of Undo" must be caught
    // by the same rule. #72 began with sentences a narrower search was happy
    // to walk past.
    final claims = [
      for (final article in kHelpArticles)
        for (final paragraph in article.paragraphs)
          if (paragraph.contains('Undo') && paragraph.contains('second'))
            '${article.title}: $paragraph',
    ];
    // Two sentences made the claim when this guard was written; the
    // assertion covers whatever makes them now.
    expect(claims.length, greaterThanOrEqualTo(2));
    for (final claim in claims) {
      expect(claim, contains('$undoWindowSeconds seconds'));
    }
  });

  test('no Help article names some other window in words', () {
    // Words are how the stale number survives a numeric sweep: "five" is
    // invisible to a search for "5" and reads as prose forever after.
    final stale = RegExp(
      r'\b(?:one|two|three|four|five|six|seven|eight|ten) seconds\b',
    );
    for (final article in kHelpArticles) {
      for (final paragraph in article.paragraphs) {
        expect(
          stale.hasMatch(paragraph),
          isFalse,
          reason: '"${article.title}" names a duration in words: $paragraph',
        );
      }
    }
  });

  // The count lives in the assertion below and in its reason string, not in
  // this name: a number here rots the moment a fifth bar is added and someone
  // updates the count ten lines away (it did). The scan is the measurement;
  // the name only promises the measurement happens.
  test('every undo bar reads the constant; none hard-codes a window', () {
    // flutter test runs from the app/ package root; a wrong cwd is a hard
    // failure here, never a silently empty scan.
    final lib = Directory('lib');
    expect(
      lib.existsSync(),
      isTrue,
      reason: 'this guard scans lib/ — run it from the app/ package root',
    );

    var shared = 0;
    final offenders = <String>[];
    for (final entity in lib.listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final lines = entity.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        if (lines[i].contains('duration: undoWindow')) shared++;
        if (!lines[i].contains('duration: const Duration(')) continue;
        // A literal duration belongs to an Undo bar when a `SnackBar(`
        // opens above it and a `SnackBarAction` follows in the same bar.
        // The window is positional, not parsed: 40 lines covers the longest
        // SnackBar in lib/ (the account-delete bar, ~25 lines) with room for
        // a wrapped `content:` to grow before this guard needs a parser.
        final opening = lines.sublist(i > 40 ? i - 40 : 0, i).join('\n');
        final closing = lines
            .sublist(i, i + 40 > lines.length ? lines.length : i + 40)
            .join('\n');
        if (opening.contains('SnackBar(') &&
            closing.contains('SnackBarAction')) {
          offenders.add('${entity.path}:${i + 1}: ${lines[i].trim()}');
        }
      }
    }

    expect(
      offenders,
      isEmpty,
      reason:
          'an Undo bar carries its own number instead of undoWindow:\n'
          '${offenders.join('\n')}',
    );
    // ledger swipe · the ledger bar's own re-offer after a failed restore ·
    // account archive · account delete · category delete. A further bar is
    // welcome: add it to this count and pin its duration in the widget test
    // that opens it — that pairing is what makes the standard real rather
    // than merely declared.
    expect(
      shared,
      5,
      reason:
          'expected exactly the five undo bars to read undoWindow; the scan '
          'counted $shared.',
    );
  });
}
