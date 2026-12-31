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

import 'dart:io' show File;

import 'package:core/core.dart' show TransactionSource;
import 'package:data/src/converters.dart';
import 'package:data/src/tables.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart' show NativeDatabase;

part 'database.g.dart';

/// The whole local store — one SQLite file per device, opened lazily by the
/// app with a path from `path_provider`; tests use [inMemory].
@DriftDatabase(
  tables: [
    Accounts,
    Categories,
    Merchants,
    Transactions,
    Budgets,
    LineItems,
    Settings,
    Goals,
    RecurringRules,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.executor);

  /// Pure-Dart in-memory database (tests, previews).
  factory AppDatabase.inMemory() => AppDatabase(NativeDatabase.memory());

  /// The device's persistent store. The app resolves the path through
  /// `path_provider` so this package stays free of Flutter plugins.
  factory AppDatabase.openFile(String path) =>
      AppDatabase(NativeDatabase(File(path)));

  /// The schema this build writes, as a constant: the migration tests assert
  /// against this instead of a literal, so raising the number cannot leave a
  /// suite of stale expectations behind (measured: six tests did exactly that
  /// when v7 landed).
  static const int kSchemaVersion = 9;

  @override
  int get schemaVersion => kSchemaVersion;

  /// E5 §5 — drift cannot express partial indexes, so neither onCreate nor
  /// the v6 upgrade step can go through the table classes; one shared
  /// statement keeps the fresh-install and upgraded shapes identical.
  static const _createExternalIndex =
      'CREATE UNIQUE INDEX IF NOT EXISTS tx_account_external '
      'ON transactions (account_id, external_id) '
      'WHERE external_id IS NOT NULL';

  /// v7 — a payee is one payee whatever the typing. `merchants.name` is
  /// declared unique, but uniqueness is byte-for-byte, so "Trader Joe's" and
  /// "trader joe's" were two payees forever, splitting every aggregate. The
  /// index is over the normalised expression, which is what the app actually
  /// means by "same name"; SQLite's LOWER is ASCII-only (no ICU), matching
  /// [_normalizedName] in the repository so the two never disagree.
  static const _createMerchantNameIndex =
      'CREATE UNIQUE INDEX IF NOT EXISTS merchant_name_key '
      'ON merchants (LOWER(TRIM(name)))';

  /// v7 — the total budget (category_id IS NULL) had no uniqueness at all:
  /// the v4 index lists category_id, and SQLite treats NULL as distinct in a
  /// unique index, so two saves of the same month's total produced two rows
  /// and every later `budgetFor` threw. A partial index on the non-NULL case
  /// is the only way to say "at most one total per month and period".
  static const _createTotalBudgetIndex =
      'CREATE UNIQUE INDEX IF NOT EXISTS budget_total_month_period '
      'ON budgets (year_month, period_type) WHERE category_id IS NULL';

  /// v9 — #91. Reads that reach line items **through their transaction** — the
  /// ledger window's join, the report's month range, the restore path's
  /// `transactionId.isIn(slice)` — had no index to use: `LineItems` declares no
  /// `@TableIndex` and its only key is the autoincrement `id`
  /// (`tables.dart:216-225`), so SQLite scanned the table. (The issue text says
  /// the table carried one index on `merchant_id`, measured at 95c6dc5; there is
  /// no `merchant_id` column on this table at all, so the gap was wider than
  /// filed, not narrower — which is why the test verifies the index by name and
  /// by `PRAGMA index_info` rather than by that sentence.)
  ///
  /// Not partial, and for a structural reason rather than a tidiness one:
  /// `transactionId` is non-nullable (`tables.dart:219`, no `.nullable()`), so
  /// `WHERE transaction_id IS NOT NULL` would select the whole table and the
  /// partial form would buy nothing. Keep that apart from the orphan question,
  /// which the lane correctly refused to let this comment conflate with it: the
  /// v7 sweep removes items whose transaction was already gone *at that
  /// migration*, which is no promise about a later restore re-inserting an item
  /// beside an id it no longer has — drift declares no FK constraints, so a
  /// dangling id remains possible forever. Such a row is indexed and found
  /// exactly as it is today; this index neither creates nor hides it.
  ///
  /// Declared once and reused by `onCreate` and the v9 step, which is how this
  /// file keeps a fresh install and an upgraded one identical for the shape it
  /// owns here — the named index, not the whole table, which drift creates the
  /// same way from v1 in both paths.
  static const _createLineItemTransactionIndex =
      'CREATE INDEX IF NOT EXISTS line_item_transaction '
      'ON line_items (transaction_id)';

  @override
  MigrationStrategy get migration => MigrationStrategy(
    // v1 shipped with drift's default createAll; keep that behaviour —
    // plus the raw partial index fresh installs would otherwise miss.
    // Both callbacks run inside a transaction; the mechanism and the drift
    // citations are on onUpgrade, and they apply to onCreate unchanged.
    // Per-table guards, not createAll: a crash between this transaction's
    // commit and the version pin re-enters onCreate against the tables it
    // just made, and createAll would throw "table already exists" forever.
    onCreate: (m) => transaction(
      () async {
        // createAll is not re-runnable: its generated index statements
        // carry no IF NOT EXISTS either. Skip anything sqlite_master
        // already has, so a crash in the version-pin window re-enters
        // cleanly instead of throwing on the second pass. Match both
        // type and name (SQLite identifiers are case-insensitive): a
        // name-only check would silently skip a required index if some
        // other object type happened to carry the same name.
        final existing =
            (await customSelect(
                  'SELECT type, name FROM sqlite_master '
                  "WHERE type IN ('table', 'index', 'view', 'trigger')",
                ).get())
                .map(
                  (r) =>
                      '${r.data['type']}:${(r.data['name'] as String).toLowerCase()}',
                )
                .toSet();
        String? entityType(DatabaseSchemaEntity e) => switch (e) {
          TableInfo() => 'table',
          Index() => 'index',
          ViewInfo() => 'view',
          Trigger() => 'trigger',
          _ => null,
        };
        for (final entity in allSchemaEntities) {
          final type = entityType(entity);
          if (type != null &&
              existing.contains('$type:${entity.entityName.toLowerCase()}')) {
            continue;
          }
          await m.create(entity);
        }
        await customStatement(_createExternalIndex);
        await customStatement(_createMerchantNameIndex);
        await customStatement(_createTotalBudgetIndex);
        await customStatement(_createLineItemTransactionIndex);
      },
    ),
    onUpgrade: (m, from, to) => transaction(
      () async {
        // drift calls onUpgrade from beforeOpen with no transaction of its own
        // (`db_base.dart:133` calls it bare, all lines verified against the
        // pinned drift 2.31.0) and writes `PRAGMA user_version` only after
        // beforeOpen returns — `helpers/engines.dart:522` opens with
        // `_BeforeOpeningExecutor`, then :526-527 `// set version now, after
        // migrations ran successfully` / `setSchemaVersion(currentVersion)`.
        // So every DELETE below autocommitted the moment it ran: a process
        // killed between step 1 and step 3, or a step that throws, left the
        // duplicate budgets and the orphan line items already deleted while
        // the store still reported v6 — and the next open re-ran the whole
        // block against data the previous attempt had already cut up.
        // Wrapping makes the migration body atomic: the deletes roll back with
        // the index, user_version is never advanced past them, and the next
        // launch starts from the store the person actually had. Drift
        // prescribes this shape (`query_builder/migration.dart:574-577`, the
        // `onUpgrade` example wrapping its steps in `transaction(`). Nesting
        // is safe — nothing here asks for a requireNew transaction, and
        // `_BeforeOpeningExecutor.beginTransactionInContext` defers to the base
        // executor (engines.dart:600-601).
        //
        // What the wrap does NOT make atomic is the version pin itself, and
        // the distinction is worth keeping straight: engines.dart:527 runs
        // after this transaction commits, on the same connection. A crash in
        // that narrow window leaves the data already migrated with
        // user_version still at the old number, and the next open re-runs the
        // steps. That is survivable rather than corrupt precisely because
        // every step here is idempotent — `_addColumnIfAbsent` reads
        // `table_info`, the indexes are `IF NOT EXISTS`, and the repoint UPDATE
        // is `OR IGNORE` — so re-running is a no-op, not a second rewrite.
        //
        // The v8 block below (the FX era stamp, #87) came in after this wrap
        // was written and belongs inside it for the same reason as v7: a
        // half-run pair of `ALTER TABLE`s would leave one column added and the
        // other missing, and the wrap makes that pair indivisible too.
        if (from < 2) {
          // #18 (spec §2.4): Manage screen stores an icon key per category.
          // sortOrder already shipped in v1. Guarded like the later steps:
          // the crash-between-commit-and-pin window re-runs this against a
          // store that already has the column.
          await _addColumnIfAbsent(m, categories, categories.icon);
        }
        if (from < 3) {
          // Hardening #23: watchMonth ranges on dateDays alone, which the
          // (accountId, dateDays) index cannot serve — dev installs get the
          // new index exactly as fresh installs do.
          await customStatement(
            'CREATE INDEX IF NOT EXISTS tx_date ON transactions (date_days)',
          );
        }
        if (from < 4) {
          // E3 §4 ("schema v2" in the design doc; drift v4): goals first so the
          // transactions.goal_id FK target exists, then rules, then the new
          // budget columns, then swap the month-unique index for the
          // period-unique one. Existing rows default to 'monthly' — identical
          // semantics to v3.
          await _createTableIfAbsent(m, goals);
          await _createTableIfAbsent(m, recurringRules);
          await _addColumnIfAbsent(m, budgets, budgets.periodType);
          await _addColumnIfAbsent(m, budgets, budgets.rolloverCapMinor);
          await _addColumnIfAbsent(m, transactions, transactions.goalId);
          await customStatement('DROP INDEX IF EXISTS budget_month');
          await customStatement(
            'CREATE UNIQUE INDEX IF NOT EXISTS budget_month_period '
            'ON budgets (category_id, year_month, period_type)',
          );
        }
        if (from < 5) {
          // B6 (spec §2.4 editor): goals gained a note. Upgrades below 4
          // create the table with the column already present, so re-running
          // through here is safe via the same table_info check as v4.
          await _addColumnIfAbsent(m, goals, goals.note);
        }
        if (from < 6) {
          // E5 §5: OFX FITID for idempotent statement re-imports. Partial
          // unique index is raw SQL by necessity; the table_info guard keeps
          // the step re-runnable like v5's.
          await _addColumnIfAbsent(m, transactions, transactions.externalId);
          await customStatement(_createExternalIndex);
        }
        if (from < 7) {
          // Review 2026-12-12 repair pass. Every statement is idempotent — the
          // schema-rewind case in perf_regression_test re-runs these steps.
          //
          // 1. Total budgets could duplicate (see [_createTotalBudgetIndex]):
          //    `setBudget` read then wrote without a transaction, and nothing
          //    in the schema stopped two rows. Collapse to the newest row per
          //    (month, period) — the last write is the value the user asked
          //    for — before the index makes it impossible.
          await _dedupeTotalBudgets();
          await customStatement(_createTotalBudgetIndex);

          // 2. Orphan line items. `deleteEntry` removes the transaction and
          //    nothing cascades (drift declares no FK constraints), so items
          //    survived their own transaction and kept showing up in per-item
          //    aggregates. Sweep what the undo path left behind.
          await customStatement(
            'DELETE FROM line_items WHERE transaction_id NOT IN '
            '(SELECT id FROM transactions)',
          );

          // 3. Payees duplicated by case. Repoint transactions onto the
          //    oldest row of each case-group, then drop the twins, before the
          //    expression index makes the shape impossible.
          await _mergeMerchantCaseDuplicates();
          await customStatement(_createMerchantNameIndex);
        }
        if (from < 8) {
          // #87 option A (owner ruling 2026-12-24): give the FX snapshot a
          // reference point. `base_currency_code` records which base a stamped
          // row was priced against; `base_amount_prev` is the undo slot that
          // keeps a re-price a reversible edit instead of a one-way rewrite.
          //
          // What this step deliberately does NOT do is rewrite the amounts the
          // old sweep formula mis-stamped. That rewrite is safe only where the
          // row's era is known, and for a v7-and-earlier row it is not:
          // `settings` is (key, value) with no timestamp and `setBaseCurrency`
          // keeps no history, so an install that changed base leaves no trace
          // of when. The bug signature — `base_amount_minor` equal to
          // amount_minor × fx_rate with the scale factor missing — is *shared*
          // by correctly stamped rows whenever the then-base and the quote had
          // the same digit count: a EUR row priced while the base was USD is
          // correct at ×1, and on a device now set to JPY this migration would
          // multiply it by 0.01. So the repair waits for the era stamp to
          // accumulate, rather than guessing at rows this bump cannot date.
          // Both adds are table_info-guarded, so a half-applied v8 completes on
          // the next open.
          await _addColumnIfAbsent(
            m,
            transactions,
            transactions.baseCurrencyCode,
          );
          await _addColumnIfAbsent(
            m,
            transactions,
            transactions.baseAmountPrev,
          );
        }
        if (from < 9) {
          // #91: the index on `line_items.transaction_id`. Schema only — no row
          // is read, rewritten, or removed. It needs no cleanup pass in front of
          // it the way v4 and v7 did, and the reason is the statement's own
          // rule rather than any property of the data: an ordinary index
          // accepts duplicate keys, so nothing already stored can make this
          // CREATE fail — unlike the unique indexes above, which v7 had to
          // dedupe first because a surviving duplicate would have stopped the
          // migration mid-flight.
          // `IF NOT EXISTS` keeps it re-runnable through the version-pin window
          // described at the top of this callback, and an install that skips no
          // versions gets the identical shape from `onCreate`.
          await customStatement(_createLineItemTransactionIndex);
        }
      },
    ),
    // v2: icon key on categories (Manage screen, #18). Line items remain a
    // feature flag — the table shipped in v1 (decision 2), not a migration.
    // v3: tx_date index for the month query (hardening #23).
    // v4: E3 — Goals, RecurringRules, budget periodType/rolloverCapMinor,
    //     transactions.goalId, budget_month → budget_month_period (#33).
    // v5: goals.note for the B6 goals editor (#37).
    // v6: transactions.externalId + tx_account_external partial index —
    //     OFX FITID dedupe (E5 §5).
    // v7: repair pass — total-budget dedupe + partial unique index, orphan
    //     line_items sweep, payee case-merge + normalised unique index.
    //     Owner ruling 2026-12-12: a few users today, re-import acceptable.
    // v8: transactions.base_currency_code + base_amount_prev — the FX era
    //     stamp (#87 option A, owner ruling 2026-12-24). Schema only: the
    //     mis-stamped amounts are left alone on purpose, see the v8 block.
    // v9: line_item_transaction index on line_items.transaction_id (#91) —
    //     the reads that join items to their transaction were scanning the
    //     table. Schema only, no data touched, no dedupe needed.
  );

  /// Keeps the newest total-budget row per (year_month, period_type); see
  /// [_createTotalBudgetIndex] for why these could exist at all.
  Future<void> _dedupeTotalBudgets() async {
    final groups = await customSelect(
      'SELECT year_month, period_type, MAX(id) AS keep FROM budgets '
      'WHERE category_id IS NULL GROUP BY year_month, period_type '
      'HAVING COUNT(*) > 1',
    ).get();
    for (final g in groups) {
      await customStatement(
        'DELETE FROM budgets WHERE category_id IS NULL AND year_month = ? '
        'AND period_type = ? AND id <> ?',
        [g.data['year_month'], g.data['period_type'], g.data['keep']],
      );
    }
  }

  /// One payee per normalised name (see [_createMerchantNameIndex]). The
  /// oldest row of a case-group keeps the id and the display spelling, so
  /// history and the autocomplete list both stay stable.
  ///
  /// Grouping is SQLite `LOWER(TRIM(name))`, so it merges ASCII case only —
  /// the same fold the index and `LedgerRepository.merchantKey` use. `MÜLLER
  /// GMBH` and `Müller GmbH` are not merged and remain two payees; that is the
  /// collation, and the three sites agree about it rather than each folding
  /// differently.
  Future<void> _mergeMerchantCaseDuplicates() async {
    final groups = await customSelect(
      'SELECT LOWER(TRIM(name)) AS k, MIN(id) AS keep FROM merchants '
      'GROUP BY k HAVING COUNT(*) > 1',
    ).get();
    for (final g in groups) {
      final k = g.data['k'] as String;
      final keep = g.data['keep'] as int;
      final twins = await customSelect(
        'SELECT id FROM merchants WHERE LOWER(TRIM(name)) = ? AND id <> ?',
        variables: [Variable<String>(k), Variable<int>(keep)],
      ).get();
      for (final t in twins) {
        final id = t.data['id'] as int;
        // OR IGNORE: a row whose target already has this payee under the
        // other spelling simply loses the reference rather than failing the
        // whole migration.
        await customStatement(
          'UPDATE transactions SET merchant_id = ? WHERE merchant_id = ?',
          [keep, id],
        );
        // No `OR IGNORE`, and no cleanup delete of "transactions the update
        // could not repoint": under this schema the update always succeeds
        // (the column is nullable and nothing constrains it), so such a delete
        // would be dead code today and a silent way to lose transactions the
        // day a constraint is added. If the merchant row somehow still has
        // referents, deleting it must fail loudly instead.
        await customStatement('DELETE FROM merchants WHERE id = ?', [id]);
      }
    }
  }

  /// SQLite has no `ADD COLUMN IF NOT EXISTS`, and the from<4 step re-runs
  /// over databases that already carry the column (the schema-rewind case
  /// perf_regression_test pins). Check table_info first; skipping an existing
  /// column keeps the whole step re-runnable, matching v3's IF NOT EXISTS.
  Future<void> _addColumnIfAbsent(
    Migrator m,
    TableInfo table,
    GeneratedColumn<Object> column,
  ) async {
    final present = await customSelect(
      "PRAGMA table_info('${table.actualTableName}')",
    ).get();
    if (present.every((row) => row.data['name'] != column.name)) {
      await m.addColumn(table, column);
    }
  }

  /// Drift has no `CREATE TABLE IF NOT EXISTS`, and the from<4 step re-runs
  /// over databases that already carry the table (the crash-between-commit-
  /// and-version-pin window described at the top of this callback). Check
  /// sqlite_master first; skipping an existing table keeps the step
  /// re-runnable, matching the guarded column adds.
  Future<void> _createTableIfAbsent(Migrator m, TableInfo table) async {
    final present = await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = '${table.actualTableName}'",
    ).get();
    if (present.isEmpty) {
      await m.createTable(table);
    }
  }
}
