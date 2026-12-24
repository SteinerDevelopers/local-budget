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

// The #87 census: which stored FX rows can be PROVED wrong from the bytes on
// disk, which can only be suspected, and which no query can separate at all.
// These fixtures are the two figures the issue itself measured — ¥1,000 at
// 1 USD = 155 JPY storing 6 instead of 645, and KD 2.500 storing 8065 instead
// of 806 — plus the same-minor-digits row that no expression can distinguish,
// which is the reason the ruling shipped an era column before any repair.

import 'dart:ffi' show DynamicLibrary;
import 'dart:io';

import 'package:core/core.dart' show Currency, Money, TransactionSource;
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('fx_census'));
  tearDown(() => tmp.deleteSync(recursive: true));

  /// Writes a ledger file the way the app leaves one, then closes it so the
  /// census opens the same bytes a pulled device database presents.
  Future<String> ledger(
    List<Tx> rows, {
    String baseCurrency = 'USD',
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
    await db
        .into(db.settings)
        .insert(
          SettingsCompanion(
            key: const Value('base_currency'),
            value: Value(baseCurrency),
          ),
        );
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
              // Absent rather than written null: omitted nullable columns land as
              // NULL, which is what a pre-fix device row actually looks like.
              fxRate: r.fxRate == null ? const Value.absent() : Value(r.fxRate),
              baseAmountMinor: r.baseAmountMinor == null
                  ? const Value.absent()
                  : Value(r.baseAmountMinor),
              baseCurrencyCode: r.era == null
                  ? const Value.absent()
                  : Value(r.era),
            ),
          );
    }
    await db.close();
    return path;
  }

  /// The old sweep's expression, for building the pre-fix bytes on disk.
  int unscaled(int amountMinor, double rate) => (amountMinor * rate).round();

  /// The writer's expression today — the authority the census must agree with.
  int scaled(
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

  FxCensusPair pairOf(FxCensus c, String quote, String? era) =>
      c.pairs.singleWhere(
        (p) => p.quoteCode == quote && p.baseCode == era,
      );

  group('the #87 census separates provable from suspected', () {
    test(
      "the issue's own figures: ¥1,000 stored 6 where 645 is correct",
      () async {
        // The legacy row carries the old formula's output; the second row is the
        // same conversion stamped by the fixed writer. Only the first is wrong.
        const rate = 1 / 155;
        expect(unscaled(1000, rate), 6, reason: 'the shipped defect');
        expect(scaled(1000, from: 'JPY', to: 'USD', rate: rate), 645);
        final path = await ledger([
          const Tx(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: rate,
            baseAmountMinor: 6,
            era: 'USD',
          ),
          const Tx(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: rate,
            baseAmountMinor: 645,
            era: 'USD',
          ),
        ]);
        final c = await FxCensus.run(path);
        final p = pairOf(c, 'JPY', 'USD');
        expect(p.priced, 2);
        expect(p.unscaledMatches, 1, reason: "only the defect's own output");
        expect(p.scaledMatches, 1);
        expect(p.provablyWrong, 1);
        expect(p.anomalous, 0);
        expect(c.provablyWrongEraKnown, 1);
        expect(c.formatReport(), contains('repairable: era recorded'));
      },
    );

    test(
      'KD 2.500 stored 8065 where the writer says 807 (three-digit quote)',
      () async {
        // #87's prose works this example out as 806. It is wrong by one minor
        // unit, measured rather than reasoned: `3.226 * 0.1` is
        // 0.322599999999999997868, and 2500 times that is the double exactly
        // equal to 806.5 (`== 806.5` is true), so both the writer's
        // _roundHalfAway and SQLite's ROUND take the half away from zero. The
        // figure a repair must reproduce is the writer's, because a repaired row
        // has to be byte-identical to what addTransaction would have stored — so
        // this pins 807 and proves the census's SQL agrees with Dart precisely
        // where the two could have disagreed.
        const rate = 3.226;
        expect(unscaled(2500, rate), 8065);
        expect(scaled(2500, from: 'KWD', to: 'USD', rate: rate), 807);
        final correct = scaled(2500, from: 'KWD', to: 'USD', rate: rate);
        final path = await ledger([
          const Tx(
            amountMinor: 2500,
            currency: 'KWD',
            fxRate: rate,
            baseAmountMinor: 8065,
            era: 'USD',
          ),
          Tx(
            amountMinor: 2500,
            currency: 'KWD',
            fxRate: rate,
            baseAmountMinor: correct,
            era: 'USD',
          ),
        ]);
        final c = await FxCensus.run(path);
        final p = pairOf(c, 'KWD', 'USD');
        expect(p.provablyWrong, 1);
        expect(p.scaledMatches, 1);
        expect(p.scale, 0.1);
      },
    );

    test(
      'a same-minor-digits pair cannot be separated and is not counted',
      () async {
        // EUR→USD: scale is 1, so the defect's expression and the writer's are
        // the same expression. This is the population the ruling refuses to touch
        // — reporting it as "wrong" would be the lie that damages correct rows.
        const rate = 1.08;
        final path = await ledger([
          Tx(
            amountMinor: 1234,
            currency: 'EUR',
            fxRate: rate,
            baseAmountMinor: unscaled(1234, rate),
            era: 'USD',
          ),
        ]);
        final c = await FxCensus.run(path);
        final p = pairOf(c, 'EUR', 'USD');
        expect(p.identitiesCoincide, isTrue);
        expect(p.unscaledMatches, 1);
        expect(p.scaledMatches, 1);
        expect(p.provablyWrong, 0);
        expect(c.provablyWrongEraKnown, 0);
        expect(
          c.formatReport(),
          contains('the two identities are one expression'),
        );
      },
    );

    test(
      'a pre-v8 row is suspected, never claimed — and the assumption is labelled',
      () async {
        const rate = 1 / 155;
        final path = await ledger([
          const Tx(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: rate,
            baseAmountMinor: 6,
          ),
        ]);
        final c = await FxCensus.run(path);
        final p = pairOf(c, 'JPY', null);
        expect(p.eraKnown, isFalse);
        expect(
          p.scaledMatches,
          isNull,
          reason: 'no era means no correct answer',
        );
        expect(p.provablyWrong, isNull);
        expect(p.hypotheticalBaseCode, 'USD');
        expect(p.hypotheticalWrong, 1);
        expect(c.eraUnknownRows, 1);
        final hypoLine = c
            .formatReport()
            .split('\n')
            .firstWhere((l) => l.contains('no era stored'));
        expect(
          hypoLine,
          contains('~1'),
          reason: 'an assumed count must not print as a measured one',
        );
        expect(c.ambiguousEraUnknown, 1);
        expect(c.hypotheticalWrongEraUnknown, 1);
        expect(c.provablyWrongEraKnown, 0);
        expect(
          c.formatReport(),
          allOf(
            contains('ASSUMPTION, not a measurement'),
            contains('no era stored'),
          ),
        );
      },
    );

    test(
      'a row from neither expression is reported, not explained away',
      () async {
        const rate = 1 / 155;
        final path = await ledger([
          const Tx(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: rate,
            baseAmountMinor: 700, // neither 6 nor 645
            era: 'USD',
          ),
        ]);
        final c = await FxCensus.run(path);
        final p = pairOf(c, 'JPY', 'USD');
        expect(p.unscaledMatches, 0);
        expect(p.scaledMatches, 0);
        expect(p.provablyWrong, 0);
        expect(p.anomalous, 1);
        expect(c.anomalousRows, 1);
      },
    );

    test('fx_rate <= 0 is excluded from every bucket and counted once', () async {
      // No writer produces this (fetchRate rejects it); if it is on disk it must
      // not pollute the census, because amount * 0 satisfies both identities.
      final path = await ledger([
        const Tx(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: 0,
          baseAmountMinor: 0,
          era: 'USD',
        ),
      ]);
      final c = await FxCensus.run(path);
      expect(c.invalidRateRows, 1);
      expect(c.pricedRows, 0);
      expect(c.pairs, isEmpty);
      expect(c.rowsWithoutSnapshot, 0);
    });

    test('every row of the table lands in exactly one class', () async {
      // The census's own denominator. A row that fell through all three classes
      // would leave every count above it silently incomplete, and an owner
      // scoping a repair from that number would scope it against part of a
      // ledger and never learn which part was missing.
      const rate = 1 / 155;
      final path = await ledger([
        const Tx(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: rate,
          baseAmountMinor: 6,
          era: 'USD',
        ), // priced, era recorded
        const Tx(
          amountMinor: 1000,
          currency: 'JPY',
          fxRate: rate,
          baseAmountMinor: 6,
        ), // priced, no era
        // no snapshot at all
        const Tx(amountMinor: 500, currency: 'USD', fxRate: null),
        const Tx(
          amountMinor: 500,
          currency: 'JPY',
          fxRate: 0,
          baseAmountMinor: 0,
          era: 'USD',
        ), // non-positive rate
      ]);
      final c = await FxCensus.run(path);
      expect(c.totalRows, 4);
      expect(c.pricedRows, 2);
      expect(c.rowsWithoutSnapshot, 1);
      expect(c.invalidRateRows, 1);
      expect(c.eraUnknownRows, 1);
      expect(c.reconciles, isTrue);
      expect(
        c.formatReport(),
        contains('reconciliation : priced 2 + no snapshot 1'),
      );
    });

    test(
      'rows with no snapshot are counted separately, not as victims',
      () async {
        final path = await ledger([
          const Tx(
            amountMinor: 500,
            currency: 'USD',
            fxRate: null,
          ),
          const Tx(
            amountMinor: 500,
            currency: 'JPY',
            fxRate: 1 / 155,
          ),
        ]);
        final c = await FxCensus.run(path);
        expect(c.rowsWithoutSnapshot, 2);
        expect(c.pricedRows, 0);
      },
    );
  });

  group('the census cannot write to a ledger', () {
    test(
      'the database file is byte-identical across a run, twice over',
      () async {
        const rate = 1 / 155;
        final path = await ledger([
          const Tx(
            amountMinor: 1000,
            currency: 'JPY',
            fxRate: rate,
            baseAmountMinor: 6,
            era: 'USD',
          ),
          const Tx(
            amountMinor: 500,
            currency: 'USD',
            fxRate: null,
          ),
        ]);
        final bytes = File(path).readAsBytesSync();
        final first = await FxCensus.run(path);
        final second = await FxCensus.run(path);
        expect(first.unchanged, isTrue);
        expect(second.unchanged, isTrue);
        expect(first.sha256Before, first.sha256After);
        expect(second.sha256Before, second.sha256After);
        // The digest claim checked against the bytes rather than trusted.
        expect(File(path).readAsBytesSync(), bytes);
        // And the rows themselves still carry the wrong figure: nothing was
        // "helpfully" repaired on the way past.
        expect(first.provablyWrongEraKnown, 1);
        expect(second.provablyWrongEraKnown, 1);
      },
    );

    test('a file that is not the ledger is refused, not reported on', () async {
      final notALedger = File('${tmp.path}/notes.txt')
        ..writeAsStringSync('not a database');
      expect(
        () => FxCensus.run(notALedger.path),
        throwsA(isA<FxCensusException>()),
      );
      expect(
        () => FxCensus.run('${tmp.path}/absent.sqlite'),
        throwsA(isA<FxCensusException>()),
      );
    });
  });
}

/// One priced row as it would sit on disk: `era` is
/// `transactions.base_currency_code`, null meaning "written before schema v8".
class Tx {
  const Tx({
    required this.amountMinor,
    required this.currency,
    required this.fxRate,
    this.baseAmountMinor,
    this.era,
  });

  final int amountMinor;
  final String currency;
  final double? fxRate;
  final int? baseAmountMinor;
  final String? era;
}
