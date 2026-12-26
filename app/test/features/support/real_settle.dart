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

// #104 — waiting on real file IO without betting a small number on it.
//
// What was measured. Two blocking jobs went red on the same widget test, on
// machines that were merely busy: `app-test` job 26460 (pipeline 1770, a
// docs-only diff) and `tz-dst-probe` job 26497 (pipeline 1771, blocking by
// owner ruling G2 (c)). Both printed the helper's own words — `waitReal timed
// out after 100 ticks (~1.5 s)` — while the production path was fine. The
// budget was `for (var i = 0; i < 100; i++)` around `pump(10 ms)` plus a real
// 5 ms delay: a count of slices, so a runner that takes twice as long gets the
// same ~1.5 s and loses. Two files held private copies of that loop with
// different counts (100 in `cloud_backup_test.dart`, 300 in
// `auto_backup_test.dart`), which is how one ceiling came to be 1.5 s and
// another 4.5 s for the same class of write.
//
// What changed. One shared helper, one ceiling, expressed as what it actually
// is — 20 s of real time. Against the loop that lost that is ~26×, not the 13×
// I first wrote here: measured with the regression scenario patched back onto
// the old loop, its 100 slices exhausted 760 ms after the stopwatch started
// (that span includes the save tap; the pumps are free, only the 5 ms delays
// are not), so the ~1.5 s its own comment claimed was an overstatement. The
// ceiling sits far under the watchdog a widget test actually gets, which is
// `defaultTestTimeout = Timeout(Duration(minutes: 10))` in the pinned
// flutter_test (binding.dart:2240, applied at widget_tester.dart:204) — not
// package:test's 30 s, which is what I had claimed in this file until the
// source contradicted me. Being under it is the point, and trusting it is not:
// probing the watchdog directly — a `testWidgets` awaiting a real 5-minute
// delay outside `runAsync` — produced no verdict in 12 minutes. A hung wait
// here may be ended by nothing but its own ceiling, which is precisely why the
// ceiling lives in the helper: it names its own step and write inventory
// instead of arriving as the generic "Test failed. See exception logs above"
// that the #69 and #79 digests had to reconstruct by hand.
//
// What did NOT change, and the honest scope of the other idea. The loop still
// pumps on every iteration, and that is not filler. A widget test runs in a
// fake-async zone: the continuations of the awaits the *widget* sits on are
// delivered only when that queue is flushed by a pump. The obvious upgrade —
// park on `Future.wait` over the tracked writes, so a slow runner costs no
// extra wall time — was tried and hung. With the delete-destination test
// instrumented it printed one iteration (`pending=1 started=2`) and no second
// one. That is one test, not a theorem: which zone the completing `.then` lands
// in depends on the zone active when `save` was called, so the mechanism is not
// asserted here beyond what was observed. The pump loop is kept because it is
// correct whichever way that falls out, not because the measurement covers
// every path. [WriteTracker] therefore stayed as an observer and a latency seam
// rather than something to park on: its counts turn a timeout message into a
// diagnosis (a hang with a write outstanding is a different bug from a hang
// with none), and [WriteTracker.writeLatency] gives the regression test a save
// that is slow on purpose instead of a test that hopes the runner is fast.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/cloud/cloud_config.dart';

/// The writes a widget has in flight, plus a seam to make them slow on purpose.
///
/// An observer, not a wait primitive: see the header for why a test cannot park
/// on these futures.
class WriteTracker {
  final List<Future<void>> _inflight = <Future<void>>[];
  int _started = 0;

  /// Extra real time every tracked write spends before it touches disk.
  /// Zero outside the #104 regression test.
  Duration writeLatency = Duration.zero;

  int get inflightCount => _inflight.length;

  int get startedCount => _started;

  /// Wraps one write so its lifetime is visible to a test.
  ///
  /// The caller must await what this returns — every `save` call site in lib/
  /// does (`cloud_hub.dart:105`, `cloud_hub.dart:118`, `auto_backup.dart:105`).
  /// This is an observer for a test, not a queue with its own error policy.
  Future<void> wrap(Future<void> Function() op) {
    final completer = Completer<void>();
    _inflight.add(completer.future);
    _started++;
    // `unawaited`: the chain below has no owner by design, it only records.
    // That makes one requirement load-bearing, so it is built rather than
    // assumed — its handlers cannot throw. A StateError from completing a
    // completed completer would escape into the zone as an unhandled async
    // error and surface on whichever test ran next, which is the cross-suite
    // misattribution #69 and #79 were filed against. Hence `isCompleted`.
    unawaited(
      Future<void>(() async {
        if (writeLatency > Duration.zero) {
          await Future<void>.delayed(writeLatency);
        }
        await op();
      }).then(
        (_) {
          _inflight.remove(completer.future);
          if (!completer.isCompleted) {
            completer.complete();
          }
        },
        onError: (Object error, StackTrace stack) {
          _inflight.remove(completer.future);
          if (!completer.isCompleted) {
            completer.completeError(error, stack);
          }
        },
      ),
    );
    return completer.future;
  }

