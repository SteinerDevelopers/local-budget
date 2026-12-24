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

// package:test JSON stream -> JUnit XML, because GitLab's test report widget
// speaks JUnit and neither `dart test` nor `flutter test` prints it. No
// dependency, no plugin, testable on the host — the converter is a program,
// not a prayer (same rule as lcov_to_cobertura.dart, its coverage sibling).
//
//   dart ../ci/dart_json_to_junit.dart test-report.json junit.xml
//
// It is a REPORTER, not a gate: it exits 0 even when tests failed, because
// the job's verdict is the exit code of the test command itself. It exits 2
// only when it could not do its own job (missing or unparseable input).
//
// The house's `--reporter compact` output is human, and JSON is not. To keep
// the trace readable the converter prints the JUNIT: verdict line and, for
// every failed test, its name, its error body, and the top of its stack.
import 'dart:convert';
import 'dart:io';

// Why the body reaches the trace at all (#66). This GitLab is CE 19.5.3, and
// `GET /projects/:id/jobs/:job_id/test_report` answers **404** on CE (measured
// in #66): the test tab stays empty on a red job and `junit.xml` is an
// artifact nobody opens from the failure page. The trace is therefore the only
// surface where a failure is readable by a human — which made the old shape
// (name + first error line) useless for the flake we were chasing: line one
// was `Exception: waitReal timed out after 100 ticks`, and everything that
// says *why* — the pending timers, the widget subtree — lived below it and
// never reached anyone.
//
// Clipped on purpose, and the shape is stated exactly rather than gestured at:
// a failure prints one name line, one error line of at most [traceBodyChars]
// characters, and at most [traceStackFrames] stack lines of at most
// [traceFrameChars] each — eight lines worst case, against the 40-60 an
// unbounded dump runs to, because ten unbounded failures in one suite bury
// the `JUNIT:` verdict line the job is graded on. The `… (+N …)` counts are
// taken on the collapsed string, so they report how much *readable* text was
// left out; the complete body and stack stay in `junit.xml` and in the JSON
// report artifact.
const int traceBodyChars = 400;
const int traceStackFrames = 6;
const int traceFrameChars = 200;

// ANSI/CSI sequences and the stray C0 controls. `esc()` already strips these
// for the XML; the trace needs the same treatment because GitLab renders the
// raw bytes — an escape a test emitted arrives as literal `ESC[31m` noise
// sitting between the words someone is trying to read. Tab and newline are
// kept: they are structure, not noise.
final RegExp _traceNoise = RegExp(
  r'\x1B\[[0-9;?]*[ -/]*[@-~]|[\x00-\x08\x0B\x0C\x0E-\x1F]',
);

String _printable(String s) => s.replaceAll(_traceNoise, '');

/// Collapse to one line and clip to [traceBodyChars], counting the cut so the
/// reader knows they are looking at a window and where the rest lives.
String clipForTrace(String s) {
  final one = _printable(s).trim().replaceAll(RegExp(r'\s*\n\s*'), ' | ');
  if (one.length <= traceBodyChars) return one;
  return '${one.substring(0, traceBodyChars)}'
      ' … (+${one.length - traceBodyChars} chars in junit.xml)';
}

/// Stack frames keep one-per-line: `#3 Foo.bar (file.dart:41)` reads as a
/// call chain, and joining frames with ` | ` the way the prose body is joined
/// turns the only thing that says *where* into a paragraph. Leading frame
/// numbering is preserved for the same reason.
List<String> clipStackForTrace(String s) {
  final frames = _printable(s)
      .split('\n')
      .where((l) => l.trim().isNotEmpty)
      .toList();
  final shown = frames.take(traceStackFrames).map((l) {
    final t = l.trimRight();
    return t.length <= traceFrameChars
        ? t
        : '${t.substring(0, traceFrameChars)} …';
  }).toList();
  if (frames.length > shown.length) {
    shown.add('… (+${frames.length - shown.length} frames in junit.xml)');
  }
  return shown;
}

/// The same window as [clipForTrace] taken from the END of the text. A
/// teardown failure dumps its reason after whatever the app printed during the
/// test, so a head-only window on the console shows earlier chatter and hides
/// the one line that says why the runner turned red.
String clipTailForTrace(String s) {
  final one = _printable(s).trim().replaceAll(RegExp(r'\s*\n\s*'), ' | ');
  if (one.length <= traceBodyChars) return one;
  return '… (+${one.length - traceBodyChars} earlier chars in junit.xml) '
      '${one.substring(one.length - traceBodyChars)}';
}

/// Cap on the console text kept per test. A teardown dump is a few hundred
/// lines at worst and a chatty test must not grow this converter's memory with
/// output nobody reads; the tail is kept because that is where the dump lands.
const int consoleCapChars = 12000;

class Case {
  Case(this.name, this.suite);
  String name;
  String suite;
  double seconds = 0;
  String result = 'success'; // success | failure | error
  bool skipped = false;
  bool hidden = false;
  String error = '';
  String stack = '';

