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

/// Adjudicated repair of the FX scale-factor defect (#87), **inert by default**.
///
/// [`FxCensus`] answers what the stored bytes can prove. This file is the other
/// half of #87: the rewrite the census deliberately refuses to do. It exists
/// because the writer inventory closed the migration route — every era-stamped
/// row was written by code that multiplies the minor-unit scale
/// (`fx_service.dart:247-270`, `ledger_repository.dart:433-457` and `:1715-1740`),
/// and nothing edits a stored amount after insert (`amountMinor: Value(` occurs
/// once in `packages/data/lib/src`, at `ledger_repository.dart:957`, on
/// `recurringRules`). So a migration scoped to provable rows repairs **zero**
/// rows, and a migration scoped to today's base rewrites correct rows for anyone
/// who ever changed base — the failure the v8 block declines at
/// `database.dart:246-257`. Neither is a repair.
///
/// What is left is adjudication by whoever owns the ledger, so this file is
/// built to make that judgement cheap and the damage bounded:
///
/// * **`plan` opens read-only.** SQLite itself refuses the writes, so "the
///   preview cannot damage a ledger" is the library's guarantee, and the file
///   digest before/after is printed to show it held.
/// * **Every row carries its own evidence label.** `PROVABLE` means the row
///   names the base it was priced against (`base_currency_code`) and disagrees
///   with that base's own writer. `ASSUMED` means no era is recorded and the
///   factor came from *today's* base — an assumption, labelled as one per
///   measurement law, because a person has to accept it before anything is
///   written.
/// * **`apply` requires an exact confirmation string**, copies the file and
///   verifies the copy's digest before touching a row, refuses while a non-empty
///   `-wal` says the app has the database open, writes every row in **one**
///   transaction with a pre-image guard (`WHERE … AND base_amount_minor = ?`) so
///   a row that moved since the plan aborts the whole thing rather than
///   overwriting the move, and then re-plans and prints that second count.
/// * **It is idempotent because the predicate says so, not because no error was
///   thrown**: the second plan must be empty, and the test asserts rows-changed
///   == 0 on a second apply, per the playbook's "`insertOrIgnore` is a silencer,
///   not idempotence" (`debugging-silent-apps.md`).
///
/// Rows whose two expressions coincide — a same-minor-digit pair, where
/// `Money.minorUnitScale` is exactly 1.0 — are excluded by definition: the
/// stored value already equals what the writer would produce, and no arithmetic
/// distinguishes a victim from a correct row there. That is the population the
/// era column exists for (#87 option A, owner ruling 2026-12-24), not for this.
///
/// `tool/fx_repair.dart` is the operator's entry point. Nothing in the app calls
/// into this file: no screen, no migration, no timer, so no install changes
/// money data because it upgraded.
library;

import 'dart:io';

import 'package:core/core.dart' show Currency, Money;
import 'package:pointycastle/digests/sha256.dart';
import 'package:sqlite3/sqlite3.dart';

/// A refusal that means **nothing was written**: bad arguments, a file that is
/// not a ledger, a hot `-wal`, a missing confirmation, a failed pre-image.
/// The caller turns this into an exit code and tells the operator what to pull.
class FxRepairException implements Exception {
  const FxRepairException(this.message);

  final String message;

  @override
  String toString() => 'FxRepairException: $message';
}

/// One row this tool would rewrite, with both figures and the basis for the
/// factor. Values are minor units of the **base** currency; `amountMinor` is in
/// the row's own currency, exactly as stored.
class FxRepairCandidate {
  const FxRepairCandidate({
    required this.id,
    required this.dateDays,
    required this.quoteCode,
    required this.eraCode,
    required this.baseCode,
    required this.amountMinor,
    required this.fxRate,
    required this.storedBaseMinor,
    required this.repairedBaseMinor,
    required this.scale,
    required this.hadPrevBefore,
  });

  final int id;

  /// Days since the epoch, as stored — the row's date without a join.
  final int dateDays;

  /// The row's own currency.
  final String quoteCode;

  /// `base_currency_code` as stored: the era the row names, or null.
  final String? eraCode;

  /// The base the factor was taken from — [eraCode] when one is recorded,
  /// otherwise the device's current base, which is the assumption.
  final String baseCode;

