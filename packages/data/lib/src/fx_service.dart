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
import 'dart:convert';

import 'package:core/core.dart';
import 'package:data/src/database.dart';
import 'package:data/src/ledger_repository.dart';
import 'package:drift/drift.dart';
import 'package:http/http.dart' as http;

/// E5 §6 — the one network touch in the app, and its offline twin.
///
/// Live FX rates are a per-device toggle (default **off** — installs inert
/// until the user opts in, owner ruling 2026-11-11); turning it off
/// collapses the app to pure offline behaviour without touching the
/// ledger. Rates come from frankfurter.dev (ECB reference rates, no key);
/// the request carries nothing but the two ISO codes. Responses are
/// cached in `settings` under `fx.USD-EUR.2026-11-02` and expire the
/// next day — no historical series is ever kept (zero-telemetry posture).
///
/// [lookup] never throws for operational reasons: any failure (toggle
/// off, offline, timeout, garbage response) yields `null` and the caller
/// saves the row without an FX snapshot + an amber chip. Entry never
/// blocks (global rule).
class FxService {
  FxService(
    this._db, {
    http.Client? client,
    this._budget = const Duration(seconds: 2),
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;

  /// Manage-screen toggle (E5 §6); absent row means OFF — the opt-in
  /// default (owner ruling 2026-11-11: nothing reaches the network that
  /// the user has not explicitly switched on).
  /// Named without the `fx.` cache prefix so the daily purge can't eat it.
  static const settingLiveFxRates = 'live_fx_rates';

  /// The older `.app` host 301s and must not be used (verified 2026-11-02).
  static const endpoint = 'https://api.frankfurter.dev/v1/latest';

  static final RegExp _code = RegExp(r'^[A-Z]{3}$');

  final AppDatabase _db;
  final http.Client _client;
  final bool _ownsClient;
  final Duration _budget;
  late final LedgerRepository _repo = LedgerRepository(_db);

  /// Cache key with the day embedded, which *is* the expiry mechanism:
  /// yesterday's key simply never gets read again (then gets purged).
  static String cacheKey(String base, String quote, DateTime day) =>
      'fx.$base-$quote.${dayKey(day)}';

  static String dayKey(DateTime day) {
    final d = dateFromEpochDay(epochDayOf(day));
    String two(int v) => v.toString().padLeft(2, '0');
    return '${d.year.toString().padLeft(4, '0')}-${two(d.month)}-'
        '${two(d.day)}';
  }

  Future<bool> liveRatesEnabled() async =>
      await _repo.setting(settingLiveFxRates) == 'on';

  Future<void> setLiveRatesEnabled(bool enabled) async {
    // Toggle and cache purge in one transaction: if the purge failed after
    // the toggle landed, a surviving cache would keep stamping rows while
    // the user had opted out.
    await _db.transaction(() async {
      await _repo.setSetting(settingLiveFxRates, enabled ? 'on' : 'off');
      if (!enabled) {
        // Opting out also deletes what was already cached (review 2026-12-12):
        // the Settings promise is that live rates exist only while the user
        // opts in, and turning the toggle off used to leave every previously
        // fetched `fx.*` row in the database indefinitely — data the user had
        // just told us not to keep. (`_purgeStaleRates` only trims *older*
        // days after a successful fetch, so nothing else swept these.)
        await _db.customUpdate(
          "DELETE FROM settings WHERE key LIKE 'fx.%'",
          updateKind: UpdateKind.delete,
        );
      }
    });
  }

  /// Rate converting [base] → [quote] (1 unit of [base] = rate [quote]s),
  /// or `null` when unavailable. Same-day cache first; one fetch with a
  /// hard [budget] otherwise. This is the provider's own direction — the
  /// multiplier a ledger row stamps is its reciprocal; see
  /// [rateForDeviceBase].
  Future<double?> lookup(String base, String quote, {DateTime? day}) async {
    if (!_code.hasMatch(base) || !_code.hasMatch(quote)) return null;
    if (base == quote) return 1.0;
    final now = day ?? AppClock.now();
    final key = cacheKey(base, quote, now);

    // Opt-in first: a surviving cache (e.g. a purge that failed) must not
    // stamp rows while the user has opted out.
    if (!await liveRatesEnabled()) return null;
    final cached = double.tryParse(await _repo.setting(key) ?? '');
    if (cached != null && cached.isFinite && cached > 0) {
      // The cache is not just an answer to this call: it is the number today's
      // unpriced rows are waiting for. Returning here without sweeping left a
      // row saved while the rate was unavailable showing "no rate" for the rest
      // of the TTL, in the one situation where the figure is already on the
      // device — and the next app open is the common case, not the fetch
      // (#88). What a hit now costs, counted: this settings read, the guard
      // read inside [_sweepPending] (it will not stamp against a base it has
      // not just re-read, so that one stays), and one UPDATE that matches no
      // row once today's rows are priced. Measured warm on in-memory SQLite,
      // 200 cache-hit lookups: ~0.3 ms with nothing pending, ~0.2 ms with 1000
      // rows already stamped — the sweep is not where the time goes.
      await _stampPending(base, quote, now, rate: cached);
      return cached;
    }

    final rate = await _fetch(base, quote);
    if (rate == null) return null;

    await _repo.setSetting(key, rate.toString());
    await _purgeStaleRates(now);
    await _stampPending(base, quote, now, rate: rate);
    return rate;
  }

  /// Stamps today's rows that still have no snapshot from [rate], which is in
  /// the provider's direction (base → quote), same as the cache.
  ///
  /// Both callers — a fresh fetch and a same-day cache hit — come through here
  /// on purpose. Rows carry the reciprocal (base units per 1 quote unit), the
  /// direction `Money.convertTo` multiplies and the detail sheet reads back as
  /// `1 EUR = 1.08 USD` (spec §6, direction pinned), and the amount multiplier
  /// carries that rate across the two currencies' minor steps so a 0- or
  /// 3-decimal currency lands on exactly the number the entry sheet would have
  /// written had a rate been available at save time. Two call sites deriving
  /// those two numbers separately is how one ends up right and the other
  /// wrong, which is the 100× class of defect this repo already paid for.
  Future<void> _stampPending(
    String base,
    String quote,
    DateTime day, {
    required double rate,
  }) async {
    final perQuote = 1 / rate;
    await _sweepPending(
      base,
      quote,
      day,
      rowRate: perQuote,
      minorMultiplier:
          perQuote *
          Money.minorUnitScale(
            from: Currency.resolve(quote),
            to: Currency.resolve(base),
          ),
    );
  }

  /// Convenience for the entry sheet: **base units per 1 unit of [quote]**
  /// — the multiplier for the row's fxRate/baseAmountMinor snapshot
  /// (detail sheet: `1 EUR = 1.08 USD`). The reciprocal of [lookup]'s
  /// provider quote; the cache itself stays in the provider's direction
  /// (`fx.USD-EUR → 0.93`, spec §6). Device base comes from settings
  /// (default USD — same resolution as totals).
  ///
  /// Not read-only, and neither is [lookup]: either path can stamp today's
  /// rows that were saved without a snapshot (#88). Callers that treat a rate
  /// lookup as a pure read should expect writes to `transactions` — which is
  /// why the only production call site is the save path, not a build method.
  Future<double?> rateForDeviceBase(String quote) async {
    final base = await _repo.baseCurrency() ?? 'USD';
    final perBase = await lookup(base, quote);
    return perBase == null ? null : 1 / perBase;
  }

  Future<double?> _fetch(String base, String quote) async {
    try {
      // Plain GET; the URI carries only the two ISO codes (already
      // regex-validated) — nothing else leaves the device.
      final res = await _client
          .get(Uri.parse('$endpoint?base=$base&symbols=$quote'))
          .timeout(_budget);
      if (res.statusCode != 200) return null;
      final body = jsonDecode(utf8.decode(res.bodyBytes));
      if (body is! Map) return null;
      // The response must be for the base we asked for, and carry a date:
      // a wrong-base or stale body must never be cached as today's rate.
      if (body['base'] != base) return null;
      if (body['date'] is! String || (body['date'] as String).isEmpty) {
        return null;
      }
      final rates = body['rates'];
      if (rates is! Map) return null;
      // No cast: a string rate used to throw TypeError (an Error, not an
      // Exception) and escape the catch below. Non-finite values (Infinity
      // from a malformed body) must never reach the reciprocal either.
      final raw = rates[quote];
      if (raw is! num) return null;
      final rate = raw.toDouble();
      return (rate.isFinite && rate > 0) ? rate : null;
    } on TimeoutException {
      return null;
    } on Exception {
      // Socket errors, bad JSON, unexpected shapes — all the same answer:
      // no rate today; the row still saves without a snapshot.
      return null;
    }
  }

  /// Settings rows older than today are dropped after a successful fetch
  /// so the store never accumulates a rate series. (`LIKE 'fx.%'` only
  /// matches cache keys; the toggle is deliberately named differently.
  /// The day suffix is generated, never user input.)
  Future<void> _purgeStaleRates(DateTime day) => _db.customUpdate(
    "DELETE FROM settings WHERE key LIKE 'fx.%' AND key NOT LIKE ?",
    variables: [
      Variable<String>(
        '%'
        '.${dayKey(day)}',
      ),
    ],
    updateKind: UpdateKind.delete,
  );

  /// A successful fetch relabels today's rows that were saved without a
  /// rate (pending-conversion sweep, one statement, opportunistic —
  /// never a spinner, never a timer, spec §6). Only rows in [quote] on a
  /// device whose base is [base].
  ///
  /// Two multipliers, deliberately not one. [rowRate] is stored verbatim as
  /// `fx_rate`: base *major* units per 1 [quote] major unit, which is what
  /// the detail sheet reads back as `1 EUR = 1.08 USD`. [minorMultiplier]
  /// is that rate carried across the two currencies' minor steps and is the
  /// only thing that may scale `amount_minor`. Treating them as one value
  /// was the 100× defect: they coincide for a same-digit pair (EUR↔USD) and
  /// diverge by 100 for JPY/ISK/KRW and by 1000 for KWD/BHD. Both sides of
  /// that agreement are [Money.minorUnitScale] and
  /// [Money.convertMinorUnits], so entry-time conversion and this bulk
  /// stamp cannot disagree again; `ROUND` here is half-away-from-zero, which
  /// matches them for the signed amounts this ledger stores.
  Future<void> _sweepPending(
    String base,
    String quote,
    DateTime day, {
    required double rowRate,
    required double minorMultiplier,
  }) async {
    if ((await _repo.baseCurrency() ?? 'USD') != base) return;
    await _db.customUpdate(
      'UPDATE transactions '
      'SET fx_rate = ?, base_amount_minor = CAST(ROUND(amount_minor * ?) AS INTEGER), '
      'base_currency_code = ? '
      'WHERE date_days = ? AND fx_rate IS NULL AND base_amount_minor IS NULL '
      'AND currency_code = ?',
      variables: [
        Variable<double>(rowRate),
        Variable<double>(minorMultiplier),
        // The era stamp. This is the one writer that knows which base it
        // priced against without another settings read — the guard above has
        // just proved the device base is still [base]. Note the semantics: it
        // records the **sweep-time** base, which is the base the snapshot in
        // the same statement is computed in. The sweep only touches rows with
        // no snapshot at all, so it never re-labels a row priced in an
        // earlier era; but a row saved today under one base and swept after a
        // switch is stamped with the new one, and that is correct — the
        // figure beside it is the new base's too.
        Variable<String>(base),
        Variable<int>(epochDayOf(day)),
        Variable<String>(quote),
      ],
      updateKind: UpdateKind.update,
    );
  }

  void close() {
    // Only clients we created ourselves; injected clients belong to the
    // caller (tests hand in a MockClient they may reuse).
    if (_ownsClient) _client.close();
  }
}
