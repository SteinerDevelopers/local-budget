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

// The #87 repair: what it may rewrite, what it must refuse, and the guarantees
// that hold when it does write. The fixtures are the issue's own figures —
// ¥1,000 at 155 JPY/USD stored 6 where the writer stores 645, and KD 2.500 at
// 3.226 stored 8065 where the writer stores 807 (an exact-half double: the
// repaired row must be byte-identical to what `addTransaction` would have
// written, so this pins the association, not just the magnitude).
//
// The population a real device can present is era-less, and no writer produces
// an era-known victim (see the census doc); the era-known fixtures below are
// hand-crafted on purpose. They are what keeps the classifier honest if a
// writer ever regresses — which is the same reason the census counts them.

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:core/core.dart' show Currency, Money, TransactionSource;
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('fx_repair'));
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Writes a ledger file the way the app leaves one, then closes it so the
  /// repair sees the same bytes a pulled device database presents.
  Future<String> ledger(
    List<Row> rows, {
    String baseCurrency = 'USD',
    bool writeBaseSetting = true,
  }) async {
    final path = '${tmp.path}/localbudget.sqlite';
    final db = AppDatabase.openFile(path);
    await db
        .into(db.accounts)
        .insert(
          AccountsCompanion(
            name: const Value('Cash'),
            currencyCode: Value(baseCurrency),
            createdAtMs: const Value(1700000000000),
          ),
        );
    if (writeBaseSetting) {
      await db
          .into(db.settings)
          .insert(
            SettingsCompanion(
              key: const Value('base_currency'),
              value: Value(baseCurrency),
            ),
          );
    }
    for (final r in rows) {
      await db
          .into(db.transactions)
          .insert(
            TransactionsCompanion(
              accountId: const Value(1),
              dateDays: const Value(20000),
              amountMinor: Value(r.amountMinor),
              currencyCode: Value(r.currency),
              source: const Value(TransactionSource.manual),
              fxRate: r.fxRate == null ? const Value.absent() : Value(r.fxRate),
              baseAmountMinor: r.baseAmountMinor == null
                  ? const Value.absent()
                  : Value(r.baseAmountMinor),
              baseCurrencyCode: r.era == null
                  ? const Value.absent()
                  : Value(r.era),
              baseAmountPrev: r.baseAmountPrev == null
                  ? const Value.absent()
                  : Value(r.baseAmountPrev),
            ),
          );
    }
    await db.close();
    return path;
  }

  /// The shipped defect's expression: rate applied without the minor scale.
  int unscaled(int amountMinor, double rate) => (amountMinor * rate).round();

  /// Today's writer — the authority for what a repaired row must equal.
  int writer(
    int amountMinor, {
    required String from,
    required String to,
    required double rate,
  }) => Money.convertMinorUnits(
    amountMinor,
    from: Currency.resolve(from),
    to: Currency.resolve(to),
    rate: rate,
  );

  /// Read a row straight off the file, bypassing drift, so an assertion is
  /// about the bytes rather than about a mapping layer.
  List<Map<String, Object?>> rawRows(String path, {String where = '1=1'}) {
    final db = sqlite3.open(path, mode: OpenMode.readOnly);
    try {
      return db.select(
        'SELECT id, amount_minor, fx_rate, base_amount_minor, base_amount_prev,'
        ' base_currency_code FROM transactions WHERE $where ORDER BY id',
      );
    } finally {
      db.dispose();
    }
  }

  /// Simulate a write landing after the plan was read — the case the digest
  /// check exists for, and the only way a single-process suite can drive it.
  void mutate(String path, {required int id, required int baseAmountMinor}) {
    final db = sqlite3.open(path);
    try {
      db.execute(
        'UPDATE transactions SET base_amount_minor = ? WHERE id = ?',
        [baseAmountMinor, id],
      );
    } finally {
      db.dispose();
    }
  }

  List<File> backups() => tmp
      .listSync()
      .whereType<File>()
      .where((f) => f.path.contains('.pre-fx-repair-'))
      .toList();

  const jpyRate = 1 / 155;
  const kwdRate = 3.226;

  group('the plan names what it would rewrite', () {
    test(
      'the issue figure: ¥1,000 stored 6 is planned to 645, labelled ASSUMED',
      () async {
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
        ]);
        final plan = await FxRepair.plan(path);

        expect(plan.candidates, hasLength(1));
        final c = plan.candidates.single;
        expect(c.storedBaseMinor, 6);
        // The repaired figure is the writer's own number, produced by SQL:
        // this is the parity claim, not a magnitude approximation.
        expect(
          c.repairedBaseMinor,
          writer(1000, from: 'JPY', to: 'USD', rate: jpyRate),
        );
        expect(c.repairedBaseMinor, 645);
        expect(c.deltaMinor, 639);
        expect(
          c.scale,
          100.0,
          reason: 'minorUnitScale is pow10(USD)/pow10(JPY) = 100/1',
        );
        expect(c.eraKnown, isFalse, reason: 'no era: pre-v8 row');
        expect(c.baseCode, 'USD');
        expect(c.evidence, contains('ASSUMED'));
        expect(c.evidence, contains("today's base USD"));
        expect(plan.assumedCount, 1);
        expect(plan.provableCount, 0);
        // Read-only open, and the digest is the proof rather than the promise.
        expect(plan.unchanged, isTrue);
        expect(plan.reconciles, isTrue);
        expect(backups(), isEmpty, reason: 'planning copies nothing');
        expect(plan.formatPlan(), contains('ASSUMED'));
        expect(plan.formatPlan(), contains('--apply --confirm=REPAIR'));
      },
    );

    test(
      'the exact-half KD case repairs to 807, the association the writer uses',
      () async {
        // 3.226 * 0.1 is the double that makes 2500 * it exactly 806.5, so a
        // different grouping rounds to 806 and every repaired row would drift
        // from what addTransaction stores.
        expect(kwdRate * 0.1 * 2500, 806.5);
        final path = await ledger([
          const Row(
            amountMinor: 2500,
            currency: 'KWD',
            fxRate: kwdRate,
            baseAmountMinor: 8065,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        final c = plan.candidates.single;
        expect(c.storedBaseMinor, 8065);
        expect(c.repairedBaseMinor, 807);
        expect(
          c.repairedBaseMinor,
          writer(2500, from: 'KWD', to: 'USD', rate: kwdRate),
        );
      },
    );

    test('a row the fixed writer already priced is left alone', () async {
      final path = await ledger([
        Row(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: jpyRate,
          baseAmountMinor: writer(1000, from: 'JPY', to: 'USD', rate: jpyRate),
        ),
      ]);
      final plan = await FxRepair.plan(path);
      expect(plan.candidates, isEmpty);
      expect(plan.formatPlan(), contains('nothing to rewrite'));
    });

    test(
      'a same-minor-digit pair is excluded, and reported as an exclusion',
      () async {
        // EUR→USD at scale 1: the two identities are one expression, so a row
        // here is indistinguishable from a victim and already equals what the
        // writer would store. Rewriting it would be arithmetic theatre.
        const rate = 1.08;
        final path = await ledger([
          Row(
            amountMinor: 1234,
            currency: 'EUR',
            fxRate: rate,
            baseAmountMinor: unscaled(1234, rate),
          ),
        ]);
        final plan = await FxRepair.plan(path);
        expect(plan.candidates, isEmpty);
        expect(plan.sameDigitPriced, 1);
        expect(plan.formatPlan(), contains('same minor digits'));
      },
    );

    test('an era-known row disagreeing with its own era is PROVABLE', () async {
      // Hand-crafted: the writer inventory says production cannot make this
      // row. It exists so the classifier keeps distinguishing the two labels,
      // and so a regressed writer would meet PROVABLE rather than ASSUMED.
      final path = await ledger([
        const Row(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: jpyRate,
          baseAmountMinor: 6,
          era: 'USD',
        ),
      ]);
      final plan = await FxRepair.plan(path);
      final c = plan.candidates.single;
      expect(c.eraKnown, isTrue);
      expect(c.eraCode, 'USD');
      expect(
        c.baseCode,
        'USD',
        reason: 'the era names the base, no assumption',
      );
      expect(c.evidence, startsWith('PROVABLE'));
      expect(plan.provableCount, 1);
      expect(plan.assumedCount, 0);
    });

    test(
      'unpriced and invalid-rate rows are excluded and every row is accounted for',
      () async {
        const rate = 1.08;
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ), // candidate
          Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: writer(
              1000,
              from: 'JPY',
              to: 'USD',
              rate: jpyRate,
            ),
          ), // correct
          const Row(amountMinor: 500, currency: 'USD'), // never priced
          const Row(
            amountMinor: 700,
            currency: 'JPY',
            fxRate: 0,
            baseAmountMinor: 0,
          ), // fx_rate <= 0
          Row(
            amountMinor: 1234,
            currency: 'EUR',
            fxRate: rate,
            baseAmountMinor: unscaled(1234, rate),
          ), // same digits
        ]);
        final plan = await FxRepair.plan(path);
        expect(plan.totalRows, 5);
        expect(plan.invalidRateRows, 1);
        expect(plan.rowsWithoutSnapshot, 1);
        expect(plan.pricedRows, 3);
        expect(plan.sameDigitPriced, 1);
        expect(plan.count, 1);
        expect(plan.reconciles, isTrue, reason: 'nothing silently dropped');
      },
    );

    test(
      'with no base_currency setting the assumption is USD, and says so',
      () async {
        final path = await ledger(
          [
            const Row(
              amountMinor: 1000,
              currency: 'JPY',
              fxRate: jpyRate,
              baseAmountMinor: 6,
            ),
          ],
          writeBaseSetting: false,
        );
        final plan = await FxRepair.plan(path);
        expect(plan.currentBaseCode, 'USD', reason: "the app's own default");
        expect(plan.candidates.single.evidence, contains('USD'));
      },
    );

    test('a file that is not a ledger is refused, not guessed at', () async {
      final bogus = File(
        '${tmp.path}/bogus.txt',
      )..writeAsStringSync('hello');
      expect(
        () => FxRepair.plan(bogus.path),
        throwsA(
          isA<FxRepairException>().having(
            (e) => e.message,
            'message',
            contains('not a readable SQLite database'),
          ),
        ),
      );
      expect(
        () => FxRepair.plan('${tmp.path}/absent.sqlite'),
        throwsA(
          isA<FxRepairException>().having(
            (e) => e.message,
            'message',
            contains('no such database file'),
          ),
        ),
      );
    });

    test(
      'a negative amount rounds half away from zero, exactly like the writer',
      () async {
        // The same exact-half double on the other side of zero: SQLite's ROUND
        // and Money's _roundHalfAway both take -806.5 to -807, and a repaired
        // expense row has to match what the writer would have stored or the
        // month totals move by a minor unit nobody can explain.
        expect(-2500 * (kwdRate * 0.1), -806.5);
        final path = await ledger([
          const Row(
            amountMinor: -2500,
            currency: 'KWD',
            fxRate: kwdRate,
            baseAmountMinor: -8065,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        final c = plan.candidates.single;
        expect(c.storedBaseMinor, -8065);
        expect(c.repairedBaseMinor, -807);
        expect(
          c.repairedBaseMinor,
          writer(-2500, from: 'KWD', to: 'USD', rate: kwdRate),
        );
        expect(c.deltaMinor, 7258);
      },
    );
  });

  group('apply writes, or refuses without writing', () {
    test(
      'the planned row is rewritten with an undo trail and its era stamped',
      () async {
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
          Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: writer(
              1000,
              from: 'JPY',
              to: 'USD',
              rate: jpyRate,
            ),
          ),
        ]);
        final plan = await FxRepair.plan(path);
        expect(plan.count, 1);

        final done = await FxRepair.applyPlan(
          plan,
          confirm: FxRepair.confirmToken,
        );
        expect(done.rowsChanged, 1);
        expect(done.replanCount, 0, reason: 'idempotence, measured in-process');

        final rows = rawRows(path);
        expect(rows, hasLength(2));
        final repaired = rows.first;
        expect(repaired['base_amount_minor'], 645);
        expect(
          repaired['base_amount_prev'],
          6,
          reason: 'the pre-repair figure is the undo trail',
        );
        expect(
          repaired['base_currency_code'],
          'USD',
          reason: 'the value is now priced against a named base',
        );
        expect(rows[1]['id'], isNot(rows.first['id']));
        expect(rows[1]['base_amount_minor'], 645);
        expect(rows[1]['base_amount_prev'], isNull);

        expect(File(done.backupPath).existsSync(), isTrue);
        expect(
          done.sha256Backup,
          plan.sha256Before,
          reason: 'the copy is the old bytes',
        );
        expect(done.sha256AfterApply, isNot(plan.sha256Before));
        expect(done.formatReport(), contains('re-plan after apply : 0'));
      },
    );

    test('a second apply refuses, and nothing more is written', () async {
      final path = await ledger([
        const Row(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: jpyRate,
          baseAmountMinor: 6,
        ),
      ]);
      final plan = await FxRepair.plan(path);
      final done = await FxRepair.applyPlan(
        plan,
        confirm: FxRepair.confirmToken,
      );
      final after = await FxRepair.plan(path);
      expect(after.count, 0, reason: 'the second plan finds no work');

      final hash = after.sha256Before;
      expect(
        () => FxRepair.applyPlan(after, confirm: FxRepair.confirmToken),
        throwsA(
          isA<FxRepairException>().having(
            (e) => e.message,
            'message',
            contains('nothing to repair'),
          ),
        ),
      );
      expect((await FxRepair.plan(path)).sha256Before, hash);
      expect(backups(), hasLength(1), reason: 'the refused run copied nothing');
      expect(done.rowsChanged, 1);
    });

    test('a confirmation that is not the token writes nothing', () async {
      final path = await ledger([
        const Row(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: jpyRate,
          baseAmountMinor: 6,
        ),
      ]);
      final plan = await FxRepair.plan(path);
      for (final wrong in ['yes', 'repair', 'REPAIR ']) {
        expect(
          () => FxRepair.applyPlan(plan, confirm: wrong),
          throwsA(isA<FxRepairException>()),
          reason: '"$wrong" is not the token',
        );
      }
      expect((await FxRepair.plan(path)).sha256Before, plan.sha256Before);
      expect(backups(), isEmpty);
      expect(rawRows(path).single['base_amount_minor'], 6);
    });

    test(
      'a non-empty -wal means the ledger is open, so the run refuses',
      () async {
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        File('$path-wal').writeAsBytesSync(List.filled(64, 0x5a));
        expect(
          () => FxRepair.applyPlan(plan, confirm: FxRepair.confirmToken),
          throwsA(
            isA<FxRepairException>().having(
              (e) => e.message,
              'message',
              allOf(contains('-wal'), contains('has this ledger open')),
            ),
          ),
        );
        expect((await FxRepair.plan(path)).sha256Before, plan.sha256Before);
        expect(backups(), isEmpty);
      },
    );

    test(
      'a write that lands after the plan was read aborts the apply',
      () async {
        // The reviewed plan and the file on disk must be the same bytes: apply
        // may not silently re-plan and rewrite rows nobody adjudicated.
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        final id = plan.candidates.single.id;
        mutate(path, id: id, baseAmountMinor: 12345);

        expect(
          () => FxRepair.applyPlan(plan, confirm: FxRepair.confirmToken),
          throwsA(
            isA<FxRepairException>().having(
              (e) => e.message,
              'message',
              contains('changed after that plan was read'),
            ),
          ),
        );
        expect(backups(), isEmpty, reason: 'refused before the copy');
        expect(
          rawRows(path).single['base_amount_minor'],
          12345,
          reason: 'the external write survives',
        );
      },
    );

    test(
      'a manual re-price trail is never overwritten (COALESCE)',
      () async {
        // base_amount_prev already holds 999 from setManualRate; the repair
        // fills only empty trails, so the human undo still points at the human
        // value after the row is repaired.
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
            baseAmountPrev: 999,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        final done = await FxRepair.applyPlan(
          plan,
          confirm: FxRepair.confirmToken,
        );
        expect(done.rowsChanged, 1);
        final row = rawRows(path).single;
        expect(row['base_amount_minor'], 645);
        expect(row['base_amount_prev'], 999);
      },
    );

    test(
      'the report separates rows the one-UPDATE undo is exact for',
      () async {
        // Two victims: one never manually re-priced, one already holding a
        // manual predecessor. COALESCE keeps the 999, so
        // `SET base_amount_minor = base_amount_prev` would restore the WRONG
        // number on that row — the report has to name it as backup-only instead
        // of offering the statement that silently restores 999.
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
          const Row(
            amountMinor: 2500,
            currency: 'KWD',
            fxRate: kwdRate,
            baseAmountMinor: 8065,
            baseAmountPrev: 999,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        expect(plan.count, 2);
        expect(plan.candidates.map((c) => c.hadPrevBefore).toList(), [
          false,
          true,
        ]);
        expect(
          plan.formatPlan(),
          contains('base_amount_prev already holds a manual'),
        );

        final done = await FxRepair.applyPlan(
          plan,
          confirm: FxRepair.confirmToken,
        );
        final report = done.formatReport();
        // Row 1 is exact-undo (the statement is offered), row 2 is not: the two
        // lists name their ids, and only the exact list carries the SQL.
        expect(report, contains('1 row(s) — 1:'));
        expect(report, contains('1 row(s) — 2:'));
        expect(report, contains('UPDATE transactions SET base_amount_minor'));
        expect(report, contains('NOT the figure this repair replaced'));
        // The manual value survived, exactly as the report says.
        expect(rawRows(path, where: 'id = 2').single['base_amount_prev'], 999);
      },
    );

    test(
      'a plan that cannot account for every row is refused by the library',
      () async {
        // The CLI refuses on `unchanged` / `reconciles`; the library must too,
        // or a future in-process caller can apply a plan that quietly missed
        // rows. Built by lying about one field of a real plan.
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        FxRepairPlan copy({int? totalRows, String? sha256After}) =>
            FxRepairPlan(
              dbPath: plan.dbPath,
              currentBaseCode: plan.currentBaseCode,
              candidates: plan.candidates,
              pricedRows: plan.pricedRows,
              sameDigitPriced: plan.sameDigitPriced,
              rowsWithoutSnapshot: plan.rowsWithoutSnapshot,
              invalidRateRows: plan.invalidRateRows,
              totalRows: totalRows ?? plan.totalRows,
              sha256Before: plan.sha256Before,
              sha256After: sha256After ?? plan.sha256After,
            );

        final unseen = copy(totalRows: plan.totalRows + 1);
        expect(unseen.reconciles, isFalse);
        expect(
          () => FxRepair.applyPlan(unseen, confirm: FxRepair.confirmToken),
          throwsA(
            isA<FxRepairException>().having(
              (e) => e.message,
              'message',
              contains('must not write any of it'),
            ),
          ),
        );

        final dirty = copy(sha256After: '${plan.sha256Before}moved');
        expect(
          () => FxRepair.applyPlan(dirty, confirm: FxRepair.confirmToken),
          throwsA(
            isA<FxRepairException>().having(
              (e) => e.message,
              'message',
              contains('planning that plan modified'),
            ),
          ),
        );
        expect(backups(), isEmpty, reason: 'both refusals precede the copy');
        expect(rawRows(path).single['base_amount_minor'], 6);
      },
    );

    test(
      'repaired rows become provable, not assumed, on the next plan',
      () async {
        // The era stamp written by apply is what makes a later inspection
        // evidence-based: a second victim of a regressed writer would then be
        // classified PROVABLE instead of resting on today's base again.
        final path = await ledger([
          const Row(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: jpyRate,
            baseAmountMinor: 6,
          ),
        ]);
        final plan = await FxRepair.plan(path);
        await FxRepair.applyPlan(plan, confirm: FxRepair.confirmToken);
        final row = rawRows(path).single;
        expect(row['base_currency_code'], 'USD');
        // Cross-instrument check: the census reads the era the repair wrote, and
        // finds neither a provable nor an ambiguous population left behind.
        final census = await FxCensus.run(path);
        expect(census.provablyWrongEraKnown, 0);
        expect(census.ambiguousEraUnknown, 0);
        expect(census.eraUnknownRows, 0, reason: 'no row is era-less any more');
      },
    );
  });
}

/// One row as it would sit on disk. `era` is `base_currency_code`, null meaning
/// "no era recorded"; `baseAmountPrev` is what a manual re-price would have left.
class Row {
  const Row({
    required this.amountMinor,
    required this.currency,
    this.fxRate,
    this.baseAmountMinor,
    this.era,
    this.baseAmountPrev,
  });

  final int amountMinor;
  final String currency;
  final double? fxRate;
  final int? baseAmountMinor;
  final String? era;
  final int? baseAmountPrev;
}