  final int amountMinor;
  final double fxRate;

  /// What is on disk now.
  final int storedBaseMinor;

  /// What the writer's expression produces for this row — computed **in SQL** by
  /// the same grouped statement the census classifies with, so the number this
  /// tool writes is the writer's own arithmetic rather than a second
  /// implementation that agrees most of the time.
  final int repairedBaseMinor;

  /// `pow10(base) / pow10(quote)` for [baseCode]; never 1.0 (see the library
  /// doc), because at 1.0 the two expressions are one expression.
  final double scale;

  /// Whether `base_amount_prev` already held a value when this row was planned.
  /// The repair fills that column only where it is empty, so for a row that was
  /// manually re-priced before, the value sitting there belongs to **that**
  /// edit — possibly in another era's minor units — and is not the pre-repair
  /// figure. `FxRepairApplied.formatReport` uses this to say which rows the
  /// one-UPDATE undo is exact for, and which need the file backup.
  final bool hadPrevBefore;

  bool get eraKnown => eraCode != null;

  /// What the rewrite moves. Minor units of [baseCode], so it is only
  /// comparable within one era — the same rule `base_amount_prev` carries.
  int get deltaMinor => repairedBaseMinor - storedBaseMinor;

  /// The line a human adjudicates on. `ASSUMED` names the base it rests on
  /// because that is the part a person has to accept.
  String get evidence => eraKnown
      ? 'PROVABLE (era $eraCode recorded)'
      : "ASSUMED (no era: factor from today's base $baseCode)";

  Map<String, Object?> toJson() => {
    'id': id,
    'dateDays': dateDays,
    'quote': quoteCode,
    'era': eraCode,
    'baseUsed': baseCode,
    'amountMinor': amountMinor,
    'fxRate': fxRate,
    'storedBaseMinor': storedBaseMinor,
    'repairedBaseMinor': repairedBaseMinor,
    'deltaMinor': deltaMinor,
    'scale': scale,
    'evidence': evidence,
  };
}

/// The read-only answer: what would be rewritten, and what the ledger looks like
/// around those rows so the operator can see the plan is not most of the store.
class FxRepairPlan {
  const FxRepairPlan({
    required this.dbPath,
    required this.currentBaseCode,
    required this.candidates,
    required this.pricedRows,
    required this.sameDigitPriced,
    required this.rowsWithoutSnapshot,
    required this.invalidRateRows,
    required this.totalRows,
    required this.sha256Before,
    required this.sha256After,
  });

  final String dbPath;

  /// `settings.base_currency` as stored — the base every `ASSUMED` row rests on.
  final String currentBaseCode;

  final List<FxRepairCandidate> candidates;

  /// Rows with a usable snapshot (`fx_rate > 0` and both figures present).
  final int pricedRows;

  /// Priced rows in a same-minor-digit pair, excluded because the two
  /// expressions are one expression there. Counted so the exclusion is a
  /// reported population rather than a silence.
  ///
  /// A **subset of [pricedRows]**, not a fourth class: the partition that
  /// [reconciles] checks is priced / no-snapshot / non-positive-rate, and these
  /// rows are inside the first of those. Printed as "of those priced rows" so
  /// the report cannot be read as four numbers that should sum to the total.
  final int sameDigitPriced;

  final int rowsWithoutSnapshot;
  final int invalidRateRows;
  final int totalRows;

  /// Digest of the file before and after planning. Equal means the plan wrote
  /// nothing; asserted by the digest, not by the word of this file.
  final String sha256Before;
  final String sha256After;

  bool get unchanged => sha256Before == sha256After;

  int get count => candidates.length;

  int get provableCount => candidates.where((c) => c.eraKnown).length;

  int get assumedCount => candidates.length - provableCount;

  /// The classes are disjoint and exhaustive by construction, so false here
  /// means this tool silently dropped rows — printed, never trusted.
  bool get reconciles =>
      pricedRows + rowsWithoutSnapshot + invalidRateRows == totalRows;

