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

import 'package:core/core.dart';
import 'package:data/data.dart' show Transactions;
import 'package:data/src/database.dart';
import 'package:data/src/sql_errors.dart';
import 'package:data/src/tables.dart' show Transactions;
import 'package:drift/drift.dart';

/// Calendar helpers — dates are stored as epoch days (UTC midnight) so month
/// math never drifts with device timezones.
/// Persistence-layer name for the one epoch-day ruler (core `epochDay`).
/// The name stays because callers and tests across this package speak it; the
/// arithmetic now lives in one place — review 2026-12-15 SHOULD-2 counted
/// seven private re-derivations of this expression across the layers.
int epochDayOf(DateTime d) => epochDay(d);

DateTime dateFromEpochDay(int days) => DateTime.fromMillisecondsSinceEpoch(
  days * Duration.millisecondsPerDay,
  isUtc: true,
);

/// A UTC calendar day read back as a local calendar day — same Y/M/D at
/// local midnight, so ledger day headers never shift a day west/east of UTC.
DateTime _localDay(DateTime utcDay) =>
    DateTime(utcDay.year, utcDay.month, utcDay.day);

/// `2026-11` -> inclusive epoch-day bounds of that calendar month.
({int fromDays, int toDays}) monthRange(String yearMonth) {
  final parts = yearMonth.split('-');
  if (parts.length != 2 ||
      parts[0].length != 4 ||
      parts[1].length != 2 ||
      int.tryParse(parts[0]) == null ||
      int.tryParse(parts[1]) == null) {
    throw ArgumentError('yearMonth must look like 2026-11, got: $yearMonth');
  }
  final y = int.parse(parts[0]);
  final m = int.parse(parts[1]);
  if (m < 1 || m > 12) throw ArgumentError('bad month in $yearMonth');
  final start = DateTime.utc(y, m);
  final end = DateTime.utc(y, m + 1).subtract(const Duration(days: 1));
  return (fromDays: epochDayOf(start), toDays: epochDayOf(end));
}

String yearMonthOf(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}';

/// Thin, typed gateway over the schema — the only write path the app uses.
/// A base-currency month total, with the honest tail attached to it.
///
/// [unpricedRows] counts foreign-currency rows this total could not convert
/// because they carry no FX snapshot. Goal movements are excluded from [minor]
/// *and* from the count — they are transfers, not spend (§3.5), and counting one
/// as "could not price" would report a healthy ledger as damaged.
///
/// A non-zero count means [minor] is a **partial** total. A caller that ignores
/// the field is the exact failure the field exists to prevent: show the count,
/// or label the number as excluding what it could not price. There is no
/// production caller yet — owner ruling 2026-12-14, item 2, was to defuse the
/// aggregate before the first one arrives rather than let it inherit a throw.
final class BaseMonthTotal {
  const BaseMonthTotal({required this.minor, required this.unpricedRows});

  /// Minor units of everything this month could price.
  final int minor;

  /// Foreign rows skipped for want of an FX snapshot. Zero on a healthy ledger.
  final int unpricedRows;

  @override
  String toString() =>
      'BaseMonthTotal(minor: $minor, unpricedRows: $unpricedRows)';
}

class LedgerRepository {
  LedgerRepository(this.db);

  final AppDatabase db;

  static const settingBaseCurrency = 'base_currency';

  /// E3 §4: 'on' | 'off', absent = off (rollover is opt-in).
  static const settingBudgetRollover = 'budget_rollover';

  /// Epoch-ms of the last materialization pass (B5; §3.4 "one per open").
  static const settingBillsLastMaterializeMs = 'bills_last_materialize_ms';

  static const _periodValues = {'monthly', 'weekly', 'yearly'};

  // ---- accounts -----------------------------------------------------------

  Future<int> createAccount({
    required String name,
    required String currencyCode,
  }) async {
    if (Currency.find(currencyCode) == null) {
      throw ArgumentError('unknown currency: $currencyCode');
    }
    return db
        .into(db.accounts)
        .insert(
          AccountsCompanion.insert(
            name: name,
            currencyCode: currencyCode,
            createdAtMs: AppClock.now().millisecondsSinceEpoch,
          ),
        );
  }

  Future<List<Account>> accounts({bool includeArchived = false}) {
    final q = db.select(db.accounts)
      ..orderBy([(t) => OrderingTerm.asc(t.createdAtMs)]);
    if (!includeArchived) q.where((t) => t.isArchived.equals(false));
    return q.get();
  }

  /// How many ledger entries each account holds, in one grouped query.
  ///
  /// The management screen puts the number next to the name so *archive* and
  /// *delete* are chosen with the count visible rather than guessed, and the
  /// delete guard below re-reads the same thing the preview measured.
  Future<Map<int, int>> accountEntryCounts() async {
    final rows = await db
        .customSelect(
          'SELECT account_id AS accountId, COUNT(*) AS n FROM transactions '
          'GROUP BY account_id',
        )
        .get();
    return {for (final r in rows) r.read<int>('accountId'): r.read<int>('n')};
  }

