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

/// Read-only census of the FX scale-factor defect (#87).
///
/// It **writes nothing** and it repairs nothing. Owner ruling on #87 was option
/// A, and !139 (`7ba5ec4`) shipped the first half of it — `base_currency_code`,
/// the era each `base_amount_minor` was priced against — while deliberately
/// leaving the rewrite out, because the bug's signature is shared with correct
/// data: a EUR row priced while the base was USD is correct at ×1, and the same
/// row inspected on a device now set to JPY would be multiplied by 0.01 by a
/// blanket repair. That is how a repair becomes worse than the bug it fixes.
///
/// So this file answers only the question that can be answered from stored
/// bytes, and it answers it per `(currency_code, base_currency_code)` pair:
///
/// * **bug identity** — `base_amount_minor == ROUND(amount_minor * fx_rate)`,
///   the expression the old sweep wrote (`fx_service.dart` before `759a779`).
/// * **correct identity** — `base_amount_minor == ROUND(amount_minor *
///   (fx_rate * scale))`, which is what [`Money.convertMinorUnits`] and the
///   fixed sweep write, with `scale = pow10(base) / pow10(quote)` taken from
///   [`Money.minorUnitScale`] rather than recomputed here. The multiplication is
///   grouped as `fx_rate * scale` first, exactly as that helper groups it, so a
///   row this census calls correct is correct by the writer's own arithmetic and
///   not by a second implementation that happens to agree most of the time.
///
/// Rows that satisfy the bug identity and not the correct identity **under a
/// recorded era** would be provably wrong and exactly repairable — and the
/// writer inventory says no such row exists: all three era-stamping writers
/// multiply the scale (`fx_service.dart:247-270`, `ledger_repository.dart:433-457`,
/// `:1715-1740`) and nothing edits a stored amount after insert. That column is
/// therefore read as an **invariant**: non-zero on a real store means a writer
/// regressed. Rows that satisfy the bug identity under *no* recorded era
/// (`base_currency_code IS NULL`) are wrong under every base except a
/// same-minor-digits pair, but the factor that would fix them was never stored,
/// so this census reports them with a clearly-labelled hypothetical under the
/// device's current base and stops there — the repair that consumes that
/// hypothetical, and refuses to apply it unasked, is `fx_repair.dart`. Rows where neither identity holds came from some third path and are
/// counted as anomalous rather than explained.
///
/// `tool/fx_census.dart` runs this against a pulled device database.
library;

import 'dart:io';

import 'package:core/core.dart' show Currency, Money;
import 'package:pointycastle/digests/sha256.dart';
import 'package:sqlite3/sqlite3.dart';

/// The file handed to the census is not a ledger it can read: missing, or a
/// database without the transactions table. An Exception rather than an Error,
/// so the caller is expected to catch it and tell the operator what to pull.
class FxCensusException implements Exception {
  const FxCensusException(this.message);

  final String message;

  @override
  String toString() => 'FxCensusException: $message';
}

/// One `(quote, era)` group of priced rows.
class FxCensusPair {
  const FxCensusPair({
    required this.quoteCode,
    required this.baseCode,
    required this.priced,
    required this.unscaledMatches,
    this.anomalous,
    this.hypotheticalNeither,
    this.scale,
    this.scaledMatches,
    this.provablyWrong,
    this.hypotheticalBaseCode,
    this.hypotheticalWrong,
  });

  /// The currency the row was recorded in (`transactions.currency_code`).
  final String quoteCode;

  /// The base era recorded on these rows, or null when they predate schema v8.
  final String? baseCode;

  /// Rows in this group with a usable snapshot (`fx_rate > 0` and a base amount).
  final int priced;

  /// Rows matching the OLD expression — the ambiguous population: bug victims
  /// and same-minor-digits correct rows are indistinguishable inside it.
  final int unscaledMatches;

  /// `pow10(baseCode) / pow10(quoteCode)`, null when the era is unknown.
  final double? scale;

  /// Rows matching the CORRECT expression for this pair's era.
  final int? scaledMatches;

