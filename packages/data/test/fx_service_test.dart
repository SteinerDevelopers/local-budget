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

import 'dart:async';
import 'dart:ffi';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

/// §6 — the one network touch: mocked client only, tests never dial out.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final usd = Currency.resolve('USD');
  final eur = Currency.resolve('EUR');
  // The pair shapes that expose a missing minor-step ratio: JPY has no
  // minor digits, KWD has three. Both sit in `Currency.known` today.
  final jpy = Currency.resolve('JPY');
  final kwd = Currency.resolve('KWD');

  late AppDatabase db;
  late LedgerRepository repo;
  late int accountId;
  final now = DateTime.now();
  final today = FxService.dayKey(now);

  /// A [FxService] over a scripted HTTP layer; returns (service, calls).
  (FxService, List<http.Request>) fx(
    Future<http.Response> Function(http.Request) handler, {
    Duration budget = const Duration(seconds: 2),
  }) {
    final calls = <http.Request>[];
    final service = FxService(
      db,
      client: MockClient((req) async {
        calls.add(req);
        return handler(req);
      }),
      budget: budget,
    );
    return (service, calls);
  }

  http.Response ok(String quote, double rate) => http.Response(
    '{"base":"USD","date":"$today","rates":{"$quote":$rate}}',
    200,
  );

  setUp(() async {
    db = AppDatabase.inMemory();
    repo = LedgerRepository(db);
    accountId = await repo.createAccount(name: 'Checking', currencyCode: 'USD');
  });
  tearDown(() => db.close());

  group('keys', () {
    test('cache key embeds the day (which is the expiry)', () {
      final key = FxService.cacheKey('USD', 'EUR', DateTime.utc(2026, 11, 2));
      expect(key, 'fx.USD-EUR.2026-11-02');
      expect(FxService.dayKey(DateTime.utc(2026, 1, 7)), '2026-01-07');
    });
  });

  group('lookup', () {
    test('fetches, caches, and asks the exact spec URL', () async {
      final (service, calls) = fx((_) async => ok('EUR', 0.93));
      addTearDown(service.close);
      // Opt-in arms the network (owner ruling 2026-11-11: default off).
      await service.setLiveRatesEnabled(true);

      expect(await service.lookup('USD', 'EUR'), 0.93);
      expect(calls, hasLength(1));
      expect(
        calls.single.url.toString(),
        'https://api.frankfurter.dev/v1/latest?base=USD&symbols=EUR',
      );
      // Cached under the day-embedded key.
      expect(await repo.setting(FxService.cacheKey('USD', 'EUR', now)), '0.93');
    });

    test('malformed responses are rejected, never thrown or cached', () async {
      // String rate: used to throw TypeError (an Error, not an Exception)
      // out of the fetch.
      final (stringRate, _) = fx(
        (_) async => http.Response(
          '{"base":"USD","date":"$today","rates":{"EUR":"0.93"}}',
          200,
        ),
      );
      addTearDown(stringRate.close);
      await stringRate.setLiveRatesEnabled(true);
      expect(await stringRate.lookup('USD', 'EUR'), isNull);

      // Wrong base: a body for EUR/USD must not be cached as USD/EUR.
      final (wrongBase, _) = fx(
        (_) async => http.Response(
          '{"base":"EUR","date":"$today","rates":{"EUR":0.93}}',
          200,
        ),
      );
      addTearDown(wrongBase.close);
      await wrongBase.setLiveRatesEnabled(true);
      expect(await wrongBase.lookup('USD', 'EUR'), isNull);

      // Missing date and non-finite rates are rejected too.
      final (noDate, _) = fx(
        (_) async => http.Response(
          '{"base":"USD","rates":{"EUR":0.93}}',
          200,
        ),
      );
      addTearDown(noDate.close);
      await noDate.setLiveRatesEnabled(true);
      expect(await noDate.lookup('USD', 'EUR'), isNull);
    });

    test('a cached rate does not answer while opted out', () async {
      final (first, _) = fx((_) async => ok('EUR', 0.93));
      addTearDown(first.close);
      await first.setLiveRatesEnabled(true);
      await first.lookup('USD', 'EUR');

      // Opt out, then plant a surviving cache row (as a failed purge would
      // leave behind): the lookup must still refuse.
      await first.setLiveRatesEnabled(false);
      await repo.setSetting(FxService.cacheKey('USD', 'EUR', now), '0.93');
      expect(await first.lookup('USD', 'EUR'), isNull);
    });

    test('fresh same-day cache answers without any network', () async {
      final (first, _) = fx((_) async => ok('EUR', 0.93));
      addTearDown(first.close);
      await first.setLiveRatesEnabled(true);
      await first.lookup('USD', 'EUR');

      final (second, calls) = fx((_) async => ok('EUR', 9.99));
      addTearDown(second.close);
      expect(await second.lookup('USD', 'EUR'), 0.93); // cached, not refetched
      expect(calls, isEmpty);
    });

    test('toggle off blocks the fetch', () async {
      final (service, calls) = fx((_) async => ok('EUR', 9.99));
      addTearDown(service.close);
      await service.setLiveRatesEnabled(false);
      expect(await service.liveRatesEnabled(), isFalse);
      expect(await service.lookup('USD', 'EUR'), isNull);
      expect(calls, isEmpty);
    });

    test(
      'toggle off also deletes the cached rates (review 2026-12-12)',
      () async {
        // This used to pin the opposite: switching off left every fetched rate
        // in the database indefinitely, while the Settings promise reads as "we
        // only fetch rates while you opt in". The cache is not user-identifying,
        // but keeping data the user just told us not to keep is not defensible
        // either — so opting out is now a real opt-out.
        final (warmed, _) = fx((_) async => ok('EUR', 0.93));
        addTearDown(warmed.close);
        await warmed.setLiveRatesEnabled(true);
        expect(await warmed.lookup('USD', 'EUR'), 0.93);

        await warmed.setLiveRatesEnabled(false);
        // The toggle itself is stored explicitly, and is not collateral.
        expect(await repo.setting(FxService.settingLiveFxRates), 'off');
        final cached = await db
            .customSelect("SELECT key FROM settings WHERE key LIKE 'fx.%'")
            .get();
        expect(cached, isEmpty);

        final (cold, calls) = fx((_) async => ok('EUR', 9.99));
        addTearDown(cold.close);
        expect(
          await cold.lookup('USD', 'EUR'),
          isNull,
          reason: 'cache is gone',
        );
        expect(calls, isEmpty);
      },
    );

    test(
      'default is off with no stored row (opt-in, owner 2026-11-11)',
      () async {
        final (service, calls) = fx((_) async => ok('EUR', 0.9));
        addTearDown(service.close);
        expect(await service.liveRatesEnabled(), isFalse);
        expect(await service.lookup('USD', 'EUR'), isNull);
        expect(calls, isEmpty);
        // Opting in is what arms the network path.
        await service.setLiveRatesEnabled(true);
        expect(await service.liveRatesEnabled(), isTrue);
        expect(await service.lookup('USD', 'EUR'), 0.9);
        expect(calls, hasLength(1));
      },
    );

    test('same currency is 1.0 without touching settings or network', () async {
      final (service, calls) = fx((_) async => ok('EUR', 0.9));
      addTearDown(service.close);
      expect(await service.lookup('USD', 'USD'), 1.0);
      expect(calls, isEmpty);
    });

    test('rateForDeviceBase is the reciprocal the row layer stamps', () async {
      final (service, calls) = fx((_) async => ok('EUR', 0.93));
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      // 1 unit of EUR in USD: the inverse of the provider's own quote.
      expect(await service.rateForDeviceBase('EUR'), closeTo(1 / 0.93, 1e-9));
      // The cache keeps the provider's direction (spec §6).
      expect(await repo.setting(FxService.cacheKey('USD', 'EUR', now)), '0.93');
      // Cached same-day path: reciprocal again, no second fetch.
      expect(await service.rateForDeviceBase('EUR'), closeTo(1 / 0.93, 1e-9));
      expect(calls, hasLength(1));
      // Device base == quote is still an exact 1.0.
      expect(await service.rateForDeviceBase('USD'), 1.0);
    });

    test('malformed codes never leave the device', () async {
      final (service, calls) = fx((_) async => ok('EUR', 0.9));
      addTearDown(service.close);
      expect(await service.lookup('usd', 'EUR'), isNull);
      expect(await service.lookup('USD', 'EURO'), isNull);
      expect(await service.lookup('USD', 'E1R'), isNull);
      expect(calls, isEmpty);
    });

    test('every failure mode answers null and saves nothing', () async {
      final (a, _) = fx((_) async => throw http.ClientException('offline'));
      addTearDown(a.close);
      // Opt-in once: the setting row is shared, b/c/d inherit it.
      await a.setLiveRatesEnabled(true);
      expect(await a.lookup('USD', 'EUR'), isNull);

      final (b, _) = fx((_) async => http.Response('nope', 503));
      addTearDown(b.close);
      expect(await b.lookup('USD', 'EUR'), isNull);

      final (c, _) = fx((_) async => http.Response('{bad json', 200));
      addTearDown(c.close);
      expect(await c.lookup('USD', 'EUR'), isNull);

      final (d, _) = fx((_) async => http.Response('{"rates":{}}', 200));
      addTearDown(d.close);
      expect(await d.lookup('USD', 'EUR'), isNull);

      // Never cached ⇒ nothing to read back.
      expect(await repo.setting(FxService.cacheKey('USD', 'EUR', now)), isNull);
    });

    test('the 2 s budget is real: a slow provider yields null', () async {
      final (service, _) = fx((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        return ok('EUR', 0.93);
      }, budget: const Duration(milliseconds: 15));
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      expect(await service.lookup('USD', 'EUR'), isNull);
    });
  });

  group('pending-conversion sweep', () {
    Future<void> seedRow({
      required DateTime date,
      required Money amount,
      double? fxRate,
      String? baseCurrencyCode,
    }) => repo.addTransaction(
      accountId: accountId,
      date: date,
      amount: amount,
      source: TransactionSource.manual,
      baseCurrencyCode: baseCurrencyCode,
      fxRate: fxRate,
    );

    test('a successful fetch relabels today’s null-rate rows only', () async {
      await seedRow(date: now, amount: Money(1000, eur));
      await seedRow(date: now, amount: Money(500, eur)); // also relabelled
      await seedRow(
        date: now.subtract(const Duration(days: 3)),
        amount: Money(700, eur),
      ); // yesterday-territory: stays null
      await seedRow(
        date: now,
        amount: Money(990, eur),
        baseCurrencyCode: 'USD',
        fxRate: 0.80,
      ); // snapshot kept
      await seedRow(date: now, amount: Money(250, usd)); // domestic: untouched

      final (service, _) = fx((_) async => ok('EUR', 0.93));
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      expect(await service.lookup('USD', 'EUR'), 0.93);

      final rows = await db.select(db.transactions).get();
      final byMinor = {
        for (final r in rows) (r.currencyCode, r.amountMinor): r,
      };
      // Rows are stamped with the reciprocal — base units per 1 quote unit
      // (spec §6): 1000 * 1/0.93 → 1075 (half-away matches Money.convertTo).
      const rowRate = 1 / 0.93;
      expect(byMinor[('EUR', 1000)]!.fxRate, closeTo(rowRate, 1e-9));
      expect(byMinor[('EUR', 1000)]!.baseAmountMinor, 1075);
      expect(byMinor[('EUR', 500)]!.baseAmountMinor, 538);
      expect(byMinor[('EUR', 700)]!.fxRate, isNull); // other day untouched
      expect(byMinor[('EUR', 990)]!.fxRate, 0.80); // existing snapshot wins
      expect(byMinor[('USD', 250)]!.fxRate, isNull);
    });

    // #88 — the cache is the common answer on the next app open, and it is the
    // number a row saved without a rate is waiting for. A hit that returns
    // before the sweep leaves that row showing "no rate" for the whole TTL
    // while the service is holding the figure that prices it.
    test('a same-day cache hit stamps the pending rows too', () async {
      await repo.setBaseCurrency('USD');
      await seedRow(date: now, amount: Money(1000, eur));
      await repo.setSetting(FxService.cacheKey('USD', 'EUR', now), '0.93');

      // Any network touch is a failure here: this path must price the row from
      // what is already on the device.
      final (service, calls) = fx(
        (_) async => throw StateError('a cache hit must not dial out'),
      );
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);

      expect(await service.lookup('USD', 'EUR'), 0.93);
      expect(calls, isEmpty);

      final row = await db.select(db.transactions).getSingle();
      expect(
        row.fxRate,
        closeTo(1 / 0.93, 1e-9),
        reason: 'the cached rate is the one that prices the row',
      );
      expect(row.baseAmountMinor, 1075);
      expect(
        row.baseCurrencyCode,
        'USD',
        reason: 'the era stamp (#87) travels with the snapshot it belongs to',
      );

      // The minor-step pair on the path this adds, not just on the fetch path:
      // ¥1,000 at 155 JPY/USD is $6.45 — 645 cents, not the 6 a missing ×100
      // ratio writes (#136). Worth pinning here because stamping sets
      // `fx_rate`, so a wrong figure on this path is not self-healing.
      await seedRow(date: now, amount: Money(1000, jpy));
      await repo.setSetting(FxService.cacheKey('USD', 'JPY', now), '155');
      expect(await service.lookup('USD', 'JPY'), 155);
      final yen = await (db.select(
        db.transactions,
      )..where((t) => t.currencyCode.equals('JPY'))).getSingle();
      expect(yen.fxRate, closeTo(1 / 155, 1e-9));
      expect(yen.baseAmountMinor, 645);
    });

    // The invariant an EUR/USD-only suite can never see: the bulk stamp must
    // equal what `Money.convertTo` writes at entry time for ANY pair. Where
    // the two currencies carry different minor digits (JPY 0, KWD 3) the two
    // formulas differ by the minor-step ratio — and a swept row also gets
    // `fx_rate` set, so a wrong stamp is permanent rather than self-healing.
    test('the sweep matches Money.convertTo across minor scales', () async {
      await repo.setBaseCurrency('USD');
      await seedRow(date: now, amount: Money(1000, jpy)); // ¥1,000
      await seedRow(date: now, amount: Money(2500, kwd)); // KD 2.500

      final (service, _) = fx((req) async {
        final quote = req.url.queryParameters['symbols']!;
        return ok(quote, quote == 'JPY' ? 155.0 : 0.31);
      });
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      await service.lookup('USD', 'JPY');
      await service.lookup('USD', 'KWD');

      final byCode = {
        for (final r in await db.select(db.transactions).get())
          r.currencyCode: r,
      };
      // ¥1,000 at 155 yen/dollar is $6.45 — 645 cents. Without the ratio the
      // sweep wrote ROUND(1000 * 1/155) = 6, a 100× undercount.
      expect(byCode['JPY']!.baseAmountMinor, 645);
      // KD 2.500 at 0.31 KWD/dollar is $8.06 — 806 cents. A 3-digit source
      // overshoots the other way: 8065 without the ratio.
      expect(byCode['KWD']!.baseAmountMinor, 806);

      // fx_rate stays the major-unit reciprocal the detail sheet renders.
      expect(byCode['JPY']!.fxRate, closeTo(1 / 155, 1e-9));
      expect(byCode['KWD']!.fxRate, closeTo(1 / 0.31, 1e-9));

      // The general contract, not only the two literals above.
      for (final (code, rate) in [('JPY', 155.0), ('KWD', 0.31)]) {
        final row = byCode[code]!;
        expect(
          row.baseAmountMinor,
          Money(
            row.amountMinor,
            Currency.resolve(code),
          ).convertTo(usd, 1 / rate).minorUnits,
          reason: '$code→USD sweep disagrees with Money.convertTo',
        );
      }
    });

    // Expenses are stored as NEGATIVE minor units — that is the shape this
    // ledger actually holds — and SQLite's ROUND must agree with Money's
    // half-away-from-zero there, not only on the positive fixtures.
    test('the sweep rounds negative amounts the same way', () async {
      await repo.setBaseCurrency('USD');
      await seedRow(date: now, amount: Money(-1000, jpy)); // spent ¥1,000
      await seedRow(date: now, amount: Money(-2500, kwd)); // spent KD 2.500

      final (service, _) = fx((req) async {
        final quote = req.url.queryParameters['symbols']!;
        return ok(quote, quote == 'JPY' ? 155.0 : 0.31);
      });
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      await service.lookup('USD', 'JPY');
      await service.lookup('USD', 'KWD');

      final byCode = {
        for (final r in await db.select(db.transactions).get())
          r.currencyCode: r,
      };
      expect(byCode['JPY']!.baseAmountMinor, -645);
      expect(byCode['KWD']!.baseAmountMinor, -806);
      for (final (code, rate) in [('JPY', 155.0), ('KWD', 0.31)]) {
        final row = byCode[code]!;
        expect(
          row.baseAmountMinor,
          Money(
            row.amountMinor,
            Currency.resolve(code),
          ).convertTo(usd, 1 / rate).minorUnits,
          reason: '$code→USD sweep disagrees with Money.convertTo on negatives',
        );
      }
    });

    // A code `Currency.known` does not carry is fabricated as 2-minor by
    // `resolve()` on BOTH paths, so the bulk stamp and the entry-path
    // conversion stay consistent even when the digit count is a guess.
    test(
      'an unknown currency code converts identically on both paths',
      () async {
        await repo.setBaseCurrency('USD');
        final zzz = Currency.resolve('ZZZ');
        await seedRow(date: now, amount: Money(1000, zzz));

        final (service, _) = fx((_) async => ok('ZZZ', 2));
        addTearDown(service.close);
        await service.setLiveRatesEnabled(true);
        await service.lookup('USD', 'ZZZ');

        final row = (await db.select(db.transactions).get()).single;
        expect(
          row.baseAmountMinor,
          Money(1000, zzz).convertTo(usd, 1 / 2).minorUnits,
        );
      },
    );

    test(
      'a zero-decimal base converts a two-decimal row the same way',
      () async {
        await repo.setBaseCurrency('JPY');
        await seedRow(date: now, amount: Money(1000, eur)); // €10.00

        // The provider quotes THIS device's base: 1 JPY = 0.00625 EUR, i.e.
        // 1 EUR = 160 JPY. The row multiplier is the reciprocal, 160.
        final (service, _) = fx(
          (_) async => http.Response(
            '{"base":"JPY","date":"$today","rates":{"EUR":0.00625}}',
            200,
          ),
        );
        addTearDown(service.close);
        await service.setLiveRatesEnabled(true);
        expect(await service.lookup('JPY', 'EUR'), 0.00625);

        final row = (await db.select(db.transactions).get()).single;
        // €10 at 160 yen/euro is ¥1,600, and a yen's minor step is 1 — so
        // the ratio runs the other way here: 1000 * 160 * (1/100). Without
        // it the sweep wrote 160000, a 100× overcount.
        expect(row.baseAmountMinor, 1600);
        expect(
          row.baseAmountMinor,
          Money(1000, eur).convertTo(jpy, 1 / 0.00625).minorUnits,
        );
      },
    );

    test('a foreign-rate fetch never rewrites another base’s rows', () async {
      await repo.setBaseCurrency('GBP');
      await seedRow(date: now, amount: Money(1000, eur));

      final (service, _) = fx((_) async => ok('EUR', 0.93));
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      // A USD→EUR fetch succeeds while this device lives in GBP.
      expect(await service.lookup('USD', 'EUR'), 0.93);

      final row = (await db.select(db.transactions).get()).single;
      expect(row.fxRate, isNull); // sweep skipped — wrong base for the device
    });
  });

  group('no historical series', () {
    test('a successful fetch purges yesterday’s cache keys only', () async {
      await repo.setSetting('fx.USD-GBP.$today', '0.77'); // other pair, today
      await repo.setSetting('fx.USD-EUR.2026-11-01', '0.92'); // stale
      await repo.setSetting(FxService.settingLiveFxRates, 'on'); // not fx.*

      final (service, _) = fx((_) async => ok('EUR', 0.93));
      addTearDown(service.close);
      await service.setLiveRatesEnabled(true);
      await service.lookup('USD', 'EUR');

      expect(await repo.setting('fx.USD-GBP.$today'), '0.77');
      expect(await repo.setting('fx.USD-EUR.2026-11-01'), isNull);
      expect(await repo.setting(FxService.settingLiveFxRates), 'on');
      expect(await repo.setting(FxService.cacheKey('USD', 'EUR', now)), '0.93');
    });
  });
}