  /// The preview an operator reads. Plain text, one row per line, so it can be
  /// diffed or pasted into the issue it came from.
  String formatPlan() {
    final b = StringBuffer()
      ..writeln(
        'FX scale-factor repair (#87) — ${candidates.isEmpty ? 'PLAN: nothing to rewrite' : 'PLAN'}',
      )
      ..writeln('database : $dbPath')
      ..writeln('base_currency setting : $currentBaseCode')
      ..writeln(
        'priced rows : $pricedRows   no snapshot : $rowsWithoutSnapshot'
        '   fx_rate <= 0 : $invalidRateRows   total : $totalRows',
      )
      ..writeln(
        'of those priced rows, same minor digits : $sameDigitPriced'
        '   (excluded: there the\n    two expressions are one expression, so '
        'nothing separates a victim\n    from a correct row)',
      )
      ..writeln(
        'sha256 before/after : ${_short(sha256Before)}… / ${_short(sha256After)}…'
        '  unchanged=$unchanged',
      )
      ..writeln(
        'reconciles : $reconciles   candidates : $count'
        '   provable : $provableCount   assumed : $assumedCount',
      );
    if (candidates.isEmpty) {
      b.writeln();
      b.writeln(
        'No row satisfies the bug identity without also failing the writer '
        "identity\nunder its own era, or under today's base where no era is "
        'recorded.\nNothing was written, and nothing needs to be.',
      );
      return b.toString();
    }
    b
      ..writeln()
      // Header built from the same field widths as the rows below, so the
      // columns land under their labels rather than near them. The date field
      // is 10 wide because `_day` renders `2024-10-04`, not 8.
      ..writeln(
        '${'id'.padLeft(5)}  ${'date'.padLeft(10)}  '
        '${'quote→base'.padLeft(10)}  ${'stored'.padLeft(11)}  '
        '${'repaired'.padLeft(9)}  Δ',
      )
      ..writeln(
        '${'-' * 5}  ${'-' * 10}  ${'-' * 10}  ${'-' * 11}  ${'-' * 9}  '
        '${'-' * 5}',
      )
      ..writeAll(
        candidates.map(
          (c) =>
              '${c.id.toString().padLeft(5)}  '
              '${_day(c.dateDays).padLeft(10)}  '
              '${'${c.quoteCode}→${c.baseCode}'.padLeft(10)}  '
              '${c.storedBaseMinor.toString().padLeft(11)}  '
              '${c.repairedBaseMinor.toString().padLeft(9)}  '
              '${c.deltaMinor >= 0 ? '+' : ''}${c.deltaMinor}',
        ),
        '\n',
      )
      ..writeln()
      ..writeln();
    for (final c in candidates) {
      b.writeln(
        '  row ${c.id}: ${c.evidence}  amount ${c.amountMinor} '
        '${c.quoteCode} @ ${c.fxRate}, scale ${c.scale}'
        '${c.hadPrevBefore ? '\n      base_amount_prev already holds a manual '
                  're-price value; the repair leaves it alone' : ''}',
      );
    }
    b
      ..writeln()
      ..writeln(
        'ASSUMED rows are not measurements: their era was never stored, so the '
        "factor\ncomes from today's base and is wrong for any row priced under "
        'another one.\nReview, then apply with:\n'
        '  dart run packages/data/tool/fx_repair.dart $dbPath '
        '--apply --confirm=REPAIR',
      );
    return b.toString();
  }
}

/// The record of an applied repair: where the copy went, what changed, and the
/// re-plan that proves the second pass is empty.
class FxRepairApplied {
  const FxRepairApplied({
    required this.plan,
    required this.backupPath,
    required this.sha256Backup,
    required this.sha256AfterApply,
    required this.rowsChanged,
    required this.replanCount,
  });

  final FxRepairPlan plan;

  /// Byte copy of the file as it stood before the first UPDATE, digest verified
  /// against the pre-apply hash. This is the undo; the SQL below is the second.
  final String backupPath;

  final String sha256Backup;
  final String sha256AfterApply;

  /// Rows this run rewrote. Must equal `plan.count`; anything else is a
  /// pre-image miss, which aborts rather than reports a partial number.
  final int rowsChanged;

  /// Candidates found by planning the file **after** the repair. Zero is the
  /// idempotence proof, measured rather than asserted.
  final int replanCount;