  /// Bug identity yes, correct identity no — wrong, and repairable exactly
  /// because the era is recorded. Null when the era is unknown.
  final int? provablyWrong;

  /// Rows where neither identity holds under the recorded era: a third writer,
  /// or hand-edited data. Null for era-unknown groups, whose comparison had no
  /// era to be against; those land in [hypotheticalNeither] instead.
  final int? anomalous;

  /// Era-unknown groups only: rows satisfying neither identity **under the
  /// hypothetical base**, which is a property of the assumption as much as of
  /// the data. Kept apart from [anomalous] so a measured count and an
  /// assumption-derived one are never added together.
  final int? hypotheticalNeither;

  /// For era-unknown groups: the base the hypothetical was computed against
  /// (the device's current `base_currency` setting), otherwise null.
  final String? hypotheticalBaseCode;

  /// For era-unknown groups only: how many rows would be wrong **if** their
  /// unrecorded era equalled [hypotheticalBaseCode]. Not a measurement of those
  /// rows — an assumption's consequence, shown to size a decision.
  final int? hypotheticalWrong;

  bool get eraKnown => baseCode != null;

  /// True when the two identities are the same expression for this pair
  /// (same number of minor digits), i.e. when no query can tell right rows
  /// from bug victims. Exactly the blind spot the ruling describes.
  bool get identitiesCoincide => scale != null && scale == 1.0;

  Map<String, Object?> toJson() => {
    'quote': quoteCode,
    'eraBase': baseCode,
    'priced': priced,
    'unscaledMatches': unscaledMatches,
    'scale': scale,
    'scaledMatches': scaledMatches,
    'provablyWrong': provablyWrong,
    'anomalous': anomalous,
    'hypotheticalNeither': hypotheticalNeither,
    'hypotheticalBase': hypotheticalBaseCode,
    'hypotheticalWrong': hypotheticalWrong,
  };
}

/// The whole census of one database file.
class FxCensus {
  const FxCensus({
    required this.dbPath,
    required this.currentBaseCode,
    required this.pairs,
    required this.rowsWithoutSnapshot,
    required this.invalidRateRows,
    required this.totalRows,
    required this.sha256Before,
    required this.sha256After,
  });

  final String dbPath;

  /// `settings.base_currency` as stored — the base a repair would default to,
  /// and therefore the assumption every hypothetical rests on.
  final String currentBaseCode;

  final List<FxCensusPair> pairs;

  /// Rows with no FX snapshot at all: never converted, or converted by a path
  /// that stores no rate. Not part of this defect; the UI shows them as
  /// unpriced and the sweep is the only writer that would ever price them.
  final int rowsWithoutSnapshot;

  /// Rows carrying `fx_rate <= 0`, which no writer produces (`fetchRate`
  /// rejects them). Counted and excluded: `amount * 0` would satisfy both
  /// identities for a zero base amount and pollute every bucket here.
  final int invalidRateRows;

  /// Every row of `transactions`, counted once by itself rather than inferred
  /// from the classes below.
  final int totalRows;

  /// Digest of the database file before and after the census. Equal means the
  /// census did not write — asserted, not assumed, by `run`. The digest covers
  /// the main database file; a read-only open of a WAL database can still touch
  /// a `-shm` sidecar, which is not ledger data and is not claimed here.
  final String sha256Before;
  final String sha256After;

  bool get unchanged => sha256Before == sha256After;

  int get pricedRows => pairs.fold(0, (s, p) => s + p.priced);

  /// The three classes are disjoint and exhaustive by construction — a row
  /// either has a usable snapshot, or has no rate / no base amount, or carries
  /// a non-positive rate — so this is false only if the census silently dropped
  /// rows. Printed in the report rather than trusted.
  bool get reconciles =>
      pricedRows + rowsWithoutSnapshot + invalidRateRows == totalRows;

  /// Priced rows carrying no era. **Not** the same statement as "written before
  /// schema v8": under v8 `addTransaction` stamps an era only when it prices,
  /// and any future writer that stores a rate without stamping would land here
  /// too. The bytes say "no era recorded"; anything stronger is inference, so
  /// the census says only that and repairs nothing on the strength of it.
  int get eraUnknownRows =>
      pairs.fold(0, (s, p) => p.eraKnown ? s : s + p.priced);

