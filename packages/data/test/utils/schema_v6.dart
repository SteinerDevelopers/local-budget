// Steiner Budget — the v6 schema a real v6 build wrote, for migration fixtures.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:sqlite3/sqlite3.dart';

/// The complete schema of a store created by a **v6** build, as SQLite stored it,
/// plus the rows [seedV6Store] lays on top of it.
///
/// Where these statements come from — and how to check the claim without trusting
/// this file: `1250850` is the last commit whose `AppDatabase` reported
/// `int get schemaVersion => 6` (the next commit that touches it, `fd79ea4`, is the
/// v7 step: "one payee, one total budget, and deletes that clean up after
/// themselves"). Check out `1250850`, run `dart pub get --offline` in
/// `packages/data`, open a store with **that checkout's own**
/// `AppDatabase.openFile(...)`, and dump
/// `SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL`. That prints
/// 14 objects at `PRAGMA user_version = 6` — 13 below, plus the `sqlite_sequence`
/// SQLite creates by itself the moment a row lands in an `AUTOINCREMENT` table,
/// which is why it is not written here as a statement. The dump taken 2026-12-25 is
/// session scratch (`/tmp/v6_schema.txt`); the reproduction above is the durable
/// half of the claim.
///
/// Scope it honestly: this is **one** store created by **that** commit on **that**
/// host, not a survey of what every phone carries. What makes it trustworthy is not
/// this header but `schema_v6_fixture_test.dart`, which fails if the pinned text
/// stops turning into a current install through the migration the repo actually
/// ships.
///
/// One more limit, found by the review lane and verified in the source: this is the
/// shape of a store **created** at v6, not of one that **reached** v6 by upgrading.
/// The upgrade path creates `budget_month_period` with the raw statement
/// `'CREATE UNIQUE INDEX IF NOT EXISTS budget_month_period …'` (`database.dart:196`)
/// while a fresh install gets drift's text without `IF NOT EXISTS`
/// (`database.g.dart:4472`), and SQLite stores the statement as executed. So the
/// byte-for-byte comparison in the test is a claim about the fresh-at-v6 provenance
/// only — the one a v6 build leaves on a device that installed it, and the shape the
/// sweeps read, since both carry the same constraints.
///
/// What this file exists for, and what the v7 fixture cannot do: the v7 repair pass
/// is gated `if (from < 7)` (`database.dart:213`), so a store that starts **at** v7
/// has already been through it and carries the two UNIQUE indexes that make its
/// input impossible (`merchant_name_key`, `budget_total_month_period`). v6 is the
/// shape where that input still fits: `merchants.name` is plain `UNIQUE`, so `'Café
/// Nord'` and `'café nord '` coexist until `LOWER(TRIM())` folds them, and
/// `budget_month_period` is `UNIQUE (category_id, year_month, period_type)` where
/// SQLite treats NULL as distinct — so two total budgets for one month are legal.
/// The rows below are exactly those shapes, which is why they are hand-written.
const List<String> kV6SchemaDdl = <String>[
  'CREATE TABLE "accounts" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "currency_code" TEXT NOT NULL, '
      '"is_archived" INTEGER NOT NULL DEFAULT 0 CHECK ("is_archived" IN (0, 1)), '
      '"created_at_ms" INTEGER NOT NULL)',
  'CREATE TABLE "budgets" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"category_id" INTEGER NULL, "year_month" TEXT NOT NULL, '
      '"limit_minor" INTEGER NOT NULL, "currency_code" TEXT NOT NULL, '
      '"period_type" TEXT NOT NULL DEFAULT \'monthly\', '
      '"rollover_cap_minor" INTEGER NULL)',
  'CREATE TABLE "categories" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "parent_id" INTEGER NULL, '
      '"sort_order" INTEGER NOT NULL DEFAULT 0, "color_hint" INTEGER NULL, '
      '"icon" TEXT NULL, "is_income" INTEGER NOT NULL DEFAULT 0 '
      'CHECK ("is_income" IN (0, 1)))',
  'CREATE TABLE "goals" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "target_minor" INTEGER NULL, '
      '"currency_code" TEXT NOT NULL, "icon" TEXT NULL, "note" TEXT NULL, '
      '"archived" INTEGER NOT NULL DEFAULT 0 CHECK ("archived" IN (0, 1)), '
      '"created_at_ms" INTEGER NOT NULL)',
  'CREATE TABLE "line_items" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"transaction_id" INTEGER NOT NULL, "position" INTEGER NOT NULL DEFAULT 0, '
      '"name" TEXT NOT NULL, "quantity" REAL NULL, '
      '"unit_price_minor" INTEGER NULL, "currency_code" TEXT NOT NULL)',
  'CREATE TABLE "merchants" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL UNIQUE)',
  'CREATE TABLE "recurring_rules" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "amount_minor" INTEGER NOT NULL, '
      '"currency_code" TEXT NOT NULL, "category_id" INTEGER NULL, '
      '"frequency" TEXT NOT NULL, "day_of_month" INTEGER NULL, '
      '"day_of_week" INTEGER NULL, "start_ms" INTEGER NOT NULL, '
      '"next_due_ms" INTEGER NOT NULL, '
      '"notify" INTEGER NOT NULL DEFAULT 1 CHECK ("notify" IN (0, 1)), '
      '"archived" INTEGER NOT NULL DEFAULT 0 CHECK ("archived" IN (0, 1)))',
  'CREATE TABLE "settings" ("key" TEXT NOT NULL, "value" TEXT NOT NULL, '
      'PRIMARY KEY ("key"))',
  'CREATE TABLE "transactions" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"account_id" INTEGER NOT NULL, "category_id" INTEGER NULL, '
      '"merchant_id" INTEGER NULL, "date_days" INTEGER NOT NULL, '
      '"amount_minor" INTEGER NOT NULL, "currency_code" TEXT NOT NULL, '
      '"base_amount_minor" INTEGER NULL, "fx_rate" REAL NULL, "note" TEXT NULL, '
      '"image_ref" TEXT NULL, "source" TEXT NOT NULL, '
      '"is_income" INTEGER NOT NULL DEFAULT 0 CHECK ("is_income" IN (0, 1)), '
      '"goal_id" INTEGER NULL, "external_id" TEXT NULL)',
  'CREATE UNIQUE INDEX budget_month_period ON budgets '
      '(category_id, year_month, period_type)',
  'CREATE INDEX tx_account_date ON transactions (account_id, date_days)',
  'CREATE UNIQUE INDEX tx_account_external ON transactions '
      '(account_id, external_id) WHERE external_id IS NOT NULL',
  'CREATE INDEX tx_date ON transactions (date_days)',
];