  String formatReport() {
    final b = StringBuffer()
      ..writeln('FX scale-factor repair (#87) — APPLIED')
      ..writeln('database : ${plan.dbPath}')
      ..writeln('backup   : $backupPath')
      ..writeln(
        'sha256   : before ${_short(plan.sha256Before)}…  '
        'backup ${_short(sha256Backup)}…  after ${_short(sha256AfterApply)}…',
      )
      ..writeln(
        'rows rewritten : $rowsChanged of ${plan.count} planned'
        '   provable ${plan.provableCount} / assumed ${plan.assumedCount}',
      )
      ..writeln(
        're-plan after apply : $replanCount candidates '
        '(0 = idempotent, measured)',
      )
      ..writeln()
      ..writeln(_undoInstructions());
    return b.toString();
  }

  /// The undo, stated per row instead of per footnote.
  ///
  /// This repair fills `base_amount_prev` only where it was empty, so a row that
  /// a manual re-price had already touched carries *that* edit's predecessor —
  /// possibly minor units of a different currency, per the column's own contract
  /// — and that value is **not** the figure this repair replaced. Telling an
  /// operator "restore it with one UPDATE" for such a row would restore the
  /// wrong number, so the report separates the ids.
  String _undoInstructions() {
    final exact = <int>[];
    final backupOnly = <int>[];
    for (final c in plan.candidates) {
      (c.hadPrevBefore ? backupOnly : exact).add(c.id);
    }
    final b = StringBuffer()..writeln('Undo:');
    if (exact.isNotEmpty) {
      b.writeln(
        '  ${exact.length} row(s) — ${exact.join(', ')}: this repair wrote '
        'base_amount_prev,\n'
        '  so one statement is exact:\n'
        '    UPDATE transactions SET base_amount_minor = base_amount_prev\n'
        '    WHERE id = <id> AND base_amount_prev IS NOT NULL;',
      );
    }
    if (backupOnly.isNotEmpty) {
      b.writeln(
        '  ${backupOnly.length} row(s) — ${backupOnly.join(', ')}: '
        'base_amount_prev already held a\n'
        "  manual re-price's value, which is NOT the figure this repair "
        'replaced.\n'
        '  Undo those from the backup only.',
      );
    }
    b.writeln(
      '  $backupPath is the whole file as it stood before this run: '
      'copying it back\nundoes everything here, and its digest is printed '
      'above so the copy can be\nchecked before it is trusted.',
    );
    return b.toString();
  }
}

/// Planning and applying the #87 repair. All state is in the file; nothing here
/// reads the app.
class FxRepair {
  /// The exact value `--confirm` must carry. Deliberately a word and not a
  /// boolean: typing it is the record that a person read the plan.
  static const String confirmToken = 'REPAIR';

  /// Read-only preview. Throws [FxRepairException] when the file is missing or
  /// is not a ledger; a valid empty ledger plans zero candidates.
  static Future<FxRepairPlan> plan(String path) async => _run(path);

