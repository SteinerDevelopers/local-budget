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

import 'package:core/core.dart' show TransactionSource;
import 'package:drift/drift.dart' show QueryRow, Variable;

import 'database.dart';

/// E5 §7 — the boot health probe, plus the WAL checkpoint that keeps
/// snapshots honest.
///
/// The app runs [check] *off the critical path* (never blocks first
/// frame) and surfaces failures as a passive Settings banner — never a
/// dialog, never a crash. Logging is the caller's job (the data layer
/// stays dependency-free); this returns a structured report.
class IntegrityReport {
  const IntegrityReport({required this.ok, required this.problems});

  static const okReport = IntegrityReport(ok: true, problems: <String>[]);

  final bool ok;

  /// Human-readable one-liners, safe to show verbatim in the banner.
  final List<String> problems;
}

/// A relationship this store can break, phrased as the query that detects it.
/// There are no FK constraints to do this work, so the report does it by hand.
final class _OrphanProbe {
  const _OrphanProbe(this.label, this.sql);
  final String label;
  final String sql;
  List<Variable<Object>> get variables => const [];
}

const _orphanProbes = [
  _OrphanProbe(
    'transactions pointing at a missing account',
    'SELECT t.id AS id, t.account_id AS ref FROM transactions t LEFT JOIN accounts a ON a.id = t.account_id '
        'WHERE a.id IS NULL LIMIT 21',
  ),
  _OrphanProbe(
    'transactions pointing at a missing category',
    'SELECT t.id AS id, t.category_id AS ref FROM transactions t LEFT JOIN categories c ON c.id = t.category_id '
        'WHERE t.category_id IS NOT NULL AND c.id IS NULL LIMIT 21',
  ),
  _OrphanProbe(
    'transactions pointing at a missing merchant',
    'SELECT t.id AS id, t.merchant_id AS ref FROM transactions t LEFT JOIN merchants m ON m.id = t.merchant_id '
        'WHERE t.merchant_id IS NOT NULL AND m.id IS NULL LIMIT 21',
  ),
  _OrphanProbe(
    'line items with no transaction',
    'SELECT li.id AS id, li.transaction_id AS ref FROM line_items li LEFT JOIN transactions t ON t.id = '
        'li.transaction_id WHERE t.id IS NULL LIMIT 21',
  ),
  _OrphanProbe(
    'budgets pointing at a missing category',
    'SELECT b.id AS id, b.category_id AS ref FROM budgets b LEFT JOIN categories c ON c.id = b.category_id '
        'WHERE b.category_id IS NOT NULL AND c.id IS NULL LIMIT 21',
  ),
  _OrphanProbe(
    'transactions pointing at a missing goal',
    'SELECT t.id AS id, t.goal_id AS ref FROM transactions t LEFT JOIN goals g ON g.id = t.goal_id '
        'WHERE t.goal_id IS NOT NULL AND g.id IS NULL LIMIT 21',
  ),
];