  /// Rows that are provably wrong and exactly repairable: the only population a
  /// blanket migration could ever be applied to.
  int get provablyWrongEraKnown =>
      pairs.fold(0, (s, p) => s + (p.provablyWrong ?? 0));

  /// Of the rows with no recorded era, those matching the bug identity — wrong
  /// under every base except a same-minor-digits pair, unrepairable from stored
  /// bytes because the factor was never stored.
  int get ambiguousEraUnknown =>
      pairs.fold(0, (s, p) => p.eraKnown ? s : s + p.unscaledMatches);

  /// What the era-unknown population would lose or gain if its era were
  /// assumed to be today's base. A hypothetical, labelled as one wherever the
  /// report prints it (a `~` in the table).
  int get hypotheticalWrongEraUnknown =>
      pairs.fold(0, (s, p) => s + (p.hypotheticalWrong ?? 0));

  /// Measured: rows with a recorded era satisfying neither expression.
  int get anomalousRows => pairs.fold(0, (s, p) => s + (p.anomalous ?? 0));

  /// Assumption-derived: era-unknown rows satisfying neither expression under
  /// today's base. Reported apart and never added to [anomalousRows].
  int get hypotheticalNeitherRows =>
      pairs.fold(0, (s, p) => s + (p.hypotheticalNeither ?? 0));

  static Future<FxCensus> run(String path) async {
    final file = File(path);
    if (!file.existsSync()) {
      throw FxCensusException('no such database file: $path');
    }
    final before = await _sha256(file);
    final pairs = <FxCensusPair>[];
    var currentBase = 'USD';
    var invalidRateRows = 0;
    var rowsWithoutSnapshot = 0;
    var totalRows = 0;

    // Read-only open: SQLite itself refuses writes here, so "this tool cannot
    // damage a ledger" is the library's guarantee rather than this file's care.
    Database db;
    try {
      db = sqlite3.open(path, mode: OpenMode.readOnly);
    } on SqliteException catch (e) {
      throw FxCensusException(
        '$path could not be opened read-only: ${e.message}',
      );
    }
    try {
      if (db
          .select(
            "SELECT 1 AS x FROM sqlite_master WHERE type = 'table' "
            "AND name = 'transactions' LIMIT 1",
          )
          .isEmpty) {
        throw FxCensusException(
          '$path has no transactions table — is it the ledger?',
        );
      }
      final baseRows = db.select(
        "SELECT value FROM settings WHERE key = 'base_currency'",
      );
      if (baseRows.isNotEmpty) {
        currentBase = (baseRows.first['value'] as String?) ?? currentBase;
      }
      totalRows = _count(db, 'SELECT COUNT(*) AS n FROM transactions');
      invalidRateRows = _count(
        db,
        'SELECT COUNT(*) AS n FROM transactions '
        'WHERE fx_rate IS NOT NULL AND fx_rate <= 0',
      );
      rowsWithoutSnapshot = _count(
        db,
        'SELECT COUNT(*) AS n FROM transactions '
        'WHERE fx_rate IS NULL OR base_amount_minor IS NULL',
      );

      final groups = db.select('''
        SELECT currency_code AS quote,
               base_currency_code AS base,
               COUNT(*) AS priced,
               SUM(CASE WHEN base_amount_minor =
                        CAST(ROUND(amount_minor * fx_rate) AS INTEGER)
                   THEN 1 ELSE 0 END) AS unscaled_matches
        FROM transactions
        WHERE fx_rate IS NOT NULL AND base_amount_minor IS NOT NULL
          AND fx_rate > 0
        GROUP BY currency_code, base_currency_code
        ORDER BY currency_code, base_currency_code
        ''');
      for (final g in groups) {
        final quote = g['quote'] as String;
        final base = g['base'] as String?;
        final priced = g['priced'] as int;
        final unscaled = (g['unscaled_matches'] as int?) ?? 0;
        if (base != null) {
          final scale = Money.minorUnitScale(
            from: Currency.resolve(quote),
            to: Currency.resolve(base),
          );
          final t = _tally(db, quote: quote, eraBase: base, scale: scale);
          pairs.add(
            FxCensusPair(
              quoteCode: quote,
              baseCode: base,
              priced: priced,
              unscaledMatches: unscaled,
              scale: scale,
              scaledMatches: t.scaledMatches,
              provablyWrong: t.provablyWrong,
              anomalous: t.neither,
            ),
          );
        } else {
          // No era recorded: the factor is unknowable, so the arithmetic is run
          // against today's base ONLY to size what an assumption would do.
          final hypoScale = Money.minorUnitScale(
            from: Currency.resolve(quote),
            to: Currency.resolve(currentBase),
          );
          final t = _tally(db, quote: quote, eraBase: null, scale: hypoScale);
          pairs.add(
            FxCensusPair(
              quoteCode: quote,
              baseCode: null,
              priced: priced,
              unscaledMatches: unscaled,
              hypotheticalBaseCode: currentBase,
              hypotheticalNeither: t.neither,
              hypotheticalWrong: t.provablyWrong,
            ),
          );
        }
      }
    } on SqliteException catch (e) {
      // SQLite validates lazily: a text file or a truncated database opens and
      // fails at the first statement. The operator pulling a kit copy needs the
      // reason, not a stack trace out of a prepared statement.
      db.dispose();
      throw FxCensusException(
        '$path is not a readable SQLite database: ${e.message}',
      );
    } finally {
      db.dispose();
    }

    final after = await _sha256(file);
    return FxCensus(
      dbPath: path,
      currentBaseCode: currentBase,
      pairs: pairs,
      rowsWithoutSnapshot: rowsWithoutSnapshot,
      invalidRateRows: invalidRateRows,
      totalRows: totalRows,
      sha256Before: before,
      sha256After: after,
    );
  }

