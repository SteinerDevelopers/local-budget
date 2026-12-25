// Steiner Budget — the v7 schema a real v7 build wrote, for migration fixtures.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:sqlite3/sqlite3.dart';

/// The complete schema of a store created by a **v7** build, as SQLite stored it,
/// plus the rows [seedV7Store] lays down on top of it.
///
/// Where these statements come from — and how to check the claim without trusting
/// this file: check out the last commit whose `AppDatabase.kSchemaVersion` was 7
/// (`989c687`; the next one that touches it, `815f85c`, is the v8 step), run
/// `dart pub get --offline` in `packages/data`, open a store with that checkout's
/// own `AppDatabase.openFile(...)`, and dump
/// `SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL`. What that
/// prints is what that build left behind, and it is what is pinned below — 15
/// objects, `PRAGMA user_version = 7`.
///
/// The dump taken 2026-12-25 is kept at `/tmp/v7_schema.txt` (session scratch, not
/// in the repo); the reproduction above is the durable half of the claim. Scope it
/// honestly: this is **one** store created by **that** commit on **that** host, not a
/// survey of what every phone carries. What makes it trustworthy is not the sentence
/// in this header but `schema_v7_fixture_test.dart`, which fails if the pinned text
/// stops turning into a current install through the migration this repo actually
/// ships — a pin that drifted from reality would have to keep doing that by luck.
///
/// Why pin text instead of generating the starting point from the current build,
/// which is what this test suite used to do: the rewind built a current store,
/// dropped `base_currency_code` and `base_amount_prev`, and set `user_version = 7`.
/// Dumped side by side on 2026-12-25 (`/tmp/synth7_schema.txt` against
/// `/tmp/v7_schema.txt`), that rewind held **16** objects where real v7 holds 15, and
/// the one extra was `line_item_transaction`, the index v9 (#91) adds. A file no v7
/// build could produce, and against it the v9 step that creates that index has
/// nothing to do. The rewind could not catch a v7 object the current build stopped
/// making, and it quietly skipped one it had already made.
///
/// Editing rule for the list below: an entry here is a claim about a v7 file, not
/// about the current schema. If `kSchemaVersion` moves to 10, this list still says
/// what v7 was. `schema_v7_fixture_test.dart` fails if these statements stop
/// producing a store that the real migration turns into a fresh current install,
/// so a pin edited to flatter a migration is caught rather than believed.
const List<String> kV7SchemaDdl = <String>[
  'CREATE TABLE "accounts" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "currency_code" TEXT NOT NULL, '
      '"is_archived" INTEGER NOT NULL DEFAULT 0 CHECK ("is_archived" IN (0, 1)), '
      '"created_at_ms" INTEGER NOT NULL)',
  'CREATE TABLE "categories" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "parent_id" INTEGER NULL, '
      '"sort_order" INTEGER NOT NULL DEFAULT 0, "color_hint" INTEGER NULL, '
      '"icon" TEXT NULL, "is_income" INTEGER NOT NULL DEFAULT 0 '
      'CHECK ("is_income" IN (0, 1)))',
  'CREATE TABLE "merchants" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL UNIQUE)',
  'CREATE TABLE "transactions" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"account_id" INTEGER NOT NULL, "category_id" INTEGER NULL, '
      '"merchant_id" INTEGER NULL, "date_days" INTEGER NOT NULL, '
      '"amount_minor" INTEGER NOT NULL, "currency_code" TEXT NOT NULL, '
      '"base_amount_minor" INTEGER NULL, "fx_rate" REAL NULL, "note" TEXT NULL, '
      '"image_ref" TEXT NULL, "source" TEXT NOT NULL, '
      '"is_income" INTEGER NOT NULL DEFAULT 0 CHECK ("is_income" IN (0, 1)), '
      '"goal_id" INTEGER NULL, "external_id" TEXT NULL)',
  'CREATE TABLE "budgets" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"category_id" INTEGER NULL, "year_month" TEXT NOT NULL, '
      '"limit_minor" INTEGER NOT NULL, "currency_code" TEXT NOT NULL, '
      '"period_type" TEXT NOT NULL DEFAULT \'monthly\', '
      '"rollover_cap_minor" INTEGER NULL)',
  'CREATE TABLE "line_items" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"transaction_id" INTEGER NOT NULL, "position" INTEGER NOT NULL DEFAULT 0, '
      '"name" TEXT NOT NULL, "quantity" REAL NULL, '
      '"unit_price_minor" INTEGER NULL, "currency_code" TEXT NOT NULL)',
  'CREATE TABLE "settings" ("key" TEXT NOT NULL, "value" TEXT NOT NULL, '
      'PRIMARY KEY ("key"))',
  'CREATE TABLE "goals" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "target_minor" INTEGER NULL, '
      '"currency_code" TEXT NOT NULL, "icon" TEXT NULL, "note" TEXT NULL, '
      '"archived" INTEGER NOT NULL DEFAULT 0 CHECK ("archived" IN (0, 1)), '
      '"created_at_ms" INTEGER NOT NULL)',
  'CREATE TABLE "recurring_rules" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, '
      '"name" TEXT NOT NULL, "amount_minor" INTEGER NOT NULL, '
      '"currency_code" TEXT NOT NULL, "category_id" INTEGER NULL, '
      '"frequency" TEXT NOT NULL, "day_of_month" INTEGER NULL, '
      '"day_of_week" INTEGER NULL, "start_ms" INTEGER NOT NULL, '
      '"next_due_ms" INTEGER NOT NULL, '
      '"notify" INTEGER NOT NULL DEFAULT 1 CHECK ("notify" IN (0, 1)), '
      '"archived" INTEGER NOT NULL DEFAULT 0 CHECK ("archived" IN (0, 1)))',
  'CREATE UNIQUE INDEX budget_month_period ON budgets '
      '(category_id, year_month, period_type)',
  'CREATE UNIQUE INDEX budget_total_month_period ON budgets '
      '(year_month, period_type) WHERE category_id IS NULL',
  'CREATE UNIQUE INDEX merchant_name_key ON merchants (LOWER(TRIM(name)))',
  'CREATE INDEX tx_account_date ON transactions (account_id, date_days)',
  'CREATE UNIQUE INDEX tx_account_external ON transactions '
      '(account_id, external_id) WHERE external_id IS NOT NULL',
  'CREATE INDEX tx_date ON transactions (date_days)',
];