  /// What the test printed. The JSON reporter carries console output as
  /// `print` events, and for the failures this repo keeps hitting that is the
  /// ONLY place the real exception exists: when `flutter_test` fails a test at
  /// teardown it throws its own failure reading "Test failed. See exception
  /// logs above." and dumps the actual FlutterError as print output. Until
  /// #69 that event type was parsed by nobody here, so the dump was discarded
  /// and the red was unattributable by construction — in the trace and in
  /// junit.xml alike.
  String console = '';
}

String esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;')
    // Control characters are illegal in XML 1.0; ANSI strips and bell among
    // them sneak in through stack traces.
    .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');

void main(List<String> args) {
  final input = File(args.isNotEmpty ? args[0] : 'test-report.json');
  final output = File(args.length > 1 ? args[1] : 'junit.xml');
  if (!input.existsSync()) {
    stderr.writeln('no test report at ${input.path}');
    exit(2);
  }

  final suites = <int, String>{}; // suiteID -> suite path
  final cases = <int, Case>{}; // testID -> case
  final order = <int>[]; // testIDs in first-seen order, for stable output
  final started = <int, double>{}; // testID -> stream clock at testStart, ms
  var totalSeconds = 0.0;
  var sawEvent = false;
  // Print events that arrived with no test to own them; see the `print` case.
  var orphanPrints = 0;

  for (final raw in input.readAsLinesSync()) {
    final line = raw.trim();
    if (line.isEmpty || !line.startsWith('{')) continue;
    Map<String, dynamic> ev;
    try {
      final decoded = jsonDecode(line);
      if (decoded is! Map<String, dynamic>) continue;
      ev = decoded;
    } on FormatException {
      continue; // preamble or a wrapped line; the stream is line-delimited
    }
    sawEvent = true;
    switch (ev['type']) {
      case 'suite':
        final s = ev['suite'] as Map<String, dynamic>?;
        if (s != null) suites[s['id'] as int] = '${s['path']}';
        break;
      case 'testStart':
        final t = ev['test'] as Map<String, dynamic>?;
        if (t == null) break;
        final id = t['id'] as int;
        final suiteId = t['suiteID'] as int?;
        final c = Case('${t['name']}', suites[suiteId] ?? 'unknown');
        cases[id] = c;
        order.add(id);
        started[id] = (ev['time'] as num? ?? 0).toDouble();
        break;
      case 'error':
        final c = cases[ev['testID'] as int?];
        if (c == null) break;
        // A test can emit several error events: the assertion failure, then
        // runner noise like "This test failed after it had already
        // completed." Keep them all — the last one used to overwrite the
        // real exception, which is how an errored test could end up with no
        // exception text at all.
        final msg = '${ev['error'] ?? ''}'.trimRight();
        if (msg.isNotEmpty) {
          c.error = c.error.isEmpty ? msg : '${c.error}\n$msg';
        }
        final st = '${ev['stackTrace'] ?? ''}'.trimRight();
        if (st.isNotEmpty) {
          c.stack = c.stack.isEmpty ? st : '${c.stack}\n$st';
        }
        break;
      case 'print':
        final c = cases[ev['testID'] as int?];
        if (c == null) {
          // A print with no case to hang it on (no testID, or one that never
          // came through testStart). Counting the loss matters: a red that can
          // say "a dump existed and there was nowhere to put it" is a separate
          // diagnosis from one that says "the test printed nothing".
          orphanPrints++;
          break;
        }
        // The reporter's field is `message`, NOT `value` — measured on a real
        // repro stream (a contended `flutter test --reporter json` of the cloud
        // suite): 138 print events, every one of them carrying its text in
        // `message` and nothing in `value`. Reading `value` here would collect
        // 12 kB of newlines and still lose the exception.
        final v = '${ev['message'] ?? ev['value'] ?? ''}';
        if (v.isNotEmpty) {
          c.console = '${c.console}$v\n';
          if (c.console.length > consoleCapChars) {
            c.console =
                '… (first ${c.console.length - consoleCapChars} chars dropped)'
                '${c.console.substring(c.console.length - consoleCapChars)}';
          }
        }
        break;
      case 'testDone':
        final id = ev['testID'] as int;
        final c = cases[id];
        if (c == null) break;
        c.result = '${ev['result'] ?? 'success'}';
        c.skipped = ev['skipped'] == true;
        // Group containers arrive as hidden tests that own no assertion;
        // counting them would inflate every suite.
        c.hidden = ev['hidden'] == true;
        final t0 = started[id];
        if (t0 != null) {
          // Duration comes from the stream's own clock, not from reading the
          // file: replaying a saved report would otherwise time every case at
          // 0.000s and the test widget would have nothing to sort by.
          final t1 = (ev['time'] as num? ?? t0).toDouble();
          c.seconds = (t1 - t0) / 1000.0;
        }
        break;
      case 'done':
        totalSeconds = (ev['time'] as num? ?? 0).toDouble() / 1000.0;
        break;
    }
  }

  if (!sawEvent) {
    stderr.writeln('no JSON events found in ${input.path} — wrong reporter?');
    exit(2);
  }

  final real = order.map((i) => cases[i]!).where((c) => !c.hidden).toList();
  final bySuite = <String, List<Case>>{};
  for (final c in real) {
    bySuite.putIfAbsent(c.suite, () => <Case>[]).add(c);
  }

  final failures = real.where((c) => c.result == 'failure').length;
  final errors = real.where((c) => c.result == 'error').length;
  final skipped = real.where((c) => c.skipped).length;
  final elapsed = totalSeconds > 0
      ? totalSeconds
      : real.fold<double>(0, (a, c) => a + c.seconds);

  final b = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
    ..writeln(
      '<testsuites name="dart test" tests="${real.length}" '
      'failures="$failures" errors="$errors" skipped="$skipped" '
      'time="${elapsed.toStringAsFixed(3)}">',
    );
  bySuite.forEach((suite, list) {
    final f = list.where((c) => c.result == 'failure').length;
    final e = list.where((c) => c.result == 'error').length;
    final s = list.where((c) => c.skipped).length;
    final t = list.fold<double>(0, (a, c) => a + c.seconds);
    b.writeln(
      '  <testsuite name="${esc(suite)}" tests="${list.length}" '
      'failures="$f" errors="$e" skipped="$s" time="${t.toStringAsFixed(3)}" '
      'timestamp="${DateTime.now().toUtc().toIso8601String()}">',
    );
    for (final c in list) {
      final attrs =
          'name="${esc(c.name)}" classname="${esc(suite)}" '
          'time="${c.seconds.toStringAsFixed(3)}"';
      if (c.skipped) {
        b.writeln('    <testcase $attrs>\n      <skipped/>\n    </testcase>');
      } else if (c.result == 'failure' || c.result == 'error') {
        final tag = c.result == 'error' ? 'error' : 'failure';
        final first = c.error
            .split('\n')
            .firstWhere((l) => l.trim().isNotEmpty, orElse: () => c.name);
        b.writeln('    <testcase $attrs>');
        b.writeln(
          '      <$tag message="${esc(first.trim())}">${esc('${c.error}\n${c.stack}').trim()}</$tag>',
        );
        // The dump `flutter_test` printed instead of naming the failure goes
        // into the artifact, so the XML is no longer the place where the
        // exception stops existing.
        if (c.console.trim().isNotEmpty) {
          b.writeln('      <system-out>${esc(c.console.trim())}</system-out>');
        }
        b.writeln('    </testcase>');
      } else {
        b.writeln('    <testcase $attrs/>');
      }
    }
    b.writeln('  </testsuite>');
  });
  b.writeln('</testsuites>');

  output.parent.createSync(recursive: true);
  output.writeAsStringSync(b.toString());

  // Report-only verdict line, and the detail a reader of the trace needs.
  stdout.writeln(
    'JUNIT: ${real.length} tests, $failures failed, $errors errors, '
    '$skipped skipped -> ${output.path}',
  );
  for (final c in real.where((c) => c.result != 'success' && !c.skipped)) {
    // One block per failure — the suite path is on the name line because a red
    // job with three suites gives you nothing else to aim at from the trace.
    stdout.writeln('JUNIT-FAIL [${c.suite}] ${c.name}');
    if (c.error.trim().isNotEmpty) {
      stdout.writeln('  error: ${clipForTrace(c.error)}');
    } else {
      // The case #69 kept turning up as: the runner marked the test red and
      // emitted no error text at all. Naming that out loud is the diagnosis —
      // "the stream carried a failure and never said what" is a different
      // animal from a failure whose text exists and was clipped away.
      stdout.writeln(
        '  error: <none — the stream carried a failure with no error event>',
      );
    }
    for (final f in clipStackForTrace(c.stack)) {
      stdout.writeln('    $f');
    }
    if (c.console.trim().isNotEmpty) {
      // "See exception logs above." points at a log format that had nowhere
      // for this text: the runner printed the real exception and named none of
      // it in the event that decided the verdict. Both ends of what the test
      // printed go here — head and tail, because a teardown dump lands at the
      // tail — and the complete dump stays in junit.xml's <system-out>. That
      // is the difference between a red someone can diagnose and #69.
      final one = _printable(c.console)
          .trim()
          .replaceAll(RegExp(r'\s*\n\s*'), ' | ');
      stdout.writeln(
        one.length <= traceBodyChars
            ? '  console: $one'
            : '  console: ${clipForTrace(one)}\n'
                  '  console(tail): ${clipTailForTrace(one)}',
      );
    }
  }
  if (orphanPrints > 0) {
    // Said out loud so a reader of the trace knows the dumps shown below are
    // "everything that had an owner", not "everything the run printed".
    stdout.writeln(
      'JUNIT: $orphanPrints print event(s) carried no test this converter '
      'could match and were dropped.',
    );
  }
}