  /// For a timeout message: a hang with writes outstanding is a different bug
  /// from a hang with none, and the difference is the next thing to look at.
  String describe() =>
      '${_inflight.length} write(s) outstanding of $_started started';
}

/// A `CloudConfigStore` that reports its saves to a [WriteTracker].
class TrackedCloudConfigStore extends CloudConfigStore {
  // The super constructor's parameter is the private `_file`, so the two names
  // can never match; `matching_super_parameters` and `use_super_parameters`
  // each demand the other form, and an info here fails `flutter analyze`.
  // ignore: matching_super_parameters
  TrackedCloudConfigStore(super.file, {required this.tracker});

  final WriteTracker tracker;

  @override
  Future<void> save(List<CloudDestination> destinations) {
    // `super` in a closure is not a thing, so take the tear-off first.
    final base = super.save;
    return tracker.wrap(() => base(destinations));
  }
}

/// Wait until [done] holds, inside [WidgetTester.runAsync] so real file IO
/// proceeds while fake time is pumped for the widget's own continuations.
///
/// [maxWait] is a wall-clock ceiling for a genuine hang, not a performance
/// budget: it sits far above what these writes measure (single-digit
/// milliseconds on an idle runner) precisely so a contended runner is not the
/// thing that fails a test.
///
/// [done] is polled, never signalled, and the ceiling is a wall clock rather
/// than a frame bound — so [done] has to become true by waiting alone. A
/// predicate whose truth needs something the pump loop cannot produce (an
/// external event, a timer fake time never reaches) will spend the whole
/// ceiling before failing. That failure still says which step it was and
/// whether a write was in flight, so the misdiagnosis costs a line, not an
/// afternoon.
///
/// The reporting is the second half of #104, and it is why this function is
/// `async` rather than a bare `runAsync` arrow. Measured 2026-12-25 with the
/// slow-write scenario: a `fail()` thrown *inside* `runAsync` is caught by the
/// binding ("The exception was caught asynchronously") and **does not stop the
/// test body**, which then runs its next assertion and throws a second error.
/// Measured both ways through `flutter test --reporter json`: with the throw
/// inside, this test's output ends with `Multiple exceptions (2) were detected
/// …`; with the throw here, one exception and no such line. An exception that
/// outlives the code that raised it is the shape that put #69's failure on
/// another suite's name in CI (job 26497), so removing the second one is the
/// fix that belongs in a helper. A predicate that throws is reported the same
/// way — once, with its own stack — rather than swallowed by the binding and
/// followed by a misleading assertion.
///
/// What this does NOT fix, stated so the next reader does not trust it
/// wrongly: the headline the JSON reporter attaches to a failing test stays
/// `Test failed. See exception logs above.` in both shapes — measured, in the
/// `error` event and in the converted JUnit `<error message=…>`. The step name
/// lands in that testcase's own output stream, not in the headline. Making the
/// headline carry the reason is the `fix/junit-print-events` lane (#79/#66); a
/// helper comment claiming otherwise would be selling a fix it did not make.
Future<void> settleReal(
  WidgetTester tester,
  WriteTracker tracker, {
  required Future<bool> Function() done,
  String? what,
  Duration maxWait = const Duration(seconds: 20),
}) async {
  Object? predicateError;
  StackTrace? predicateStack;
  var polls = 0;
  final settled = await tester.runAsync<bool>(() async {
    final deadline = DateTime.now().add(maxWait);
    while (true) {
      try {
        if (await done()) return true;
      } catch (error, stack) {
        predicateError = error;
        predicateStack = stack;
        return false;
      }
      polls++;
      await tester.pump(const Duration(milliseconds: 10));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (DateTime.now().isAfter(deadline)) return false;
    }
  });
  if (settled == true) return;
  // `runAsync` is typed `Future<T?>` but returns the callback's own value
  // (`return await callback()` — flutter_test binding.dart:3035 in the pinned
  // 3.47.9), so `false` is the miss and `true` the hit; the `== true` form
  // treats a hypothetical null as a failure rather than a pass, which is the
  // only direction worth failing in.
  final error = predicateError;
  if (error != null) {
    // The `??` is insurance, not a live path: recording an error without its
    // stack must not raise a second, wrong error while reporting the first.
    Error.throwWithStackTrace(error, predicateStack ?? StackTrace.current);
  }
  final completedInstead =
      tracker.inflightCount == 0 && tracker.startedCount > 0
      ? ' Nothing is in flight and at least one write completed, so this is not'
            ' a hung write: look at what that write produced, or at the widget error'
            ' path that swallowed it.'
      : '';
  fail(
    'settleReal gave up after ${maxWait.inMilliseconds} ms of real time '
    '($polls polls, ${tracker.describe()}): the condition was never '
    'met${what == null ? '.' : ' — step: $what.'}$completedInstead',
  );
}