  /// Rewrite the rows of **[reviewed]** — literally the plan a human read. The
  /// file's digest is re-taken here and must still equal the digest the plan
  /// recorded, so the bytes written are the bytes that were previewed: an
  /// apply that silently re-planned could rewrite rows nobody approved.
  ///
  /// Refuses without [confirm] == [confirmToken], refuses while a non-empty
  /// `-wal` sidecar says another process holds the ledger, and refuses a plan
  /// with nothing in it — a no-op that still copied the database would teach an
  /// operator that the copy means nothing.
  ///
  /// Every UPDATE runs in one transaction and carries the planned pre-image in
  /// its WHERE clause, so the file is either fully repaired or byte-identical
  /// to the backup.
  static Future<FxRepairApplied> applyPlan(
    FxRepairPlan reviewed, {
    required String confirm,
  }) async {
    if (confirm != confirmToken) {
      throw const FxRepairException(
        '--confirm must be exactly $confirmToken: this rewrites money data on a '
        'ledger. Read the plan first (run the same command without --apply).',
      );
    }
    final path = reviewed.dbPath;
    // The CLI refuses on these too, and so does the library: an in-process
    // caller (a test today, a "repair these rows" screen someday) must not be
    // able to hand in a plan that silently failed to account for every row, or
    // one produced by a code path that wrote while it claimed to read.
    if (!reviewed.unchanged) {
      throw FxRepairException(
        'refusing to apply: planning that plan modified ${reviewed.dbPath} '
        '(${_short(reviewed.sha256Before)}… -> ${_short(reviewed.sha256After)}…).',
      );
    }
    if (!reviewed.reconciles) {
      throw FxRepairException(
        'refusing to apply: that plan accounts for '
        '${reviewed.pricedRows + reviewed.rowsWithoutSnapshot + reviewed.invalidRateRows} '
        'of ${reviewed.totalRows} rows. A tool that cannot see the whole file '
        'must not write any of it.',
      );
    }
    if (reviewed.candidates.isEmpty) {
      throw const FxRepairException(
        'nothing to repair: the plan is empty, so no file was copied and '
        'nothing was written.',
      );
    }
    final wal = File('$path-wal');
    if (wal.existsSync() && wal.lengthSync() > 0) {
      throw FxRepairException(
        '${wal.path} holds ${wal.lengthSync()} bytes: something (the app?) has '
        'this ledger open. Repairing under it would be lost on the next '
        'checkpoint. Close it, or work on a copy pulled with '
        '`adb exec-out run-as <pkg> cat …`.',
      );
    }

    // Seconds, not minutes: `2026-12-25T18:52:03Z`, cut to 19 characters before
    // the punctuation is stripped. Two repairs of the same pulled copy inside
    // one minute must not collide, and this string is the only thing the
    // operator has to tell the copies apart a week later.
    // The stamp names a backup file, and a pinned clock has no entropy to keep
    // two runs on the same pulled copy apart: this read is an identifier, not a
    // calendar. Nothing renders it, so it cannot age a golden ref — `grep -rlnE
    // "fx_repair|FxRepair" app/lib app/test app/test_goldens` is empty (the only
    // callers are packages/data/tool/fx_repair.dart and packages/data/test), and
    // the golden harness imports package:core and the theme, never package:data.
    // Keep the marker within two lines of the read; that is the guard's window.
    // clock-seam: allow — a filename id, not a calendar (see the lines above).
    final stamp = DateTime.now()
        .toUtc()
        .toIso8601String()
        .substring(0, 19)
        .replaceAll(':', '')
        .replaceAll('-', '');
    final backup = File('$path.pre-fx-repair-$stamp');
    if (backup.existsSync()) {
      throw FxRepairException('${backup.path} already exists; not overwriting');
    }
    final original = File(path);
    final shaBefore = await _sha256(original);
    if (shaBefore != reviewed.sha256Before) {
      // The primary guard, and the one the suite can drive: the bytes a person
      // read are not the bytes on disk now, so nothing is approved and nothing
      // is written.
      throw FxRepairException(
        'the file changed after that plan was read '
        '(${_short(shaBefore)}… != ${_short(reviewed.sha256Before)}…). Plan '
        'again and read the new plan before applying.',
      );
    }
    original.copySync(backup.path);
    final shaBackup = await _sha256(backup);
    if (shaBackup != shaBefore) {
      throw FxRepairException(
        'backup digest ${_short(shaBackup)}… does not match the original '
        '${_short(shaBefore)}…; refusing to write anything.',
      );
    }

    final db = _openReadWrite(path);
    var rowsChanged = 0;
    try {
      db.execute('BEGIN IMMEDIATE');
      final stmt = db.prepare(
        // The SET reads the pre-update row, so base_amount_prev takes the value
        // being replaced. COALESCE leaves a manual re-price's own trail alone.
        // The WHERE is the pre-image guard: era and stored figure must still be
        // what the plan saw, or this row is not touched and the run aborts.
        'UPDATE transactions '
        'SET base_amount_minor = ?, '
        'base_amount_prev = COALESCE(base_amount_prev, base_amount_minor), '
        'base_currency_code = ? '
        'WHERE id = ? AND base_amount_minor = ? AND base_currency_code IS ?',
      );
      for (final c in reviewed.candidates) {
        stmt.execute([
          c.repairedBaseMinor,
          c.baseCode,
          c.id,
          c.storedBaseMinor,
          c.eraCode,
        ]);
        if (db.updatedRows != 1) {
          db.execute('ROLLBACK');
          throw FxRepairException(
            'row ${c.id} no longer matches the plan (it held '
            '${c.storedBaseMinor} with era ${c.eraCode}). Rolled back: '
            '${_short(shaBefore)}… is still the file on disk, and '
            '${backup.path} is the same bytes.',
          );
        }
        rowsChanged++;
      }
      db.execute('COMMIT');
    } catch (e) {
      // A ROLLBACK after an aborted transaction is a no-op when the statement
      // above already rolled back; when the throw came from elsewhere the
      // transaction must not be left open holding a write lock.
      try {
        db.execute('ROLLBACK');
      } on SqliteException {
        // Already rolled back, or never opened a transaction.
      }
      rethrow;
    } finally {
      db.dispose();
    }

    final after = await plan(path);
    return FxRepairApplied(
      plan: reviewed,
      backupPath: backup.path,
      sha256Backup: shaBackup,
      sha256AfterApply: await _sha256(File(path)),
      rowsChanged: rowsChanged,
      replanCount: after.count,
    );
  }