class DbIntegrity {
  /// `PRAGMA integrity_check` + `PRAGMA foreign_keys` + foreign_key_check.
  /// Never throws: a database sick enough to reject a pragma answers with
  /// a problem line instead (that is the whole point of running it).
  static Future<IntegrityReport> check(AppDatabase db) async {
    final problems = <String>[];

    try {
      final rows = await db.customSelect('PRAGMA integrity_check').get();
      final verdict = rows.isEmpty ? null : rows.first.data['integrity_check'];
      if (rows.length != 1 || verdict != 'ok') {
        for (final r in rows) {
          problems.add('integrity: ${r.data.values.join(' ')}');
        }
        // SQLite stops early on serious damage; make silence impossible.
        if (rows.isEmpty) problems.add('integrity: check returned nothing');
      }
    } on Object catch (e) {
      problems.add('integrity: check failed ($e)');
    }

    try {
      // drift's generated DDL carries no FK clauses at all (its
      // .references() only types joins — verified), so `foreign_keys =
      // OFF` is the expected posture here. Flag it only when the schema
      // really declares constraints (column-inline REFERENCES included)
      // that are then left unenforced.
      final declaring = await db
          .customSelect(
            "SELECT COUNT(*) AS n FROM sqlite_master "
            "WHERE type = 'table' AND sql LIKE '%REFERENCES%'",
          )
          .get();
      final hasFks = (declaring.first.data['n'] as int) > 0;

      final fk = await db.customSelect('PRAGMA foreign_keys').get();
      final on = fk.isNotEmpty && fk.first.data['foreign_keys'] == 1;
      if (hasFks && !on) {
        // Something reopened the store through another path — orphan
        // protection is currently *off*, which the user must see.
        problems.add('foreign key enforcement is disabled');
      }

      // Retained for the case it is actually about: when a table with declared
      // constraints exists (something outside drift reopened this file), the
      // pragma is the exact tool. Bounded at the SQL layer, because a
      // catastrophically corrupt store can hold millions of violations and a
      // plain `PRAGMA …` materialises all of them; the row past the cap
      // triggers the overflow line instead.
      if (hasFks) {
        List<QueryRow> violations;
        try {
          violations = await db
              .customSelect('SELECT * FROM pragma_foreign_key_check LIMIT 21')
              .get();
        } on Object {
          violations = await db.customSelect('PRAGMA foreign_key_check').get();
        }
        for (final v in violations.take(20)) {
          final d = v.data;
          problems.add(
            'dangling reference: ${d['table']} row ${d['rowid']} -> '
            '${d['parent'] ?? 'missing parent'}',
          );
        }
        if (violations.length > 20) {
          problems.add('…and more violations (showing first 20)');
        }
      }
    } on Object catch (e) {
      problems.add('foreign key posture check failed ($e)');
    }

    // What the pragma above cannot see is this app's own data: drift's
    // generated DDL declares no foreign keys at all (its `.references()` only
    // types joins), so with `hasFks` false the whole declared-constraint
    // section is silent — and until now that silence was the *only* orphan
    // check, which made "no dangling references" a statement about the
    // constraint machinery rather than about the user's rows. Orphans are
    // exactly what this store produces (`deleteEntry` removes a transaction
    // and nothing cascades), so the report now asks each relationship
    // directly, bounded with LIMIT (review 2026-12-12).
    for (final probe in _orphanProbes) {
      try {
        final rows = await db
            .customSelect(probe.sql, variables: probe.variables)
            .get();
        if (rows.isEmpty) continue;
        // Both ends of the broken link: the row the user can act on, and the
        // id that has nowhere to point.
        final shown = rows
            .take(5)
            .map((r) {
              final ref = r.data['ref'];
              return '${r.data['id']}${ref == null ? '' : ' -> $ref'}';
            })
            .join(', ');
        problems.add(
          rows.length > 5
              ? '${probe.label}: $shown (and more)'
              : '${probe.label}: $shown',
        );
      } on Object catch (e) {
        problems.add('${probe.label}: check failed ($e)');
      }
    }

    // Provenance, not corruption: a statement-imported row without a
    // bank-side id has lost the thing that makes a re-import idempotent
    // (older restores dropped `external_id` on undo). Nothing is dangling,
    // so no other line would ever appear — and the user deserves to know
    // the next import of that statement may add duplicates.
    try {
      final rows = await db
          .customSelect(
            'SELECT COUNT(*) AS n FROM transactions '
            'WHERE source = ? AND external_id IS NULL',
            variables: [
              Variable<String>(TransactionSource.statementImport.wireName),
            ],
          )
          .get();
      final n = rows.isEmpty ? 0 : rows.first.data['n'] as int;
      if (n > 0) {
        problems.add(
          '$n imported row${n == 1 ? '' : 's'} carry no bank-side id; '
          're-importing that statement may add duplicates',
        );
      }
    } on Object catch (e) {
      problems.add('provenance check failed ($e)');
    }

    return problems.isEmpty
        ? IntegrityReport.okReport
        : IntegrityReport(ok: false, problems: problems);
  }

  /// E5 §7 — checkpoint WAL before any snapshot (export list, backup) so
  /// a restore is never missing recent commits. On rollback-journal
  /// databases this is a cheap no-op; the call stays so mobile opens that
  /// do run WAL are covered without remembering this rule at each site.
  static Future<void> walCheckpoint(AppDatabase db) =>
      db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
}