/// Rows in the shapes a v6 store could hold and a v7 store cannot.
///
/// Unlike the v7 fixture, none of these rows came off a writer. They are
/// hand-written **in the shape v6's constraints permitted**, because that shape is
/// the point: it is the input the v7 repair pass consumes, and no v7-or-later path
/// can produce it (#101 records the measurement — seeding `'café nord '` beside
/// `'Café Nord'` into a pinned v7 store throws `SqliteException(2067)` on
/// `merchant_name_key`). What they are written *against* is not invented: every
/// column, default and CHECK above is the dumped v6 text, and each INSERT names its
/// columns so a wrong guess fails loudly on a NOT NULL instead of silently.
///
/// The three inputs, and what each one is here to make the migration prove:
///
/// * **Payees duplicated by case** — ids 1 and 2 fold to the same
///   `LOWER(TRIM(name))`. `_mergeMerchantCaseDuplicates` keeps `MIN(id)` and
///   repoints transactions onto it, so 1 survives with its spelling and 2's row
///   must end up owned by 1. Ids 3 and 4 are the fold's documented limit
///   (`MÜLLER GMBH` vs `Müller GmbH`: SQLite's `LOWER` is ASCII-only, so they are
///   *not* one payee) and transaction 2 must still point at 4 afterwards.
/// * **Duplicate total budgets** — ids 1 and 2 are both `category_id IS NULL` for
///   `('2026-05', 'monthly')`, which v6's index allows because NULLs are distinct.
///   `_dedupeTotalBudgets` keeps `MAX(id)`, so 2 survives at 75000 and 1 is gone.
///   Id 3 is a *category* budget and id 4 is a total budget on a different
///   `period_type`; both must be untouched, which is what pins the group key
///   rather than just the count.
/// * **Orphan item lines** — id 2 points at transaction 999, which does not exist.
///   The v7 sweep deletes it. Ids 1 and 3 have real transactions and must survive,
///   so the sweep cannot be satisfied by emptying the table.
///
/// `goals`, `recurring_rules` and the second category are witnesses: rows the v7
/// step must not touch at all, counted before and after.
const List<String> kV6FixtureRows = <String>[
  "INSERT INTO settings (key, value) VALUES ('base_currency', 'USD')",
  'INSERT INTO accounts (id, name, currency_code, is_archived, created_at_ms) '
      "VALUES (1, 'Cash', 'USD', 0, 1780000000000)",
  "INSERT INTO categories (id, name, sort_order, is_income) VALUES (1, 'Food', 0, 0)",
  "INSERT INTO categories (id, name, sort_order, is_income) VALUES (2, 'Housing', 1, 0)",
  // --- payee case-group: 1 and 2 fold together, 3 and 4 must not ---
  "INSERT INTO merchants (id, name) VALUES (1, 'Café Nord')",
  "INSERT INTO merchants (id, name) VALUES (2, 'café nord ')",
  "INSERT INTO merchants (id, name) VALUES (3, 'MÜLLER GMBH')",
  "INSERT INTO merchants (id, name) VALUES (4, 'Müller GmbH')",
  // --- transactions: one on the twin, one on the non-folding pair, one on the
  //     keeper already, one with no payee at all ---
  'INSERT INTO transactions (id, account_id, category_id, merchant_id, date_days, '
      'amount_minor, currency_code, base_amount_minor, fx_rate, source, is_income) '
      "VALUES (1, 1, 1, 2, 20000, 1000, 'EUR', 930, 0.93, 'manual', 0)",
  'INSERT INTO transactions (id, account_id, category_id, merchant_id, date_days, '
      'amount_minor, currency_code, source, is_income) '
      "VALUES (2, 1, 1, 4, 20001, 2500, 'EUR', 'manual', 0)",
  'INSERT INTO transactions (id, account_id, category_id, merchant_id, date_days, '
      'amount_minor, currency_code, source, is_income) '
      "VALUES (3, 1, 1, 1, 20002, 700, 'USD', 'manual', 0)",
  'INSERT INTO transactions (id, account_id, date_days, amount_minor, '
      "currency_code, source, is_income) VALUES (4, 1, 20003, 450, 'USD', 'manual', 0)",
  // --- total-budget duplicates v6 allowed, plus the two rows that are not in
  //     the group and must survive the dedupe ---
  'INSERT INTO budgets (id, category_id, year_month, limit_minor, currency_code, '
      "period_type) VALUES (1, NULL, '2026-05', 50000, 'USD', 'monthly')",
  'INSERT INTO budgets (id, category_id, year_month, limit_minor, currency_code, '
      "period_type) VALUES (2, NULL, '2026-05', 75000, 'USD', 'monthly')",
  'INSERT INTO budgets (id, category_id, year_month, limit_minor, currency_code, '
      "period_type) VALUES (3, 1, '2026-05', 40000, 'USD', 'monthly')",
  'INSERT INTO budgets (id, category_id, year_month, limit_minor, currency_code, '
      "period_type) VALUES (4, NULL, '2026-05', 60000, 'USD', 'weekly')",
  // --- item lines: 1 and 3 owned, 2 orphaned ---
  'INSERT INTO line_items (id, transaction_id, position, name, quantity, '
      "unit_price_minor, currency_code) VALUES (1, 1, 0, 'Espresso', 2.0, 350, 'EUR')",
  'INSERT INTO line_items (id, transaction_id, position, name, quantity, '
      "unit_price_minor, currency_code) VALUES (2, 999, 0, 'Ghost', 1.0, 100, 'USD')",
  'INSERT INTO line_items (id, transaction_id, position, name, quantity, '
      "unit_price_minor, currency_code) VALUES (3, 3, 0, 'Bean', 1.0, 900, 'USD')",
  // --- witnesses the v7 step has no business touching ---
  'INSERT INTO goals (id, name, target_minor, currency_code, archived, '
      "created_at_ms) VALUES (1, 'Emergency fund', 500000, 'USD', 0, 1780000000000)",
  'INSERT INTO recurring_rules (id, name, amount_minor, currency_code, category_id, '
      "frequency, start_ms, next_due_ms, notify, archived) VALUES (1, 'Rent', 120000, "
      "'USD', 2, 'monthly', 1780000000000, 1782592000000, 1, 0)",
];

/// Creates [path] as a store a v6 build would have left behind: the pinned objects,
/// the pinned rows, and `user_version = 6`.
///
/// Raw SQLite on purpose. Opening it with drift at this point would run the
/// migrations, and the whole reason the file exists is to be the thing that has not
/// been through them yet.
///
/// One transaction, because a fixture that half-applies is worse than no fixture.
/// `PRAGMA user_version` is transactional in SQLite (measured 2026-12-25 for the v7
/// fixture: it reads 7 inside the transaction and 0 after `ROLLBACK`, on disk as
/// well), so the version and the schema it describes commit together or not at all.
Future<void> seedV6Store(String path, {bool withRows = true}) async {
  final db = sqlite3.open(path);
  try {
    db.execute('BEGIN');
    for (final ddl in kV6SchemaDdl) {
      db.execute(ddl);
    }
    if (withRows) {
      for (final row in kV6FixtureRows) {
        db.execute(row);
      }
    }
    db.execute('PRAGMA user_version = 6');
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  } finally {
    db.dispose();
  }
}
