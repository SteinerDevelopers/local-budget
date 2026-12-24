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

// Finding AH (review 2026-12-12): the cold boot bounds its materialize pass;
// the warm-resume observer called it bare. On a locked or wedged store the
// resume held a future open indefinitely and the rejection escaped as an
// unhandled async error. These live in their own file on purpose: the service
// latches one pass at a time, and a deliberately wedged pass must not contaminate
// the other materialize tests' process.
import 'dart:async';

import 'package:data/data.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/bills/bills_service.dart';
import '../support/host_sqlite.dart';

/// A repository whose first read either never returns or throws the way a
/// locked database does — the two shapes a resume can meet.
class _StuckRepo extends LedgerRepository {
  _StuckRepo(super.db, {this.gate, this.rejects = false});

  final Completer<void>? gate;
  final bool rejects;

  @override
  Future<int?> billsLastMaterializeMs() async {
    if (rejects) throw StateError('database is locked');
    await gate!.future;
    return super.billsLastMaterializeMs();
  }
}

void main() {
  useHostSqliteLibrary();
  test('a wedged store does not hold the warm resume open (AH)', () async {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final gate = Completer<void>();
    final repo = _StuckRepo(db, gate: gate);

    // Without the bound this await never returns: the test would time out,
    // which is precisely the user-visible hang on a phone whose database is
    // locked by another isolate.
    final outcome = await materializeOnResume(
      repo,
      bound: const Duration(milliseconds: 30),
    );
    expect(outcome, isNull);

    // Let the abandoned pass finish so the service's one-pass latch clears
    // before the database goes away underneath it.
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });

  test('a pass the store rejects is swallowed, not thrown (AH)', () async {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final repo = _StuckRepo(db, rejects: true);

    // The old code let this rejection escape the observer entirely.
    expect(await materializeOnResume(repo), isNull);
  });

  test('a healthy resume still runs the pass', () async {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final repo = LedgerRepository(db);
    await repo.ensureDefaults();

    // Seed a due rule so the pass has real work: without this, rules.isEmpty
    // short-circuits and we only prove an empty outcome is non-null.
    final today = DateTime.now();
    final ruleId = await repo.addRule(
      name: 'Rent',
      amountMinor: 150000,
      currencyCode: 'USD',
      frequency: 'monthly',
      start: DateTime(today.year, today.month - 1),
      nextDue: today,
      dayOfMonth: today.day,
      notify: false,
    );

    final outcome = await materializeOnResume(repo);

    expect(outcome, isNotNull, reason: 'healthy resume must not return null');
    expect(
      outcome!.skipped,
      isFalse,
      reason: 'fresh db has no lastMaterializeMs — day-gate must miss',
    );
    expect(
      outcome.insertedRuleIds,
      [ruleId],
      reason: 'the due rule must be materialised as an as-if-manual insert',
    );

    // The pass writes lastMaterializeMs; a second resume on the same calendar
    // day should hit the day-gate and skip.
    final second = await materializeOnResume(repo);
    expect(second, isNotNull);
    expect(
      second!.skipped,
      isTrue,
      reason: 'same-day second resume hits the day-gate',
    );
  });
}