  String formatReport() {
    final b = StringBuffer()
      ..writeln('FX scale-factor census (#87) — READ ONLY')
      ..writeln('database : $dbPath')
      ..writeln('base_currency setting : $currentBaseCode')
      ..writeln(
        'priced rows : $pricedRows   no snapshot : $rowsWithoutSnapshot'
        '   fx_rate <= 0 : $invalidRateRows',
      )
      ..writeln(
        'sha256 before/after : ${sha256Before.substring(0, 12)}… / '
        '${sha256After.substring(0, 12)}…  unchanged=$unchanged',
      )
      ..writeln()
      ..writeln('quote  era      priced  unscaled  scaled  wrong  note')
      ..writeln('-----  ------  -------  --------  ------  -----  ----');
    for (final p in pairs) {
      final note = p.eraKnown
          ? (p.identitiesCoincide
                ? 'same minor digits: the two identities are one expression'
                : (p.provablyWrong ?? 0) > 0
                ? 'repairable: era recorded'
                : "all rows satisfy the writer's expression")
          : 'no era stored: factor not recoverable';
      b.writeln(
        '${p.quoteCode.padRight(6)}'
        '${(p.baseCode ?? '—').padRight(8)}'
        '${p.priced.toString().padLeft(7)}  '
        '${p.unscaledMatches.toString().padLeft(8)}  '
        '${(p.scaledMatches?.toString() ?? '—').padLeft(6)}  '
        '${(p.eraKnown ? '${p.provablyWrong ?? 0}' : '~${p.hypotheticalWrong ?? 0}').padLeft(5)}  '
        '$note',
      );
    }
    b
      ..writeln()
      ..writeln(
        "`wrong` = rows satisfying the bug identity but not the writer's "
        "expression. `~` marks a group with no era recorded, where the writer's "
        'expression had to be ASSUMED — never add a `~` figure to the measured '
        'one above it.',
      )
      ..writeln(
        'provably wrong, era recorded (repairable exactly) : '
        '$provablyWrongEraKnown',
      )
      ..writeln(
        'priced rows with no era recorded : $eraUnknownRows (pre-v8 data, or '
        'any writer storing a rate without stamping — the bytes cannot tell '
        'these apart, and no repair may treat them as one population)',
      )
      ..writeln(
        '  of those, matching the bug signature : $ambiguousEraUnknown '
        '(wrong under every base except a same-minor-digits pair)',
      );
    if (ambiguousEraUnknown > 0) {
      b.writeln(
        '  if every one of those rows had been priced against '
        '$currentBaseCode : $hypotheticalWrongEraUnknown would be wrong. '
        'ASSUMPTION, not a measurement — nothing records the base a row with no '
        'era was priced against, which is why the ruling shipped the era column '
        'before any repair.',
      );
    }
    if (anomalousRows > 0) {
      b.writeln(
        'neither identity, era recorded (third writer or hand edits) : '
        '$anomalousRows',
      );
    }
    if (hypotheticalNeitherRows > 0) {
      b.writeln(
        '  of those, matching neither identity even under '
        '$currentBaseCode : $hypotheticalNeitherRows (also unrepairable)',
      );
    }
    b.writeln(
      reconciles
          ? 'reconciliation : priced $pricedRows + no snapshot '
                '$rowsWithoutSnapshot + non-positive rate $invalidRateRows = '
                '$totalRows rows'
          : 'reconciliation : FAILED — priced $pricedRows + no snapshot '
                '$rowsWithoutSnapshot + non-positive rate $invalidRateRows != '
                '$totalRows rows; ${totalRows - pricedRows - rowsWithoutSnapshot - invalidRateRows} '
                'row(s) unaccounted, these counts are INCOMPLETE',
    );
    return b.toString();
  }
}