  /// Renames an account. One column is written, on purpose: id, currency and
  /// `createdAtMs` cannot move, so a rename cannot smuggle an amount into a
  /// different currency or reorder the account list.
  ///
  /// Names are not unique and never were — `accounts.name` has no unique index
  /// and [createAccount] checks nothing — so renaming onto a name another
  /// account already holds is allowed, and the two stay distinct by id.
  Future<void> renameAccount(int id, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'an account needs a name');
    }
    await (db.update(db.accounts)..where((t) => t.id.equals(id))).write(
      AccountsCompanion(name: Value(trimmed)),
    );
  }

  /// Hides or restores an account without touching one entry.
  ///
  /// This is what `isArchived` was created for and what the app never
  /// exposed: [accounts] has filtered on the column since the first
  /// migration while nothing in the codebase could ever set it, so an account
  /// the user stopped using had no honest ending short of deleting it — and
  /// for an account with history, deletion is exactly the operation issue #64
  /// has not ruled on (which currency a General fallback account would
  /// carry). Archiving answers the same user need with no money semantics at
  /// all, which is why it lands first.
  ///
  /// The last *active* account is refused: every entry needs an account, and
  /// with none left the next [defaultAccount] call would silently invent one
  /// in the base currency instead of asking. Refusing is also reversible,
  /// which a silent seed is not.
  Future<void> setAccountArchived(int id, {required bool archived}) async {
    if (!archived) {
      await (db.update(db.accounts)..where((t) => t.id.equals(id))).write(
        const AccountsCompanion(isArchived: Value(false)),
      );
      return;
    }
    final active = await (db.select(
      db.accounts,
    )..where((t) => t.isArchived.equals(false))).get();
    if (active.length == 1 && active.single.id == id) {
      throw const LastActiveAccountException();
    }
    await (db.update(db.accounts)..where((t) => t.id.equals(id))).write(
      const AccountsCompanion(isArchived: Value(true)),
    );
  }

  /// Deletes an account **and everything it holds** — its entries and their
  /// item lines — in one transaction, and hands back what fell so the caller
  /// can offer Undo (owner ruling 2026-12-16: *a user should be able to delete
  /// their account and data easily*).
  ///
  /// Deletes an account **and everything it holds**, in one transaction, and
  /// hands back what fell so the caller can offer Undo — which is what makes
  /// the absence of a confirm dialog defensible (ux-ruleset C1: undo beats
  /// interrogation for a recoverable action). Owner ruling 2026-12-16: *a user
  /// should be able to delete their account and data easily*.
  ///
  /// Until that ruling this method refused any account with history and the
  /// screen offered archiving instead. The entries now go **with** the account
  /// rather than being repointed at a General fallback, for the reason that
  /// argument was built on and still holds: an entry's money lives on the entry
  /// (`amountMinor`, `currencyCode`, `fxRate`, `baseAmountMinor`), so moving it
  /// into an account whose declared currency contradicts those amounts is a
  /// money-semantics change #64 was never asked to make. Deleting the account
  /// answers the same user need without inventing one.
  ///
  /// **The three deletes below are the cascade.** drift declares no foreign
  /// keys (`.references()` only types joins — see `integrity.dart`), so nothing
  /// in the database removes a child row by itself and an omission here is a
  /// silent orphan, not an error. The order is the only one that cannot orphan:
  /// item lines, then entries, then the account, all in one transaction, so an
  /// abort leaves every row exactly where it was.
  ///
  /// The last *active* account is still refused
  /// ([LastActiveAccountException]): with no active account left, the next
  /// [defaultAccount] call would seed a 'Cash' row in the base currency nobody
  /// asked for. Refusing is reversible, which a silent seed is not.
  Future<AccountDeletion?> deleteAccount(int id) => db.transaction(() async {
    final row = await (db.select(
      db.accounts,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    final active = await (db.select(
      db.accounts,
    )..where((t) => t.isArchived.equals(false))).get();
    if (active.length == 1 && active.single.id == id) {
      throw const LastActiveAccountException();
    }
    final entries = await (db.select(
      db.transactions,
    )..where((t) => t.accountId.equals(id))).get();
    // Item lines are found and removed by subquery on the account, never by
    // `isIn(ids)`: an id list binds one placeholder per entry, and SQLite
    // refuses a statement carrying more of them than its compiled ceiling —
    // and the shape this delete exists for is the account with years of
    // history. One bound id is the whole statement at any count.
    // `deleteCategory` above still uses the id-list shape; that ceiling is
    // filed against it rather than half-fixed here (review lane).
    // `LineItemRow`, not `LineItem`: core already exports a `LineItem` (the
    // receipt DTO), and an unqualified `LineItem` here binds to *that* — a
    // list of the wrong type that only the analyzer notices.
    final joined = await (db.select(db.lineItems).join([
      innerJoin(
        db.transactions,
        db.transactions.id.equalsExp(db.lineItems.transactionId),
      ),
    ])..where(db.transactions.accountId.equals(id))).get();
    final items = joined.map((r) => r.readTable(db.lineItems)).toList();
    // The snake_case names drift emits, as in `integrity.dart`'s probes:
    // `accountId` is the Dart getter, not the column.
    await db.customStatement(
      'DELETE FROM line_items WHERE transaction_id IN '
      '(SELECT id FROM transactions WHERE account_id = ?)',
      [id],
    );
    await (db.delete(
      db.transactions,
    )..where((t) => t.accountId.equals(id))).go();
    await (db.delete(db.accounts)..where((t) => t.id.equals(id))).go();
    return AccountDeletion(
      account: row,
      transactions: entries,
      lineItems: items,
    );
  });

  /// Puts a cascade-deleted account back with every entry and item line under
  /// the ids they had. §2.1 again: Undo reuses the exact row id, because a
  /// restored entry that came back under a *new* id would be a different row
  /// to any CSV the user had already written out and kept.
  ///
  /// Insert, never upsert. `Accounts.id` is `AUTOINCREMENT`, which SQLite
  /// never reuses, so nothing created during the snack bar's window can be
  /// sitting on these ids; the only way one is occupied is a whole-store
  /// restore landing first and writing the original ids back. If that happens
  /// this **fails** rather than overwriting what replaced it, and because it
  /// is one transaction the failure restores nothing rather than half an
  /// account. The caller says so out loud.
  Future<void> restoreAccount(AccountDeletion d) => db.transaction(() async {
    await db.into(db.accounts).insert(d.account.toCompanion(false));
    for (final t in d.transactions) {
      await db.into(db.transactions).insert(t.toCompanion(false));
    }
    for (final li in d.lineItems) {
      await db.into(db.lineItems).insert(li.toCompanion(false));
    }
  });

  // ---- merchants ----------------------------------------------------------

  /// The identity a payee is stored under, folded *exactly* the way SQLite's
  /// `LOWER` folds it: A–Z only, every other code unit passed through. The
  /// lookup below and the `merchant_name_key` expression index are SQLite
  /// expressions, so Dart must not fold harder than they do — measured in the
  /// review lane, `'MÜLLER GMBH'.toLowerCase()` is `müller gmbh` while SQLite
  /// `LOWER` keeps the capital umlaut (`mÜller gmbh`). Folding in Dart missed
  /// the index for every shouting-language payee, the insert then hit the
  /// UNIQUE conflict, the recovery lookup missed the same way, and an import
  /// dropped a money row reporting "already in the ledger".
  ///
  /// The cost of matching the store instead of the language is visible and
  /// documented: `MÜLLER GMBH` and `Müller GmbH` stay two payees, because this
  /// database's collation says they are. Making them one is a collation
  /// decision (BINARY today, NOCASE would not help either), not something a
  /// helper can quietly invent.
  static String merchantKey(String name) {
    final trimmed = name.trim();
    final units = List<int>.filled(trimmed.length, 0);
    for (var i = 0; i < trimmed.length; i++) {
      final c = trimmed.codeUnitAt(i);
      units[i] = c >= 0x41 && c <= 0x5a ? c + 0x20 : c;
    }
    return String.fromCharCodes(units);
  }

  Future<int> findOrCreateMerchant(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('merchant name required');
    // Case-insensitive lookup: the old exact-bytes match made "Trader Joe's"
    // and "trader joe's" two payees, splitting every per-merchant aggregate
    // and every import that re-typed the name (review 2026-12-12, finding O).
    final key = merchantKey(trimmed);
    final existing = await _merchantByKey(key);
    if (existing != null) return existing;
    try {
      return await db
          .into(db.merchants)
          .insert(MerchantsCompanion.insert(name: trimmed));
    } on Object {
      // The unique expression index lost the race (two writers, same payee).
      // The row exists; take it rather than failing the save.
      final raced = await _merchantByKey(key);
      if (raced == null) rethrow;
      return raced;
    }
  }

  Future<int?> _merchantByKey(String key) async {
    final rows = await db
        .customSelect(
          'SELECT id FROM merchants WHERE LOWER(TRIM(name)) = ? LIMIT 1',
          variables: [Variable<String>(key)],
        )
        .get();
    return rows.isEmpty ? null : rows.first.data['id'] as int;
  }

  /// Autocomplete candidates (E4 spec §4): case-insensitive prefix match
  /// over merchant names, ranked by usage count desc, then most-recent use
  /// desc, then name asc for determinism. SQLite's LIKE is ASCII-
  /// case-insensitive by default; `%`/`_` in the user's prefix are escaped.
  /// Only merchants attached to at least one transaction can be suggested —
  /// the table gains rows solely through saving transactions anyway.
  Future<List<String>> merchantsLike(String prefix, {int limit = 3}) async {
    final trimmed = prefix.trim();
    if (trimmed.isEmpty) return const [];
    final escaped = trimmed
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
    final uses = db.transactions.id.count();
    final lastUsed = db.transactions.dateDays.max();
    final q = db.selectOnly(db.merchants)
      ..join([
        innerJoin(
          db.transactions,
          db.transactions.merchantId.equalsExp(db.merchants.id),
        ),
      ])
      ..addColumns([db.merchants.id, db.merchants.name, uses, lastUsed])
      // escapeChar keeps a literal '%' or '_' typed by the user literal
      // instead of acting as a LIKE wildcard.
      ..where(db.merchants.name.like('$escaped%', escapeChar: r'\'))
      ..groupBy([db.merchants.id])
      ..orderBy([
        OrderingTerm.desc(uses),
        OrderingTerm.desc(lastUsed),
        OrderingTerm.asc(db.merchants.name),
      ])
      ..limit(limit);
    return [for (final row in await q.get()) row.read(db.merchants.name)!];
  }

  /// id → name map over all merchants — the denormalization feed for the
  /// report aggregates (E4 §3). The table only ever holds names minted by
  /// capture/import, so loading it whole is cheap.
  Future<Map<int, String>> merchantNames() async {
    final rows = await db.select(db.merchants).get();
    return {for (final r in rows) r.id: r.name};
  }

  // ---- transactions -------------------------------------------------------

  /// Inserts one reviewed header. When [baseCurrencyCode] differs from the
  /// amount's currency and an [fxRate] is supplied, the FX snapshot columns
  /// are filled through core's audited [Money.convertTo] — never re-parsed.
  Future<int> addTransaction({
    required int accountId,
    required DateTime date,
    required Money amount,
    required TransactionSource source,
    int? categoryId,
    String? merchant,
    String? note,
    String? imageRef,
    String? baseCurrencyCode,
    double? fxRate,
    bool isIncome = false,
    int? goalId,
    String? externalId,
  }) async {
    int? merchantId;
    if (merchant != null && merchant.trim().isNotEmpty) {
      merchantId = await findOrCreateMerchant(merchant);
    }
    int? baseMinor;
    double? rate;
    // The era stamp travels with the snapshot, never with the row: a row that
    // was not priced records no era either, so `base_currency_code IS NULL`
    // keeps meaning "not priced / unknown era" instead of "priced in USD".
    String? stampEra;
    if (baseCurrencyCode != null &&
        fxRate != null &&
        baseCurrencyCode != amount.currency.code) {
      baseMinor = amount
          .convertTo(Currency.resolve(baseCurrencyCode), fxRate)
          .minorUnits;
      rate = fxRate;
      stampEra = baseCurrencyCode;
    }
    return db
        .into(db.transactions)
        .insert(
          TransactionsCompanion.insert(
            accountId: accountId,
            dateDays: epochDayOf(date),
            amountMinor: amount.minorUnits,
            currencyCode: amount.currency.code,
            source: source,
            categoryId: Value(categoryId),
            merchantId: Value(merchantId),
            note: Value(note),
            imageRef: Value(imageRef),
            baseAmountMinor: Value(baseMinor),
            fxRate: Value(rate),
            baseCurrencyCode: Value(stampEra),
            isIncome: Value(isIncome),
            goalId: Value(goalId),
            externalId: Value(externalId),
          ),
        );
  }

  Future<List<Transaction>> transactionsForMonth(
    String yearMonth, {
    int? accountId,
  }) {
    final r = monthRange(yearMonth);
    final q = db.select(db.transactions)
      ..where((t) => t.dateDays.isBetweenValues(r.fromDays, r.toDays))
      ..orderBy([
        (t) => OrderingTerm.asc(t.dateDays),
        (t) => OrderingTerm.asc(t.id),
      ]);
    if (accountId != null) q.where((t) => t.accountId.equals(accountId));
    return q.get();
  }

  /// Rows in an inclusive `dateDays` window — the multi-period read the E3
  /// budgets sheet runs to feed the engine's rollover chain (weekly/yearly
  /// chains walk months beyond the visible one). Ordered like
  /// [transactionsForMonth]; served by the v3 `tx_date` index.
  Future<List<Transaction>> transactionsInRange(int fromDays, int toDays) =>
      (db.select(db.transactions)
            ..where((t) => t.dateDays.isBetweenValues(fromDays, toDays))
            // §3.5: goal movements are transfers, not income or expense —
            // the engine feed must never see them.
            ..where((t) => t.goalId.isNull())
            ..orderBy([
              (t) => OrderingTerm.asc(t.dateDays),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();

  /// Spend (positive amounts) for a month, in one currency — refunds (negative
  /// amounts) reduce the total. Returns minor units.
  ///
  /// Goal movements are excluded (owner ruling 2026-12-14 on review finding N:
  /// money moved into a goal does NOT consume the category budget it came from).
  /// `tables.dart` §3.5 already promises they are hidden from "ledger, balance
  /// strip and budget sums", and [transactionsInRange] applies the same filter;
  /// this helper was the one place that did not, which made the promise depend on
  /// which reader a caller happened to pick.
  ///
  /// Income is excluded for the same reason and with the same consequence
  /// (#92): this sums rows and calls the result *spend*, while the §2.1 strip
  /// keeps the two sides apart. Before the filter, a month holding a 40.00
  /// expense and a 900.00 salary reported 94000 here and the honest 4000 on the
  /// strip — measured, not reasoned about. The row's own sign is not the
  /// discriminator: a refund is a negative expense and must still reduce the
  /// total, which is what `isIncome` is for. It is the same predicate the rest
  /// of the app already ran: the balance strip splits on the row's `isIncome`
  /// (`ledger_screen.dart:189`) and the budget engine has summed
  /// `!isIncome && !isGoalTransfer` since `period.dart:170`. These two readers
  /// were the stragglers, which is the whole of #92. A negative *income* row
  /// therefore reduces nothing here — income and spend stay independent buckets,
  /// and that row lands in the strip's income total. Where a row's flag and its
  /// category's side disagree (nothing in the schema constrains the two booleans
  /// together, and CSV import sets the flag from the sign at
  /// `csv_import.dart:214`), spend follows the row, exactly as the strip does.
  Future<int> monthSpendMinor({
    required String yearMonth,
    required String currencyCode,
    int? accountId,
    int? categoryId,
  }) async {
    final rows = await transactionsForMonth(yearMonth, accountId: accountId);
    var sum = 0;
    for (final t in rows) {
      if (t.goalId != null) continue; // §3.5 transfer, not spend
      if (t.isIncome) continue; // the other side of the strip, not spend (#92)
      if (t.currencyCode != currencyCode) continue;
      if (categoryId != null && t.categoryId != categoryId) continue;
      sum += t.amountMinor;
    }
    return sum;
  }

  /// Total across *all* currencies using the FX snapshot taken at entry time
  /// (rows already in the base currency count at face value). Goal movements
  /// are excluded for the reason given on [monthSpendMinor].
  ///
  /// A foreign-currency row with no snapshot is **skipped and counted**, never
  /// thrown: this used to raise `StateError`, which was the safest thing in this
  /// file only because nothing called it (see the `getSingleOrNull` note on
  /// [watchMonth] — an exception thrown inside a read blanks a whole sheet).
  /// The first real caller must not be able to crash a screen over data the app
  /// itself wrote, and a partial total that says it is partial beats a crash.
  ///
  /// Known limit, deliberate for now (owner ruling 2026-12-14, item 2): the
  /// snapshot column records the rate *at entry time* and is never re-rated, so
  /// after a base-currency change one month can hold two eras. Nothing in the
  /// app sums across a base change yet; when something does, that caller needs
  /// era-stamped rows, not this aggregate.
  ///
  /// As of v8 those rows exist: [Transactions.baseCurrencyCode] names the base
  /// each snapshot was taken against. This aggregate still ignores it, which
  /// means a month spanning a base change sums two currencies' minor units.
  /// Splitting on the era changes a number the user sees, so it is an owner
  /// call, not an agent's (#87); until then this is the documented blind spot,
  /// not an oversight.
  Future<BaseMonthTotal> monthSpendBaseMinor({
    required String yearMonth,
    required String baseCurrencyCode,
  }) async {
    final rows = await transactionsForMonth(yearMonth);
    var sum = 0;
    var unpriced = 0;
    for (final t in rows) {
      if (t.goalId != null) continue; // §3.5 transfer, not spend
      // Same filter as [monthSpendMinor] (#92). It matters twice here: an
      // income row is not spend, and an unpriced foreign salary would also
      // land in `unpricedRows`, making a month whose spending is fully priced
      // advertise itself as partial. Transfers are excluded for exactly that
      // reason, and the count is only trustworthy if both non-spend classes
      // are.
      if (t.isIncome) continue;
      if (t.currencyCode == baseCurrencyCode) {
        sum += t.amountMinor;
      } else {
        final snapshot = t.baseAmountMinor;
        if (snapshot == null) {
          unpriced++;
        } else {
          sum += snapshot;
        }
      }
    }
    return BaseMonthTotal(minor: sum, unpricedRows: unpriced);
  }

  // ---- budgets ------------------------------------------------------------

  /// Insert-or-replace the budget for (category?, period). Null [categoryId] =
  /// overall budget. Handled manually because SQLite treats NULLs as distinct
  /// inside unique indexes. E3: keyed by (category, anchor, periodType).
  Future<void> setBudget({
    required String yearMonth,
    required int limitMinor,
    required String currencyCode,
    int? categoryId,
    String periodType = 'monthly',
    int? rolloverCapMinor,
  }) async {
    monthRange(yearMonth); // validate format before touching the db
    if (!_periodValues.contains(periodType)) {
      throw ArgumentError('unknown periodType: $periodType');
    }
    // Read-then-write, so it runs as one transaction: the previous version
    // looked and then inserted, and two saves of the same month (the budget
    // sheet double-submit, or the rollover pass writing beside a manual
    // edit) produced two rows for one key. The schema now refuses that shape,
    // which without this wrapper would surface as a constraint error instead
    // of the intended update (review 2026-12-12, finding E).
    await db.transaction(() async {
      await _setBudgetInside(
        categoryId: categoryId,
        yearMonth: yearMonth,
        limitMinor: limitMinor,
        currencyCode: currencyCode,
        periodType: periodType,
        rolloverCapMinor: rolloverCapMinor,
      );
    });
  }

  /// Insert-only copy of one month's per-category monthly limits into
  /// [toYearMonth]: a category that already has a limit there keeps its own
  /// number. Returns how many limits were created.
  ///
  /// One transaction, which the service layer could not be (review 2026-12-12,
  /// finding AE). It used to loop over the previous month calling [setBudget],
  /// and each `setBudget` is a transaction of its own: a failure on row 7 of 20
  /// left six new limits committed and thirteen absent, while the sheet's
  /// spinner had already stopped — the screen looked exactly like a completed
  /// copy. Money-shaped writes are all-or-nothing or they are a report, and
  /// this one is the former.
  Future<int> copyMonthlyBudgets({
    required String fromYearMonth,
    required String toYearMonth,
  }) async {
    monthRange(fromYearMonth); // validate both keys before touching the db
    monthRange(toYearMonth);
    return db.transaction(() async {
      final taken = {
        for (final b in await budgetsIn(toYearMonth))
          if (b.categoryId != null && b.periodType == 'monthly') b.categoryId,
      };
      var copied = 0;
      for (final b in await budgetsIn(fromYearMonth)) {
        final catId = b.categoryId;
        if (catId == null ||
            b.periodType != 'monthly' ||
            taken.contains(catId)) {
          continue;
        }
        taken.add(catId);
        await _setBudgetInside(
          categoryId: catId,
          yearMonth: toYearMonth,
          limitMinor: b.limitMinor,
          currencyCode: b.currencyCode,
          periodType: 'monthly',
        );
        copied++;
      }
      return copied;
    });
  }

  Future<void> _setBudgetInside({
    required String yearMonth,
    required int limitMinor,
    required String currencyCode,
    required String periodType,
    int? categoryId,
    int? rolloverCapMinor,
  }) async {
    // Same rule as `budgetFor`: newest row wins, and the read is a list
    // instead of `getSingleOrNull`. Both sides of a read-modify-write have to
    // agree about what "the row" means, or the write throws on precisely the
    // store the read was made tolerant of.
    final existing = (await _budgetRows(
      categoryId: categoryId,
      yearMonth: yearMonth,
      periodType: periodType,
    )).lastOrNull;
    if (existing == null) {
      await db
          .into(db.budgets)
          .insert(
            BudgetsCompanion.insert(
              categoryId: Value(categoryId),
              yearMonth: yearMonth,
              limitMinor: limitMinor,
              currencyCode: currencyCode,
              periodType: Value(periodType),
              rolloverCapMinor: Value(rolloverCapMinor),
            ),
          );
    } else {
      await (db.update(
        db.budgets,
      )..where((b) => b.id.equals(existing.id))).write(
        BudgetsCompanion(
          limitMinor: Value(limitMinor),
          rolloverCapMinor: Value(rolloverCapMinor),
        ),
      );
    }
  }

  Future<Budget?> budgetFor({
    required String yearMonth,
    int? categoryId,
    String periodType = 'monthly',
  }) async {
    final rows = await _budgetRows(
      categoryId: categoryId,
      yearMonth: yearMonth,
      periodType: periodType,
    );
    // A store restored from a pre-v7 snapshot can still hold more than one row
    // for this key (v7 collapses the duplicates; an older container may not
    // have run that step yet). Report the newest row rather than letting
    // `getSingleOrNull` throw `StateError` and blank the whole budget sheet
    // (review 2026-12-12, finding E).
    return rows.isEmpty ? null : rows.last;
  }

  Future<List<Budget>> _budgetRows({
    required int? categoryId,
    required String yearMonth,
    required String periodType,
  }) =>
      (db.select(db.budgets)
            ..where(
              (b) =>
                  b.yearMonth.equals(yearMonth) &
                  b.periodType.equals(periodType) &
                  (categoryId == null
                      ? b.categoryId.isNull()
                      : b.categoryId.equals(categoryId)),
            )
            ..orderBy([(b) => OrderingTerm.asc(b.id)]))
          .get();

  /// Every budget row anchored in a month, all period types — the B3 sheet
  /// maps rows onto engine periods from here.
  Future<List<Budget>> budgetsIn(String yearMonth) => (db.select(
    db.budgets,
  )..where((b) => b.yearMonth.equals(yearMonth))).get();

  /// Budget rows whose `yearMonth` key falls in the inclusive lexicographic
  /// window (`'2024-11' … '2026-11'` — zero-padded, so text order is time
  /// order): the preload the rollover chain's rowFor lookups run against.
  Future<List<Budget>> budgetsBetween(String startYm, String endYm) =>
      (db.select(
        db.budgets,
      )..where((b) => b.yearMonth.isBetweenValues(startYm, endYm))).get();

  Future<void> deleteBudget(int id) =>
      (db.delete(db.budgets)..where((b) => b.id.equals(id))).go();

  // ---- settings -----------------------------------------------------------

  /// e12 §5 — the stored item lines of a committed statement row, in
  /// document order (the transaction detail sheet reads these back).
  Future<List<LineItemRow>> lineItemsFor(int transactionId) =>
      (db.select(db.lineItems)
            ..where((t) => t.transactionId.equals(transactionId))
            ..orderBy([(t) => OrderingTerm.asc(t.position)]))
          .get();

  Future<void> setSetting(String key, String value) => db
      .into(db.settings)
      .insertOnConflictUpdate(SettingsCompanion.insert(key: key, value: value));
  Future<String?> setting(String key) async => (await (db.select(
    db.settings,
  )..where((s) => s.key.equals(key))).getSingleOrNull())?.value;

  /// Forget one key (e12 §3: the layout-profile reset).
  Future<void> deleteSetting(String key) =>
      (db.delete(db.settings)..where((s) => s.key.equals(key))).go();

  Future<void> setBaseCurrency(String code) async {
    if (Currency.find(code) == null) {
      throw ArgumentError('unknown currency: $code');
    }
    return setSetting(settingBaseCurrency, code);
  }

  Future<String?> baseCurrency() => setting(settingBaseCurrency);

  Future<void> setBudgetRollover(bool enabled) =>
      setSetting(settingBudgetRollover, enabled ? 'on' : 'off');

  Future<bool> budgetRollover() async =>
      await setting(settingBudgetRollover) == 'on';

  Future<void> setBillsLastMaterializeMs(int ms) =>
      setSetting(settingBillsLastMaterializeMs, '$ms');

  Future<int?> billsLastMaterializeMs() async =>
      int.tryParse(await setting(settingBillsLastMaterializeMs) ?? '');

  // ---- recurring rules (E3 §4) ---------------------------------------------

  /// Rules are pure rows — never generated transactions. [dayOfMonth] 1..31
  /// (monthly/yearly, clamped at short months), [dayOfWeek] 1..7 ISO (weekly);
  /// pass the one matching [frequency].
  Future<int> addRule({
    required String name,
    required int amountMinor,
    required String currencyCode,
    required String frequency,
    required DateTime start,
    required DateTime nextDue,
    int? categoryId,
    int? dayOfMonth,
    int? dayOfWeek,
    bool notify = true,
  }) async {
    if (!_periodValues.contains(frequency)) {
      throw ArgumentError('unknown frequency: $frequency');
    }
    if (name.trim().isEmpty) throw ArgumentError('rule name required');
    return db
        .into(db.recurringRules)
        .insert(
          RecurringRulesCompanion.insert(
            name: name.trim(),
            amountMinor: amountMinor,
            currencyCode: currencyCode,
            categoryId: Value(categoryId),
            frequency: frequency,
            dayOfMonth: Value(dayOfMonth),
            dayOfWeek: Value(dayOfWeek),
            startMs: start.millisecondsSinceEpoch,
            nextDueMs: nextDue.millisecondsSinceEpoch,
            notify: Value(notify),
          ),
        );
  }

  Future<List<RecurringRule>> rules({bool includeArchived = false}) {
    final q = db.select(db.recurringRules)
      ..orderBy([(t) => OrderingTerm.asc(t.nextDueMs)]);
    if (!includeArchived) q.where((t) => t.archived.equals(false));
    return q.get();
  }

  /// B5 write-back: advance the cursor (and optionally pause) after planning.
  Future<void> updateRuleDue({
    required int id,
    required DateTime nextDue,
    bool? archived,
  }) => (db.update(db.recurringRules)..where((t) => t.id.equals(id))).write(
    RecurringRulesCompanion(
      nextDueMs: Value(nextDue.millisecondsSinceEpoch),
      archived: archived == null ? const Value.absent() : Value(archived),
    ),
  );

  /// Records that one occurrence of one rule has been booked. The pair *is*
  /// the identity: an occurrence is (rule, due day), and nothing the user can
  /// edit about the rule changes which occurrences exist.
  static String billPaidKey({required int ruleId, required int dueEpochDay}) =>
      'bill.paid.$ruleId.$dueEpochDay';

  /// Book a recurring payment: transaction, advanced cursor, and the
  /// occurrence marker in **one** transaction, with the marker deciding
  /// whether anything happens at all (review 2026-12-12, finding AA).
  ///
  /// These used to be three separate calls made from the service layer. A
  /// process killed after the insert — the ordinary case on a phone that
  /// reclaims memory while the bill sheet is open — left the rule due again,
  /// and the next tap booked the same rent a second time. Nothing detected it,
  /// because nothing remembered that the occurrence had been paid.
  ///
  /// The marker, not the cursor, is the key. The cursor is written by the
  /// materialize pass as well and can rewind when a user restores an older
  /// backup, which would re-open occurrences that were genuinely paid; the
  /// marker says what actually happened to the ledger.
  ///
  /// Returns false when this occurrence was already booked, having written
  /// nothing. Reminder re-scheduling deliberately stays with the caller: a
  /// notification channel cannot take part in a database transaction, and
  /// pretending otherwise is how a failed alarm starts looking like a failed
  /// payment.
  Future<bool> recordBillPayment({
    required int ruleId,
    required int dueEpochDay,
    required int accountId,
    required DateTime date,
    required Money amount,
    required DateTime nextDue,
    int? categoryId,
    String? note,
  }) async {
    final key = billPaidKey(ruleId: ruleId, dueEpochDay: dueEpochDay);
    return db.transaction(() async {
      if (await setting(key) != null) return false;
      await addTransaction(
        accountId: accountId,
        date: date,
        amount: amount,
        source: TransactionSource.manual,
        categoryId: categoryId,
        note: note,
      );
      await updateRuleDue(id: ruleId, nextDue: nextDue);
      // Recorded after the ledger writes so the value describes the booking it
      // belongs to; a rollback takes all three with it.
      await setSetting(key, date.toIso8601String());
      return true;
    });
  }

  /// Whether this occurrence is already in the ledger. Read-only, for a screen
  /// that wants to show a paid state without writing anything.
  Future<bool> isBillOccurrencePaid({
    required int ruleId,
    required int dueEpochDay,
  }) async =>
      (await setting(billPaidKey(ruleId: ruleId, dueEpochDay: dueEpochDay))) !=
      null;

  Future<void> archiveRule(int id, {bool archived = true}) =>
      (db.update(db.recurringRules)..where((t) => t.id.equals(id))).write(
        RecurringRulesCompanion(archived: Value(archived)),
      );

  /// Full rule edit (spec §2.3 "Edit rule"): every editable column in one
  /// write. [dayOfMonth]/[dayOfWeek] follow the new [frequency]; the caller
  /// recomputes [nextDue] — the repository never invents dates.
  Future<void> updateRule({
    required int id,
    required String name,
    required int amountMinor,
    required String frequency,
    required DateTime start,
    required DateTime nextDue,
    int? categoryId,
    int? dayOfMonth,
    int? dayOfWeek,
    bool? notify,
  }) async {
    if (!_periodValues.contains(frequency)) {
      throw ArgumentError('unknown frequency: $frequency');
    }
    if (name.trim().isEmpty) throw ArgumentError('rule name required');
    await (db.update(db.recurringRules)..where((t) => t.id.equals(id))).write(
      RecurringRulesCompanion(
        name: Value(name.trim()),
        amountMinor: Value(amountMinor),
        categoryId: Value(categoryId),
        frequency: Value(frequency),
        dayOfMonth: Value(dayOfMonth),
        dayOfWeek: Value(dayOfWeek),
        startMs: Value(start.millisecondsSinceEpoch),
        nextDueMs: Value(nextDue.millisecondsSinceEpoch),
        notify: notify == null ? const Value.absent() : Value(notify),
      ),
    );
  }

  /// Hard delete — a rule is not money, so nothing cascades (§2.3).
  Future<void> deleteRule(int id) =>
      (db.delete(db.recurringRules)..where((t) => t.id.equals(id))).go();

  // ---- goals (E3 §4) ---------------------------------------------------------

  Future<int> addGoal({
    required String name,
    required String currencyCode,
    int? targetMinor,
    String? icon,
    String? note,
  }) async {
    if (name.trim().isEmpty) throw ArgumentError('goal name required');
    return db
        .into(db.goals)
        .insert(
          GoalsCompanion.insert(
            name: name.trim(),
            currencyCode: currencyCode,
            targetMinor: Value(targetMinor),
            icon: Value(icon),
            note: Value(note),
            createdAtMs: AppClock.now().millisecondsSinceEpoch,
          ),
        );
  }

  Future<List<Goal>> goals({bool includeArchived = false}) {
    final q = db.select(db.goals)
      ..orderBy([(t) => OrderingTerm.asc(t.createdAtMs)]);
    if (!includeArchived) q.where((t) => t.archived.equals(false));
    return q.get();
  }

  /// Column presence follows [Value]: passing nothing leaves a column
  /// alone, `Value(null)` clears it (the editor's blank target = open-
  /// ended), `Value(x)` writes. Plain-nullable args cannot express
  /// "clear", which the editor needs.
  Future<void> updateGoal(
    int id, {
    String? name,
    Value<int?>? targetMinor,
    String? icon,
    Value<String?>? note,
    bool? archived,
  }) => (db.update(db.goals)..where((t) => t.id.equals(id))).write(
    GoalsCompanion(
      name: name == null ? const Value.absent() : Value(name.trim()),
      targetMinor: targetMinor ?? const Value.absent(),
      icon: icon == null ? const Value.absent() : Value(icon),
      note: note ?? const Value.absent(),
      archived: archived == null ? const Value.absent() : Value(archived),
    ),
  );

  /// A goal movement is a [Transactions] row carrying [goalId] — invisible
  /// to the ledger list, the balance strip and budget sums (B6, §3.5),
  /// visible only in the goal detail. [isIncome] is repurposed as the
  /// transfer's direction: false = deposit (money into the goal), true =
  /// withdraw. Either way it is neither income nor expense anywhere else.
  Future<int> addGoalTransfer({
    required int accountId,
    required int goalId,
    required DateTime date,
    required Money amount,
    bool isIncome = false,
    String? note,
    String? baseCurrencyCode,
    double? fxRate,
  }) => addTransaction(
    accountId: accountId,
    date: date,
    amount: amount,
    source: TransactionSource.manual,
    isIncome: isIncome,
    note: note,
    baseCurrencyCode: baseCurrencyCode,
    fxRate: fxRate,
    goalId: goalId,
  );

  /// The goal detail's transfer list, newest first (§2.4). The only read
  /// that surfaces goal-tagged rows.
  Future<List<Transaction>> goalTransfers(int goalId) =>
      (db.select(db.transactions)
            ..where((t) => t.goalId.equals(goalId))
            ..orderBy([
              (t) => OrderingTerm.desc(t.dateDays),
              (t) => OrderingTerm.desc(t.id),
            ]))
          .get();
}

/// A month-list row joined with its category name — the projection the
/// Ledger screen renders (#17); keeps drift row types out of the UI layer.
class LedgerEntryData {
  const LedgerEntryData({
    required this.id,
    required this.day,
    required this.amountMinor,
    required this.currencyCode,
    required this.isIncome,
    required this.categoryId,
    required this.categoryName,
    required this.note,
    this.baseAmountMinor,
    this.fxRate,
    this.categoryIcon,
    this.merchant,
    this.imageRef,
  });

  final int id;
  final DateTime day;
  final int amountMinor;
  final String currencyCode;

  /// FX snapshot in device-base minor units for foreign-currency rows
  /// (null for base-currency rows and for legacy rows without a snapshot).
  /// The month summary must never add raw [amountMinor] across currencies
  /// (hardening #22).
  final int? baseAmountMinor;

  /// The rate that produced [baseAmountMinor] (E5 §6 detail sheet); null
  /// together with a foreign [currencyCode] is the "No rate" state.
  final double? fxRate;
  final bool isIncome;
  final int? categoryId;
  final String? categoryName;

  /// Icon-registry key of the joined category (#18); null ⇒ by-name fallback.
  final String? categoryIcon;
  final String? note;

  /// Name of the merchant joined from [Transaction.merchantId] (#45) —
  /// the payee captured with a scan or import; null on manual rows.
  final String? merchant;

  /// `attachments/<file>` relative path of an original photo stored with
  /// the row (E2 §4); the detail sheet renders it through the store.
  final String? imageRef;
}

// ---- E1 ledger (design §2.1) ------------------------------------------------

extension LedgerE1 on LedgerRepository {
  /// The single implicit account E1 needs; created by [ensureDefaults].
  Future<Account> defaultAccount() async {
    final list = await accounts();
    if (list.isNotEmpty) return list.first;
    final base = await baseCurrency() ?? 'USD';
    await createAccount(name: 'Cash', currencyCode: base);
    return (await accounts()).first;
  }

  /// Seed name → icon-registry key, first-launch order (§2.4). The app owns
  /// the key → [IconData] mapping; the db only stores the key string.
  static const defaultExpenseCategories = <String, String>{
    'Food': 'restaurant_outlined',
    'Housing': 'home_outlined',
    'Transport': 'directions_bus_outlined',
    'Utilities': 'bolt_outlined',
    'Fun': 'movie_outlined',
    'Health': 'monitor_heart_outlined',
    'Other': 'label_outline',
  };
  static const defaultIncomeCategories = <String, String>{
    'Salary': 'payments_outlined',
    'Other income': 'trending_up',
  };

  /// Idempotent first-launch seeding: default account + category list.
  ///
  /// One transaction, so the seed is all of it or none of it (#90) — the
  /// account included: [defaultAccount] is one validated db insert and nothing
  /// else, and a store left holding a Cash account but no category list is the
  /// same half state, only quieter. The guard sits inside with the writes it
  /// guards, so the check and the inserts are one unit rather than a read that
  /// can be overtaken.
  ///
  /// Why the guard needed help at all: behind "does any category exist" there is
  /// no retry, no version stamp, and nothing the user would ever see. Measured on
  /// the unwrapped code, a seed that died on the fourth name left `['Food',
  /// 'Housing', 'Transport']`, and the next launch read that non-empty table,
  /// returned immediately, and left three of nine defaults missing for the life
  /// of the store. Rolled back instead, the store is exactly as first launch
  /// found it, so the next open seeds the whole list — `seed_atomicity_test.dart`
  /// walks that recovery instead of asserting it.
  ///
  /// What this does not fix, deliberately. The guard still reads *any* category
  /// as a seeded store, so two paths stay short of the defaults without anyone
  /// choosing it: deleting every default leaves `General` behind (created by
  /// [deleteCategory] for #64), and a store restored from a backup that holds one
  /// hand-typed category never seeds at all. The obvious repair — insert any
  /// default name that is missing — would re-add a category the user deleted on
  /// purpose, on every launch, forever, and deleting a default is a supported act
  /// (§2.4). So the residue is named rather than silently overridden, and the
  /// last test in that file pins the choice in both directions.
  Future<void> ensureDefaults() async {
    await db.transaction(() async {
      await defaultAccount();
      if ((await categories()).isNotEmpty) return;
      var sort = 0;
      for (final MapEntry(:key, :value) in defaultExpenseCategories.entries) {
        await addCategory(key, icon: value, sortOrder: sort++);
      }
      for (final MapEntry(:key, :value) in defaultIncomeCategories.entries) {
        await addCategory(key, icon: value, sortOrder: sort++, isIncome: true);
      }
    });
  }

  Future<int> addCategory(
    String name, {
    String? icon,
    int sortOrder = 0,
    bool isIncome = false,
  }) => db
      .into(db.categories)
      .insert(
        CategoriesCompanion.insert(
          name: name,
          icon: Value(icon),
          sortOrder: Value(sortOrder),
          isIncome: Value(isIncome),
        ),
      );

  /// Partial update for the Manage rename sheet (#18, spec §2.4).
  Future<void> updateCategory(int id, {String? name, String? icon}) async {
    await (db.update(db.categories)..where((t) => t.id.equals(id))).write(
      CategoriesCompanion(
        name: name == null ? const Value.absent() : Value(name),
        icon: icon == null ? const Value.absent() : Value(icon),
      ),
    );
  }

  /// Owner ruling 2026-12-16 (issue #64): deleting a category must never
  /// take the ledger with it. Entries dated today or earlier keep their own
  /// amounts and move to a reserved category; entries dated later are
  /// removed, along with the recurring rules and the budgets that would
  /// have produced future entries.
  ///
  /// Two reserved names, because `isIncome` decides which side of every
  /// aggregate an entry lands on: repointing a salary into an expense
  /// category would move real money between report sections. Mirrors the
  /// seed pair 'Other' / 'Other income' above.
  ///
  /// Reserved rows are found-or-created by name — the same idiom as
  /// [defaultAccount] — rather than an `is_reserved` column at v8: a new
  /// column means regenerating `database.g.dart`, whose formatting comes
  /// from whatever Dart is installed here, against CI's pinned
  /// `dart:stable` format gate. That is a red lane no local run can
  /// reproduce. Stated tradeoff: a category a user names "General" itself
  /// inherits this protection (rename it first).
  static const generalCategoryName = 'General';
  static const generalIncomeCategoryName = 'General income';

  /// The reserved row for this income flag, if one exists. Matched on a
  /// normalised name (trim + case) so a user's own `general`, or a `General `
  /// typed with a trailing space, is *reused* rather than having a near
  /// duplicate seeded beside it — two categories called "General" in a list
  /// is exactly the confusion this feature is trying to avoid. The comparison
  /// is done in Dart because drift's `equals` is byte-exact.
  ///
  /// Reads only: this is what the confirm dialog calls, and opening a dialog
  /// must not write to the ledger.
  ///
  /// [excludeId] is not cosmetic: called from a delete, the doomed row is
  /// itself a normalised match for "General", and repointing history onto
  /// the row about to be deleted would orphan every entry in it.
  Future<Category?> findGeneralCategory({
    required bool isIncome,
    int? excludeId,
  }) async {
    final want = (isIncome ? generalIncomeCategoryName : generalCategoryName)
        .toLowerCase();
    final rows = await (db.select(
      db.categories,
    )..where((t) => t.isIncome.equals(isIncome))).get();
    for (final c in rows) {
      if (c.id == excludeId) continue;
      if (c.name.trim().toLowerCase() == want) return c;
    }
    return null;
  }

  /// The reserved row, created when nothing matches — the same find-or-create
  /// idiom as [defaultAccount]. Call it **inside** `db.transaction`: the
  /// check-then-insert is not atomic by itself and `categories.name` carries
  /// no unique index, so two deletes running concurrently could otherwise
  /// seed two "General" rows and split the history between them (review
  /// lane, BLOCKER). If the created row is somehow not found afterwards,
  /// that is a broken store and it throws rather than repointing entries at
  /// nothing.
  Future<Category> generalCategory({
    required bool isIncome,
    int? excludeId,
  }) async {
    final found = await findGeneralCategory(
      isIncome: isIncome,
      excludeId: excludeId,
    );
    if (found != null) return found;
    final name = isIncome ? generalIncomeCategoryName : generalCategoryName;
    await addCategory(name, icon: 'label_outline', isIncome: isIncome);
    final created = await findGeneralCategory(
      isIncome: isIncome,
      excludeId: excludeId,
    );
    if (created == null) {
      throw StateError('reserved category $name vanished after creation');
    }
    return created;
  }

  /// The name entries will answer to for this income flag, reserved row or
  /// not — the dialog can say the name before the row exists.
  static String generalNameFor({required bool isIncome}) =>
      isIncome ? generalIncomeCategoryName : generalCategoryName;

  /// The counts [deleteCategory] will produce, computed **without touching a
  /// row** — including not creating the reserved one, because a confirm
  /// dialog the user might cancel has no business writing to the ledger.
  /// The confirm dialog reads its sentence from here: "the exact consequence
  /// named" (ux-ruleset C1) cannot be written after the fact, and a dialog
  /// that guesses at numbers is worse than one that says nothing. Same ruler
  /// and same reserved-name rule as the delete, so the two cannot disagree
  /// about what counts as future — and callers that show both must pass the
  /// **same** `now`, or a dialog opened at 23:59:59 can promise a different
  /// split than the delete performs one second later.
  Future<CategoryDeleteImpact?> previewCategoryDelete(
    int id, {
    DateTime? now,
  }) async {
    final row = await (db.select(
      db.categories,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    if (row.name == generalCategoryName ||
        row.name == generalIncomeCategoryName) {
      throw ReservedCategoryException(row.name);
    }
    final cutAt = now ?? AppClock.now();
    final today = epochDay(cutAt);
    final general = await findGeneralCategory(
      isIncome: row.isIncome,
      excludeId: id,
    );
    final entries = await (db.select(
      db.transactions,
    )..where((t) => t.categoryId.equals(id))).get();
    final future = entries.where((t) => t.dateDays > today).length;
    final rules = await (db.select(
      db.recurringRules,
    )..where((t) => t.categoryId.equals(id))).get();
    final budgets = await (db.select(
      db.budgets,
    )..where((t) => t.categoryId.equals(id))).get();
    return CategoryDeleteImpact(
      category: row.name,
      keptPast: entries.length - future,
      removedFuture: future,
      removedRules: rules.length,
      removedBudgets: budgets.length,
      generalName: general?.name ?? generalNameFor(isIncome: row.isIncome),
      cutAt: cutAt,
    );
  }

  /// Deletes a category under the 2026-12-16 ruling. Returns what it did so
  /// the confirm dialog can name the casualties before they fall and the
  /// caller can say the same numbers afterwards.
  ///
  /// Throws [ReservedCategoryException] rather than repointing a reserved
  /// row into itself; returns null when the id is already gone.
  Future<CategoryDeleteResult?> deleteCategory(int id, {DateTime? now}) async {
    final row = await (db.select(
      db.categories,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    if (row.name == generalCategoryName ||
        row.name == generalIncomeCategoryName) {
      throw ReservedCategoryException(row.name);
    }
    // The ruler is core's, not a local `~/ 86400000` (see epoch-ruler
    // guard): "future" must mean the same civil day the ledger headings use
    // — including the morning after a spring-forward.
    final cutAt = now ?? AppClock.now();
    final today = epochDay(cutAt);
    return db.transaction(() async {
      // The reserved row is found-or-created **inside** this transaction
      // (review lane, BLOCKER): outside it, a create would commit even when
      // the delete below rolls back, leaving a "General" no entry answers
      // to. Stated limit of this mitigation — it serialises the check-and-
      // insert *within one connection*. Two writers on separate connections
      // could still both miss the row and seed two "General"s, because
      // `categories.name` has no unique index to refuse the second; the real
      // fix is a schema v8 index, rejected for the recorded reason above.
      // The app writes from one isolate, so the residual risk is named here
      // rather than paid for in a migration.
      final general = await generalCategory(
        isIncome: row.isIncome,
        excludeId: id,
      );
      final all = await (db.select(
        db.transactions,
      )..where((t) => t.categoryId.equals(id))).get();
      final future = all.where((t) => t.dateDays > today).toList();
      final futureIds = future.map((t) => t.id).toList();
      var futureItems = const <LineItemRow>[];
      // Nothing cascades (drift declares no foreign keys), so the item
      // lines of the removed rows go first — the same order `deleteEntry`
      // learned the hard way, and the same damage the v7 sweep repaired.
      if (futureIds.isNotEmpty) {
        // Read before removing: Undo needs the item lines themselves, and the
        // rows this select returns are the same rows the delete below takes —
        // one id list deciding both, so a restore cannot put back a set that
        // was never removed. #74: each of these bound `futureIds` whole, so a
        // category past the build's variable ceiling would have thrown here
        // instead of deleting.
        futureItems = await _inChunks<LineItemRow>(
          futureIds,
          (slice) => (db.select(
            db.lineItems,
          )..where((li) => li.transactionId.isIn(slice))).get(),
        );
        await _inChunks<int>(futureIds, (slice) async {
          await (db.delete(
            db.lineItems,
          )..where((li) => li.transactionId.isIn(slice))).go();
          await (db.delete(
            db.transactions,
          )..where((t) => t.id.isIn(slice))).go();
          return [slice.length];
        });
      }
      final kept = all
          .where((t) => t.dateDays <= today)
          .map((t) => t.id)
          .toList();
      if (kept.isNotEmpty) {
        // By id list, not a `dateDays <=` predicate: the counts the dialog
        // read came from this same in-memory partition, so the write cannot
        // disagree with the promise (and drift's column API has no
        // `lowerThanOrEqual` to get subtly wrong here).
        await _inChunks<int>(kept, (slice) async {
          await (db.update(db.transactions)..where((t) => t.id.isIn(slice)))
              .write(TransactionsCompanion(categoryId: Value(general.id)));
          return [slice.length];
        });
      }
      final rules = await (db.select(
        db.recurringRules,
      )..where((t) => t.categoryId.equals(id))).get();
      await (db.delete(
        db.recurringRules,
      )..where((t) => t.categoryId.equals(id))).go();
      final budgets = await (db.select(
        db.budgets,
      )..where((t) => t.categoryId.equals(id))).get();
      await (db.delete(db.budgets)..where((t) => t.categoryId.equals(id))).go();
      await (db.delete(db.categories)..where((t) => t.id.equals(id))).go();
      return CategoryDeleteResult(
        impact: CategoryDeleteImpact(
          category: row.name,
          keptPast: kept.length,
          removedFuture: future.length,
          removedRules: rules.length,
          removedBudgets: budgets.length,
          generalName: general.name,
          cutAt: cutAt,
        ),
        // The rows themselves, not just their counts: the snack bar's Undo
        // restores exactly what this transaction removed (owner ruling on #64,
        // 2026-12-16 — reversibility rather than a gentler default).
        undo: CategoryDeletion(
          category: row,
          removedTransactions: future,
          removedLineItems: futureItems,
          movedTransactionIds: kept,
          removedRules: rules,
          removedBudgets: budgets,
          generalId: general.id,
        ),
      );
    });
  }

  /// The id count a single drift `isIn` may bind. SQLite refuses a statement
  /// over its compiled variable limit: 999 before 3.32, 32766 from 3.32 on,
  /// and a build can be configured below either. 500 is under every ceiling
  /// this store can be shipped with, so Undo walks its ids in slices instead
  /// of binding them all and finding out which build this is on a user's
  /// phone — a category with a long history is the only shape that reaches
  /// past the modern number, and it is exactly the one worth not betting on.
  static const int _undoIdChunk = 500;

  /// Runs [body] over `ids` in slices of [_undoIdChunk] and flattens the results.
  /// #74: SQLite's `SQLITE_MAX_VARIABLE_NUMBER` is 999 on older builds and 32766
  /// on newer ones, and a category with a long history is the only shape that
  /// reaches past the modern number — exactly the one worth not betting on.
  /// [restoreAccount] already walks its id lists this way; these are the
  /// delete-side sites it left un-chunked.
  Future<List<T>> _inChunks<T>(
    List<int> ids,
    Future<List<T>> Function(List<int> slice) body,
  ) async {
    final out = <T>[];
    for (var i = 0; i < ids.length; i += _undoIdChunk) {
      out.addAll(
        await body(ids.sublist(i, (i + _undoIdChunk).clamp(0, ids.length))),
      );
    }
    return out;
  }

  /// Puts a deleted category back the way [deleteCategory] found it: the row,
  /// the future entries it removed and their item lines, the rules and
  /// budgets that hung off it, and the past entries that were moved to
  /// General moved back.
  ///
  /// The owner's ruling of 2026-12-16 on #64 chose **reversibility over a
  /// different delete rule**: the destructive default stays, because every
  /// alternative measured worse (`category_id = NULL` is not "unset" — it is
  /// the total-budget row, so falling back to it would promote a category
  /// budget into the total; a tombstone needs a migration and an engine
  /// filter for rows no screen shows today). What makes the default
  /// affordable is that it can be undone while the session is open.
  ///
  /// Idempotent by three mechanisms, because "a second tap does nothing"
  /// must not be bought by swallowing something real. Rows that were **removed** (the category, its rules and budgets,
  /// the future entries and their item lines) come back under their original
  /// ids; these tables are `AUTOINCREMENT`, so nothing created during the
  /// snack's window can hold one of those ids, and for them the only
  /// reachable conflict is the primary key — which *is* the already-restored
  /// case. Rows that were only **moved** are rewritten, never inserted, and
  /// only while they still answer to General.
  ///
  /// Transactions are the exception worth code: they carry a second unique
  /// key a user can collide with inside the nine seconds, so they are
  /// restored by looking first rather than by ignoring whatever goes wrong.
  ///
  /// Drift declares no foreign keys, so order is load-bearing here as it is
  /// in the delete: category first, then entries, then their item lines, all
  /// in this one transaction. The General row this delete found-or-created
  /// stays where it is — it is a reserved row like any other, and pulling it
  /// out could orphan an entry the user filed since.
  Future<void> restoreCategory(CategoryDeletion d) => db.transaction(() async {
    // The four tables below declare no unique key a user could collide with
    // while the bar is up: `budgets` is unique on (category_id, year_month,
    // period_type) and a deleted category cannot be chosen until it is back;
    // `recurring_rules`, `line_items` and `categories` carry no non-primary
    // unique constraint at all (measured against tables.dart and the raw
    // index statements in database.dart). For these, an ignored conflict can
    // only be this same undo arriving twice.
    await db
        .into(db.categories)
        .insert(d.category.toCompanion(false), mode: InsertMode.insertOrIgnore);
    for (final rule in d.removedRules) {
      await db
          .into(db.recurringRules)
          .insert(rule.toCompanion(false), mode: InsertMode.insertOrIgnore);
    }
    for (final budget in d.removedBudgets) {
      await db
          .into(db.budgets)
          .insert(budget.toCompanion(false), mode: InsertMode.insertOrIgnore);
    }
    // Not `insertOrIgnore`: OR IGNORE cannot tell the two conflicts apart.
    // One is the primary key, which is the second tap and must be skipped.
    // The other is `tx_account_external` — the partial unique index on
    // (account_id, external_id), database.dart:68 — and a bank re-import
    // during the window can create it: same account, same OFX FITID, a
    // *different* row. Ignoring that one would lose the entry and still let
    /// the app report a successful undo (lane-rul4). So: present by id means
    /// it is my own row from an earlier tap, skip it; anything else inserts
    /// plainly, and a real collision raises, rolling this whole transaction
    /// back so the ledger stays exactly as deleted rather than half-restored
    /// and lying about it.
    for (var i = 0; i < d.removedTransactions.length; i += _undoIdChunk) {
      final slice = d.removedTransactions.sublist(
        i,
        (i + _undoIdChunk).clamp(0, d.removedTransactions.length),
      );
      final alreadyHome = await (db.select(
        db.transactions,
      )..where((t) => t.id.isIn(slice.map((t) => t.id)))).get();
      final homeIds = alreadyHome.map((t) => t.id).toSet();
      for (final entry in slice) {
        if (homeIds.contains(entry.id)) continue;
        await db.into(db.transactions).insert(entry.toCompanion(false));
      }
    }
    for (final item in d.removedLineItems) {
      await db
          .into(db.lineItems)
          .insert(item.toCompanion(false), mode: InsertMode.insertOrIgnore);
    }
    for (var i = 0; i < d.movedTransactionIds.length; i += _undoIdChunk) {
      final slice = d.movedTransactionIds.sublist(
        i,
        (i + _undoIdChunk).clamp(0, d.movedTransactionIds.length),
      );
      await (db.update(db.transactions)
            ..where((t) => t.id.isIn(slice) & t.categoryId.equals(d.generalId)))
          .write(TransactionsCompanion(categoryId: Value(d.category.id)));
    }
  });

  /// Persists one section's new drag order (§2.4): sortOrder = list index.
  Future<void> reorderCategories({
    required bool income,
    required List<int> orderedIds,
  }) => db.transaction(() async {
    for (var i = 0; i < orderedIds.length; i++) {
      await (db.update(db.categories)..where((t) => t.id.equals(orderedIds[i])))
          .write(CategoriesCompanion(sortOrder: Value(i)));
    }
  });

  Future<List<Category>> categories({bool? income}) {
    final q = db.select(db.categories)
      ..orderBy([(t) => OrderingTerm.asc(t.sortOrder)]);
    if (income != null) q.where((t) => t.isIncome.equals(income));
    return q.get();
  }

  Stream<List<Category>> watchCategories() => (db.select(
    db.categories,
  )..orderBy([(t) => OrderingTerm.asc(t.sortOrder)])).watch();

  /// One QuickAdd insert: unsigned amount + explicit kind (§3 sign rule —
  /// the row stores magnitude, the label carries the sign).
  Future<int> addEntry({
    required DateTime date,
    required Money amount,
    required bool isIncome,
    required int categoryId,
    String? note,
    String? baseCurrencyCode,
    double? fxRate,
  }) async {
    if (amount.isNegative) {
      throw ArgumentError('ledger amounts are unsigned; kind carries the sign');
    }
    final account = await defaultAccount();
    return addTransaction(
      accountId: account.id,
      date: date,
      amount: amount,
      source: TransactionSource.manual,
      categoryId: categoryId,
      note: note,
      isIncome: isIncome,
      // E5 §6: entry in a foreign currency snapshots the device base at
      // save time; a null rate still saves the row ("entry never blocks").
      baseCurrencyCode: baseCurrencyCode,
      fxRate: fxRate,
    );
  }

  /// Reactive month list, newest day/entry first (spec §2.1: the saved row
  /// is already visible at the top). Category and merchant names joined in,
  /// so the UI needs no second query (#45: the payee a scan review stores
  /// must be the payee the list shows).
  Stream<List<LedgerEntryData>> watchMonth(String yearMonth) {
    final r = monthRange(yearMonth);
    final tx = db.transactions;
    // JoinedSelectStatement takes plain expressions (no row-typed callbacks).
    final q =
        db.select(tx).join([
            leftOuterJoin(
              db.categories,
              db.categories.id.equalsExp(tx.categoryId),
            ),
            leftOuterJoin(
              db.merchants,
              db.merchants.id.equalsExp(tx.merchantId),
            ),
          ])
          ..where(tx.dateDays.isBetweenValues(r.fromDays, r.toDays))
          // §3.5: goal movements never appear in the ledger list — and the
          // balance strip sums these rows, so it is excluded there too.
          ..where(tx.goalId.isNull())
          ..orderBy([OrderingTerm.desc(tx.dateDays), OrderingTerm.desc(tx.id)]);
    // Bench ruling-B (2026-11-12): the SHEET tail is build-side (FrameTiming
    // split: verge br99=92 ms vs rr99=25 ms at n=460; the same work costs the
    // tablet 25 ms — a CPU-speed ratio, not a GPU one). The dominant cost is
    // this map re-running for the WHOLE month on every write: per row it paid
    // eight readTable lookups and two DateTime rebuilds. One hoisted read and
    // one memoized day conversion; semantics identical.
    //
    // The memo is built INSIDE the map, one per emission, and that lifetime is
    // the point. A local DateTime stores an instant, not a day: its Y/M/D are
    // recomputed from the process's zone on every read, so a local-midnight
    // value minted under one zone reports the previous calendar day once the
    // device has moved west (measured 2026-12-15: a UTC-midnight instant reads
    // back as 2026-11-04 18:00 in America/Chicago). Hoisting the map above the
    // stream — which is what this used to do — caches that value for the life
    // of the subscription, and nothing rebuilds the ledger stream when the zone
    // changes. A month spans at most 31 distinct days, so per-emission memoizing
    // keeps the entire win: ruling-B's cost was 460 conversions per write,
    // not 31.
    return q.watch().map((rows) {
      final dayMemo = <int, DateTime>{};
      return [
        for (final row in rows)
          () {
            final t = row.readTable(tx); // one lookup, not eight
            return LedgerEntryData(
              id: t.id,
              // Epoch days are calendar days: rebuild local wall-clock so day
              // headers never shift across time zones (negative offsets!).
              // A month spans at most 31 distinct days — memoize the pair.
              day: dayMemo.putIfAbsent(
                t.dateDays,
                () => _localDay(dateFromEpochDay(t.dateDays)),
              ),
              amountMinor: t.amountMinor,
              currencyCode: t.currencyCode,
              baseAmountMinor: t.baseAmountMinor,
              fxRate: t.fxRate,
              isIncome: t.isIncome,
              categoryId: t.categoryId,
              // Outer-joined: null category must not throw.
              categoryName: row.read(db.categories.name),
              categoryIcon: row.read(db.categories.icon),
              // Outer-joined, same rule: a row without a merchant is normal.
              merchant: row.read(db.merchants.name),
              note: t.note,
              imageRef: t.imageRef,
            );
          }(),
      ];
    });
  }

  /// E5 §6: the manual-rate correction for a saved foreign row — either a
  /// "No rate" row (offline at save) or a rate the user wants amended. The
  /// base snapshot is recomputed through core's audited [Money.convertTo]
  /// from the row's stored amount; the same call restamps a row whose rate
  /// was already machine-supplied. Device base resolves at write time, like
  /// every other snapshot path.
  Future<void> setManualRate({required int id, required double fxRate}) async {
    if (!fxRate.isFinite || fxRate <= 0) {
      throw ArgumentError.value(fxRate, 'fxRate', 'must be positive');
    }
    final row = await (db.select(
      db.transactions,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return;
    final baseCode = await baseCurrency() ?? 'USD';
    final baseMinor = Money(
      row.amountMinor,
      Currency.resolve(row.currencyCode),
    ).convertTo(Currency.resolve(baseCode), fxRate).minorUnits;
    await (db.update(db.transactions)..where((t) => t.id.equals(id))).write(
      TransactionsCompanion(
        fxRate: Value(fxRate),
        baseAmountMinor: Value(baseMinor),
        // A manual rate is a re-price: keep the era it is now priced against,
        // and the value it replaces. `base_amount_prev` holds the immediately
        // previous figure, not the original one — a second edit overwrites
        // it, which is what the column comment promises (see `Transactions`).
        baseCurrencyCode: Value(baseCode),
        baseAmountPrev: Value(row.baseAmountMinor),
      ),
    );
  }

  /// Fetch-then-delete so a SnackBar Undo (§2.1, zero dialogs) can re-insert
  /// the exact row **and its item lines** (#80).
  ///
  /// The rows are read inside the same transaction that removes them, so an Undo
  /// cannot put back a set the delete never took — the shape [CategoryDeletion]
  /// already uses for a category. Before #80 this returned the bare `Transaction`,
  /// and because nothing cascades (drift declares no foreign keys) the item lines
  /// were destroyed with the row while Undo put back only the row: silent data
  /// loss behind the affordance whose whole job is to prevent it.
  Future<EntryDeletion?> deleteEntry(int id) async {
    return db.transaction(() async {
      final row = await (db.select(
        db.transactions,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (row == null) return null;
      // Read before removing: this read decides what Undo can restore (#80).
      final items = await (db.select(
        db.lineItems,
      )..where((li) => li.transactionId.equals(id))).get();
      // The item lines go with their transaction. Nothing cascades here — drift
      // declares no foreign keys — so until now they outlived the row and were
      // counted by every per-item aggregate. The v7 sweep cleans the past; this
      // is what stops the store from manufacturing the damage (and the integrity
      // report from flagging this build's own deletes, review lane MAJOR).
      await (db.delete(
        db.lineItems,
      )..where((li) => li.transactionId.equals(id))).go();
      await (db.delete(db.transactions)..where((t) => t.id.equals(id))).go();
      return EntryDeletion(entry: row, lineItems: items);
    });
  }

  /// Puts one deleted entry back with its item lines under the ids they had.
  /// Insert, never upsert: `Transactions.id` and `LineItems.id` are both
  /// AUTOINCREMENT, which SQLite never reuses, so nothing created during the
  /// snack bar's window can be sitting on these ids.
  ///
  /// One transaction, like the delete that produced [EntryDeletion]
  /// (`deleteEntry` above). Without it the parent row and its item lines were
  /// separate autocommitted statements, so a failure anywhere in the loop left
  /// an entry whose parts no longer match: measured on the unwrapped code, a
  /// refusal on the second item line restored the transaction plus one of its
  /// two lines (#89). That shape is invisible in the ledger UI, keeps the row's
  /// own amount, and is counted by every per-item aggregate — and nothing
  /// detects it afterwards, because drift declares no foreign key on
  /// `line_items.transaction_id` to reject the orphan (the same gap #91 is
  /// about from the index side).
  Future<void> restoreEntry(EntryDeletion d) async {
    final row = d.entry;
    // The conflict path below stays inside the transaction on purpose: a
    // swallowed UNIQUE conflict is a decision to keep what the re-import wrote,
    // not an error to roll back, and the item lines that follow are
    // `insertOrIgnore` for the same reason. Rolling the transaction back is for
    // everything else — and anything else rethrows, so the undo leaves the
    // store exactly as the delete found it.
    await db.transaction(() async {
      try {
        await db
            .into(db.transactions)
            .insert(
              TransactionsCompanion.insert(
                id: Value(row.id), // Undo reuses the exact row id (§2.1).
                accountId: row.accountId,
                dateDays: row.dateDays,
                amountMinor: row.amountMinor,
                currencyCode: row.currencyCode,
                source: row.source,
                categoryId: Value(row.categoryId),
                merchantId: Value(row.merchantId),
                note: Value(row.note),
                imageRef: Value(row.imageRef),
                baseAmountMinor: Value(row.baseAmountMinor),
                fxRate: Value(row.fxRate),
                // Undo restores the FX era too: dropping the stamp here would
                // turn a priced row back into an undateable one.
                baseCurrencyCode: Value(row.baseCurrencyCode),
                baseAmountPrev: Value(row.baseAmountPrev),
                isIncome: Value(row.isIncome),
                goalId: Value(row.goalId),
                // Undo restores the row *exactly*, bank id included: dropping
                // `external_id` here silently disarmed the partial unique index,
                // so the next statement import re-created the transaction the
                // user had just deleted and re-added (finding C).
                externalId: Value(row.externalId),
              ),
            );
      } on Object catch (e) {
        // Undo runs behind a SnackBar button with nothing above it to catch a
        // throw. If the statement was re-imported between the delete and the
        // undo, this row's bank id is already in the ledger — the transaction is
        // present, in the form the import wrote — so the parent insert is
        // skipped rather than raising an unhandled UNIQUE exception five seconds
        // after a tap. Only the parent insert: the item lines below still go
        // back, which is the rest of the undo (review lane, NIT — "no-op" was
        // the wrong word for a path that writes half the payload by design).
        // Anything else still propagates, and the transaction around this body
        // then takes the whole undo back with it (#89).
        if (!isUniqueConflict(e)) rethrow;
      }
      // The item lines come back with the row (#80). `insertOrIgnore` because a
      // whole-store restore landing inside the snack's window would have written
      // these ids back already.
      for (final li in d.lineItems) {
        await db
            .into(db.lineItems)
            .insert(li.toCompanion(false), mode: InsertMode.insertOrIgnore);
      }
    });
  }
}

/// One entry delete's Undo payload: the row and the item lines that went with it
/// (#80). Held in memory for the length of the snack bar's window.
class EntryDeletion {
  const EntryDeletion({required this.entry, required this.lineItems});

  final Transaction entry;

  /// The transaction's item lines, read before the delete removed them. Empty for
  /// most rows — v1 writes line items only when a statement reconciled to the
  /// row's amount at parse time (`csv_import.dart`), and nothing else in the app
  /// writes here yet.
  final List<LineItemRow> lineItems;
}

/// What one account's cascade deletion removed, held in memory for the length
/// of a snack bar so `Undo` can put it back with the ids it had.
///
/// A value rather than a cursor on purpose: the window it lives in is seconds
/// long, and its rows are read inside the same transaction that deletes them,
/// so the number read aloud and the rows that fell cannot disagree.
class AccountDeletion {
  const AccountDeletion({
    required this.account,
    required this.transactions,
    required this.lineItems,
  });

  final Account account;
  final List<Transaction> transactions;
  final List<LineItemRow> lineItems;

  /// The count the snack bar reads aloud — measured from the rows actually
  /// deleted, never from a second query that could drift from the delete.
  int get entryCount => transactions.length;
}

/// The last active account cannot be deleted or archived: every entry needs an
/// account, and with none left [LedgerRepository.defaultAccount] would silently
/// seed one in the base currency instead of asking.
class LastActiveAccountException implements Exception {
  const LastActiveAccountException();

  @override
  String toString() =>
      'LastActiveAccountException: at least one account must stay active';
}

/// Everything one [deleteCategory] removed, kept in hand so the snack bar's
/// Undo can put it back verbatim (owner ruling on #64, 2026-12-16: the answer
/// to a destructive default is reversibility, not a different rule).
///
/// Rows, not counts: [CategoryDeleteImpact] is what the user was told and this
/// is what was taken, both built inside the same transaction from the same
/// reads, so an Undo cannot restore a set the delete never removed.
class CategoryDeletion {
  const CategoryDeletion({
    required this.category,
    required this.removedTransactions,
    required this.removedLineItems,
    required this.movedTransactionIds,
    required this.removedRules,
    required this.removedBudgets,
    required this.generalId,
  });

  final Category category;

  /// The reserved row the kept entries were moved to. Undo needs it because
  /// those entries are not restored, they are moved back — and only an entry
  /// that still answers to this row is moved. If the user recategorised one
  /// during the snack's window, that is the newer decision and Undo leaves it
  /// where they put it (§2.1: restore, do not clobber).
  final int generalId;

  /// Entries dated after the cut: the delete removed these outright.
  final List<Transaction> removedTransactions;

  /// Their item lines, taken first because nothing cascades here.
  final List<LineItemRow> removedLineItems;

  /// Entries dated on or before the cut. These were never destroyed — their
  /// `categoryId` was rewritten to the reserved General row — so Undo
  /// rewrites them back instead of inserting anything.
  final List<int> movedTransactionIds;

  final List<RecurringRule> removedRules;
  final List<Budget> removedBudgets;
}

/// One delete's promise and its Undo payload, returned together so a caller
/// cannot show counts read from one query and undo a different write.
class CategoryDeleteResult {
  const CategoryDeleteResult({required this.impact, required this.undo});

  final CategoryDeleteImpact impact;
  final CategoryDeletion undo;
}

/// What a category delete did (owner ruling 2026-12-16, issue #64). The
/// confirm dialog builds its sentence from these counts *before* the call,
/// the snackbar repeats them after, and a test asserts them: "the exact
/// consequence named" (ux-ruleset C1) is only exact if the numbers are real.
class CategoryDeleteImpact {
  const CategoryDeleteImpact({
    required this.category,
    required this.keptPast,
    required this.removedFuture,
    required this.removedRules,
    required this.removedBudgets,
    required this.generalName,
    required this.cutAt,
  });

  /// The category the user deleted, for the message.
  final String category;

  /// Entries that stayed, and moved to [generalName]. Their amounts are
  /// untouched — the ruling's whole point is that history survives.
  final int keptPast;
  final int removedFuture;
  final int removedRules;
  final int removedBudgets;

  /// Which reserved row the kept entries answered to ('General' or
  /// 'General income', by the deleted category's income flag).
  final String generalName;

  /// The instant this measurement's past/future cut was taken — the ruler,
  /// carried with the numbers. A caller that showed a preview must hand it
  /// back (`deleteCategory(id, now: preview.cutAt)`) instead of taking a
  /// fresh clock: a dialog opened at 23:59:59 and confirmed after midnight
  /// would otherwise perform a different split than the one it named
  /// (review lane, 2026-12-16).
  final DateTime cutAt;

  /// True when the delete only moved rows: nothing was destroyed, so the
  /// UI says "moved" rather than implying a loss (ux B2: confirmation
  /// reflects reality).
  bool get movedOnly =>
      removedFuture == 0 && removedRules == 0 && removedBudgets == 0;
}

/// Thrown when the caller asks to delete a reserved category. Not an
/// [ArgumentError]: the UI catches this one specifically to explain the
/// rule instead of showing a generic failure.
class ReservedCategoryException implements Exception {
  const ReservedCategoryException(this.name);
  final String name;

  @override
  String toString() => 'ReservedCategoryException: $name is reserved';
}