  static FxRepairPlan _run(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      throw FxRepairException('no such database file: $path');
    }
    final before = _sha256Sync(file);
    final candidates = <FxRepairCandidate>[];
    var currentBase = 'USD';
    var pricedRows = 0;
    var sameDigitPriced = 0;
    var rowsWithoutSnapshot = 0;
    var invalidRateRows = 0;
    var totalRows = 0;

    final db = _openReadOnly(path);
    try {
      if (db
          .select(
            "SELECT 1 AS x FROM sqlite_master WHERE type = 'table' "
            "AND name = 'transactions' LIMIT 1",
          )
          .isEmpty) {
        throw FxRepairException(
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

      // Same groups the census builds, per (quote, era-or-absent-era).
      final groups = db.select('''
        SELECT currency_code AS quote,
               base_currency_code AS era,
               COUNT(*) AS priced
        FROM transactions
        WHERE fx_rate IS NOT NULL AND base_amount_minor IS NOT NULL
          AND fx_rate > 0
        GROUP BY currency_code, base_currency_code
        ORDER BY currency_code, base_currency_code
        ''');
      for (final g in groups) {
        final quote = g['quote'] as String;
        final era = g['era'] as String?;
        final priced = g['priced'] as int;
        pricedRows += priced;
        // The base the factor comes from: the era when the row names one,
        // today's base when it does not (labelled ASSUMED per row below).
        final baseCode = era ?? currentBase;
        final scale = Money.minorUnitScale(
          from: Currency.resolve(quote),
          to: Currency.resolve(baseCode),
        );
        if (scale == 1.0) {
          // One expression, two names: nothing can separate a victim from a
          // correct row here, and the stored value already equals what the
          // writer would produce. Reported, never rewritten.
          sameDigitPriced += priced;
          continue;
        }
        candidates.addAll(
          _candidates(
            db,
            quote: quote,
            era: era,
            baseCode: baseCode,
            scale: scale,
          ),
        );
      }
    } on SqliteException catch (e) {
      // SQLite validates lazily: a text file opens and fails at the first
      // statement. The operator pulling a kit copy needs the reason.
      throw FxRepairException(
        '$path is not a readable SQLite database: ${e.message}',
      );
    } finally {
      db.dispose();
    }

    candidates.sort((a, b) => a.id.compareTo(b.id));
    return FxRepairPlan(
      dbPath: path,
      currentBaseCode: currentBase,
      candidates: candidates,
      pricedRows: pricedRows,
      sameDigitPriced: sameDigitPriced,
      rowsWithoutSnapshot: rowsWithoutSnapshot,
      invalidRateRows: invalidRateRows,
      totalRows: totalRows,
      sha256Before: before,
      // Re-hash after closing: a read-only open should not move the file, and
      // this field is how the run proves it did not.
      sha256After: _sha256Sync(file),
    );
  }

  /// Rows in one (quote, era) group that fail the writer's expression **and**
  /// satisfy the old sweep's. Both figures come from SQL, grouped
  /// `fx_rate * scale` exactly as [`Money.convertMinorUnits`] groups it, so the
  /// value written is the writer's arithmetic and not a re-implementation.
  static List<FxRepairCandidate> _candidates(
    Database db, {
    required String quote,
    required String? era,
    required String baseCode,
    required double scale,
  }) {
    final rows = db.select(
      '''
      SELECT id, date_days, amount_minor, fx_rate, base_amount_prev,
             base_amount_minor AS stored,
             CAST(ROUND(amount_minor * (fx_rate * ?)) AS INTEGER) AS repaired
      FROM transactions
      WHERE fx_rate IS NOT NULL AND base_amount_minor IS NOT NULL AND fx_rate > 0
        AND currency_code = ? AND base_currency_code IS ?
        AND base_amount_minor <> CAST(ROUND(amount_minor * (fx_rate * ?)) AS INTEGER)
        AND base_amount_minor =  CAST(ROUND(amount_minor * fx_rate) AS INTEGER)
      ORDER BY id
      ''',
      [scale, quote, era, scale],
    );
    return [
      for (final r in rows)
        FxRepairCandidate(
          id: _int(r, 'id'),
          dateDays: _int(r, 'date_days'),
          quoteCode: quote,
          eraCode: era,
          baseCode: baseCode,
          amountMinor: _int(r, 'amount_minor'),
          fxRate: _double(r, 'fx_rate'),
          storedBaseMinor: _int(r, 'stored'),
          repairedBaseMinor: _int(r, 'repaired'),
          scale: scale,
          // Whether a manual re-price already owns this row's undo slot. The
          // repair leaves that value alone, so the "undo with one UPDATE"
          // instruction is only exact where this is false.
          hadPrevBefore: r['base_amount_prev'] != null,
        ),
    ];
  }

  /// Column reads that name the row when a value is not the type the schema
  /// declares. Measured, not assumed: `fx_rate` is `real()`, so SQLite's
  /// affinity stores an inserted integer as REAL 1.0 and numeric-looking text
  /// as REAL too (`typeof()` says `real` for both) — a candidate therefore
  /// cannot normally arrive as anything but a double, and a non-numeric TEXT
  /// value would make both SQL expressions 0 and disqualify the row anyway.
  /// So this is not a bug fix; it is the difference between telling an operator
  /// which row of the file they pulled is unreadable and throwing a bare
  /// `TypeError` out of a prepared statement.
  static int _int(Map<String, Object?> row, String column) {
    final v = row[column];
    if (v is int) return v;
    throw FxRepairException(
      'row ${row['id']}: $column holds ${v.runtimeType} ($v), not an integer. '
      'This file does not match the app schema; refusing to write anything.',
    );
  }

  static double _double(Map<String, Object?> row, String column) {
    final v = row[column];
    if (v is double) return v;
    if (v is int) return v.toDouble();
    throw FxRepairException(
      'row ${row['id']}: $column holds ${v.runtimeType} ($v), not a number. '
      'This file does not match the app schema; refusing to write anything.',
    );
  }

  static Database _openReadOnly(String path) {
    try {
      return sqlite3.open(path, mode: OpenMode.readOnly);
    } on SqliteException catch (e) {
      throw FxRepairException(
        '$path could not be opened read-only: ${e.message}',
      );
    }
  }

  static Database _openReadWrite(String path) {
    try {
      return sqlite3.open(path, mode: OpenMode.readWrite);
    } on SqliteException catch (e) {
      throw FxRepairException(
        '$path could not be opened read-write (${e.message}). Is it writable, '
        'and is its directory writable too?',
      );
    }
  }

  static int _count(Database db, String sql) =>
      (db.select(sql).first['n'] as int?) ?? 0;
}

String _short(String hex) => hex.substring(0, 12);

/// `date_days` back to a calendar date for the report; UTC because the column
/// stores days since the epoch with no zone of its own.
String _day(int dateDays) {
  final d = DateTime.fromMillisecondsSinceEpoch(
    dateDays * 24 * 60 * 60 * 1000,
    isUtc: true,
  );
  return '${d.year}-${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}

/// Whole-file SHA-256, one shot rather than streamed: the ledgers here are
/// single-digit megabytes and `sha256sum` on the same file must reproduce the
/// number the report prints (same choice and same reason as `fx_census.dart`).
String _sha256Sync(File file) {
  final digest = SHA256Digest();
  final out = digest.process(file.readAsBytesSync());
  return out.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

Future<String> _sha256(File file) async {
  final digest = SHA256Digest();
  final bytes = await file.readAsBytes();
  return digest
      .process(bytes)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}