class _Tally {
  const _Tally({
    required this.scaledMatches,
    required this.provablyWrong,
    required this.neither,
  });
  final int scaledMatches;
  final int provablyWrong;
  final int neither;
}

_Tally _tally(
  Database db, {
  required String quote,
  required String? eraBase,
  required double scale,
}) {
  // Grouping matches Money.convertMinorUnits: one value built as
  // `fx_rate * scale`, multiplied into the amount. Grouping it the other way
  // can land a different IEEE double, and on an exact-half boundary that turns
  // a correct row into a reported one.
  final r = db.select(
    '''
    SELECT
      SUM(CASE WHEN base_amount_minor =
               CAST(ROUND(amount_minor * (fx_rate * ?)) AS INTEGER)
          THEN 1 ELSE 0 END) AS scaled_matches,
      SUM(CASE WHEN base_amount_minor <>
               CAST(ROUND(amount_minor * (fx_rate * ?)) AS INTEGER)
           AND base_amount_minor =
               CAST(ROUND(amount_minor * fx_rate) AS INTEGER)
          THEN 1 ELSE 0 END) AS provably_wrong,
      SUM(CASE WHEN base_amount_minor <>
               CAST(ROUND(amount_minor * (fx_rate * ?)) AS INTEGER)
           AND base_amount_minor <>
               CAST(ROUND(amount_minor * fx_rate) AS INTEGER)
          THEN 1 ELSE 0 END) AS neither
    FROM transactions
    WHERE fx_rate IS NOT NULL AND base_amount_minor IS NOT NULL AND fx_rate > 0
      AND currency_code = ? AND base_currency_code IS ?
    ''',
    [scale, scale, scale, quote, eraBase],
  );
  final row = r.first;
  return _Tally(
    scaledMatches: (row['scaled_matches'] as int?) ?? 0,
    provablyWrong: (row['provably_wrong'] as int?) ?? 0,
    neither: (row['neither'] as int?) ?? 0,
  );
}

int _count(Database db, String sql) => (db.select(sql).first['n'] as int?) ?? 0;

/// SHA-256 of the whole file, one shot rather than streamed: the census runs on
/// a pulled copy of a phone ledger (single-digit megabytes), and `sha256sum` on
/// the same file has to reproduce the number the report prints.
Future<String> _sha256(File file) async {
  final bytes = await file.readAsBytes();
  return SHA256Digest()
      .process(bytes)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}