/// Rows in the shape a v7 build left, laid on top of the schema above.
///
/// Two provenances, and they are worth telling apart:
///
/// * The `settings`, `accounts` and `transactions` rows are the **row image the v7
///   writer produced**: the same script that dumped the schema created them through
///   that checkout's own `LedgerRepository` (`setBaseCurrency('USD')`,
///   `createAccount(name: 'Cash', …)`, then two `addTransaction` calls — €10.00 at
///   `fxRate: 0.93`, then an unpriced €7.00) and dumped the result
///   (`/tmp/v7rows`, 2026-12-25). Hence `source` spelled `manual`, `date_days` 20807
///   (2026-12-20), `base_amount_minor` 930 on the priced row and NULL on the other.
///   Nothing was invented into them: the v7 table has nowhere to put an FX era, and
///   the writer filled no column that is not here.
/// * The `categories`, `merchants`, `budgets` and `line_items` rows are **hand
///   written in that shape** so the migration upgrades real rows instead of empty
///   tables — a payee with a transaction pointing at it, a total budget and a
///   category budget, an item with its transaction and an item without one.
///
/// What the fixture does **not** contain, and cannot: duplicate payees, duplicate
/// total budgets, or an item line whose transaction is gone. All three are the input
/// to the v7 step's cleanups, and a store already **at** v7 has been through that
/// step — the block is `if (from < 7)` (`database.dart:211`), and reaching v7 is what
/// ran it. Two of the three are then unrepresentable outright: v7 carries
/// `merchant_name_key` and `budget_total_month_period`, both UNIQUE, and seeding
/// `INSERT INTO merchants (id, name) VALUES (2, 'café nord ')` beside `'Café Nord'`
/// fails with `SqliteException(2067) UNIQUE constraint failed: index
/// 'merchant_name_key'` (measured 2026-12-25). The third is stopped at the source:
/// `deleteEntry` removes an entry's item lines with it (`ledger_repository.dart:1751-
/// 1772`, "The v7 sweep cleans the past; this is what stops the store from
/// manufacturing the damage"), so nothing at v7 or later produces an orphan.
///
/// The honest consequence for this file: **the v7 cleanups cannot be exercised from a
/// v7 fixture**, and rows that pretend otherwise would build the same kind of
/// impossible file this packet exists to delete. Exercising them needs a pre-v7
/// fixture, which is its own packet. From here the migration has two steps to run —
/// v8's two columns and v9's index — and the rows below are there so those steps
/// upgrade real data instead of empty tables, and so v9's index gets rows behind it.
const List<String> kV7FixtureRows = <String>[
  // --- the dumped writer rows ---
  "INSERT INTO settings (key, value) VALUES ('base_currency', 'USD')",
  'INSERT INTO accounts (id, name, currency_code, is_archived, created_at_ms) '
      "VALUES (1, 'Cash', 'USD', 0, 1798158974275)",
  'INSERT INTO transactions (id, account_id, merchant_id, date_days, amount_minor, '
      'currency_code, base_amount_minor, fx_rate, source, is_income) '
      "VALUES (1, 1, 1, 20807, 1000, 'EUR', 930, 0.93, 'manual', 0)",
  'INSERT INTO transactions (id, account_id, date_days, amount_minor, '
      'currency_code, source, is_income) '
      "VALUES (2, 1, 20807, 700, 'EUR', 'manual', 0)",
  // --- hand-written v7-shaped rows, so the migration is not upgrading empties ---
  'INSERT INTO categories (id, name, sort_order, is_income) '
      "VALUES (1, 'Food', 0, 0)",
  "INSERT INTO merchants (id, name) VALUES (1, 'Café Nord')",
  "INSERT INTO merchants (id, name) VALUES (2, 'BLUE BOTTLE')",
  'INSERT INTO budgets (id, category_id, year_month, limit_minor, currency_code, '
      "period_type) VALUES (1, NULL, '2026-12', 150000, 'EUR', 'monthly')",
  'INSERT INTO budgets (id, category_id, year_month, limit_minor, currency_code, '
      "period_type) VALUES (2, 1, '2026-12', 40000, 'EUR', 'monthly')",
  'INSERT INTO line_items (id, transaction_id, position, name, quantity, '
      "unit_price_minor, currency_code) VALUES (1, 1, 0, 'Espresso', 2.0, 350, 'EUR')",
];

/// Creates [path] as a store a v7 build would have left behind: the pinned objects,
/// the pinned rows, and `user_version = 7`.
///
/// Raw SQLite on purpose. Opening this with drift at this point would run the
/// migrations, and the whole reason the file exists is to be the thing that has
/// not been through them yet.
///
/// One transaction, because a fixture that half-applies is worse than no fixture: it
/// looks like a v7 file and holds a partial one. `PRAGMA user_version` is transactional
/// in SQLite — measured 2026-12-25, it reads 7 inside the transaction and 0 after
/// `ROLLBACK`, on disk as well — so the version and the schema it describes commit
/// together or not at all.
Future<void> seedV7Store(String path, {bool withRows = true}) async {
  final db = sqlite3.open(path);
  try {
    db.execute('BEGIN');
    for (final ddl in kV7SchemaDdl) {
      db.execute(ddl);
    }
    if (withRows) {
      for (final row in kV7FixtureRows) {
        db.execute(row);
      }
    }
    db.execute('PRAGMA user_version = 7');
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  } finally {
    db.dispose();
  }
}
