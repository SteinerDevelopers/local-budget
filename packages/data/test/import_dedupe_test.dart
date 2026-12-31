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

import 'dart:ffi';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

/// Dedupe must be batch-aware and currency-aware, and commit must not trust
/// a stale preview: two identical rows in one file are a duplicate pair even
/// though the ledger has neither yet, and a EUR row is not the same money as
/// a USD row with the same date and minor. Refunds (negative minor) must
/// round-trip through our own export instead of flipping into spend.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  final usd = Currency.resolve('USD');
  final eur = Currency.resolve('EUR');

  group('import dedupe', () {
    late AppDatabase db;
    late LedgerRepository repo;
    late CsvImport imp;
    late int accountId;

    setUp(() async {
      db = AppDatabase.inMemory();
      repo = LedgerRepository(db);
      imp = CsvImport(db);
      accountId = await repo.createAccount(
        name: 'Checking',
        currencyCode: 'USD',
      );
    });
    tearDown(() => db.close());

    test('identical rows within one file: second is a duplicate', () async {
      final file = CsvFileData(
        'date,description,amount\n'
        '2026-11-01,Corner Store,-12.34\n'
        '2026-11-01,Corner Store,-12.34\n',
      );
      final preview = await imp.buildPreview(
        file: file,
        mapping: imp.autoMap(file),
        accountId: accountId,
      );
      expect(preview.rows, hasLength(2));
      expect(preview.rows.first.duplicate, isFalse);
      expect(preview.rows.last.duplicate, isTrue);
      expect(preview.newCount, 1);
    });

    test(
      'same date/minor/direction in another currency is not a duplicate',
      () async {
        // Seed a EUR expense, then import a USD row with the same shape.
        await db.customStatement(
          'INSERT INTO transactions (account_id, date_days, amount_minor, '
          "currency_code, source, is_income) VALUES "
          "($accountId, 20760, 1234, 'EUR', 'manual', 0)",
        );
        final file = CsvFileData(
          'date,description,amount,currency\n'
          '2026-11-01,Corner Store,-12.34,USD\n',
        );
        final preview = await imp.buildPreview(
          file: file,
          mapping: imp.autoMap(file),
          accountId: accountId,
        );
        expect(preview.rows.single.duplicate, isFalse);
      },
    );

    test('commit refuses duplicates even from a stale preview', () async {
      final file = CsvFileData(
        'date,description,amount\n'
        '2026-11-01,Corner Store,-12.34\n'
        '2026-11-01,Corner Store,-12.34\n',
      );
      final preview = await imp.buildPreview(
        file: file,
        mapping: imp.autoMap(file),
        accountId: accountId,
      );
      // Force-include both rows (as a stale preview or a manual pick
      // could): commit must still write only one.
      final commit = await imp.commitRows(
        accountId: accountId,
        currency: usd,
        rows: preview.rows,
      );
      expect(commit.written, 1);
      expect(commit.skipped, hasLength(1));
      final stored = await repo.transactionsForMonth(
        '2026-11',
        accountId: accountId,
      );
      expect(stored, hasLength(1));
    });

    test('refund round-trips through our own export', () async {
      // A refund: negative minor, expense side.
      await db.customStatement(
        'INSERT INTO transactions (account_id, date_days, amount_minor, '
        "currency_code, source, is_income) VALUES "
        "($accountId, 20760, -200, 'USD', 'manual', 0)",
      );
      final exported = await CsvExport(db).build(accountId: accountId);
      expect(exported, contains('refund'));

      final back = AppDatabase.inMemory();
      final backRepo = LedgerRepository(back);
      final target = await backRepo.createAccount(
        name: 'Checking',
        currencyCode: 'USD',
      );
      final file = CsvFileData(exported);
      final preview = await CsvImport(back).buildPreview(
        file: file,
        mapping: CsvImport(back).autoMap(file),
        accountId: target,
      );
      expect(preview.rows.single.minor, -200);
      expect(preview.rows.single.isIncome, isFalse);
      await CsvImport(back).commitRows(
        accountId: target,
        currency: usd,
        rows: preview.rows,
      );
      final stored = await backRepo.transactionsForMonth(
        '2026-11',
        accountId: target,
      );
      expect(stored.single.amountMinor, -200);
      await back.close();
    });

    test('negative-income round-trips with its direction', () async {
      await db.customStatement(
        'INSERT INTO transactions (account_id, date_days, amount_minor, '
        "currency_code, source, is_income) VALUES "
        "($accountId, 20760, -200, 'USD', 'manual', 1)",
      );
      final exported = await CsvExport(db).build(accountId: accountId);
      expect(exported, contains('negative-income'));
      final back = AppDatabase.inMemory();
      final backRepo = LedgerRepository(back);
      final target = await backRepo.createAccount(
        name: 'Checking',
        currencyCode: 'USD',
      );
      final file = CsvFileData(exported);
      final preview = await CsvImport(back).buildPreview(
        file: file,
        mapping: CsvImport(back).autoMap(file),
        accountId: target,
      );
      expect(preview.rows.single.minor, -200);
      expect(preview.rows.single.isIncome, isTrue);
      await CsvImport(back).commitRows(
        accountId: target,
        currency: usd,
        rows: preview.rows,
      );
      final stored = await backRepo.transactionsForMonth(
        '2026-11',
        accountId: target,
      );
      expect(stored.single.amountMinor, -200);
      expect(stored.single.isIncome, isTrue);
      await back.close();
    });

    test('a row with a new bank id commits despite a matching tuple', () async {
      // Seed a ledger row with the same tuple, then commit a row carrying
      // a fresh FITID: the bank id is the stronger key.
      await db.customStatement(
        'INSERT INTO transactions (account_id, date_days, amount_minor, '
        "currency_code, source, is_income, external_id) VALUES "
        "($accountId, 20760, 1234, 'USD', 'manual', 0, 'OLD-1')",
      );
      final row = CsvPreviewRow(
        rowIndex: 0,
        date: DateTime.utc(2026, 11, 1),
        minor: 1234,
        isIncome: false,
        currencyCode: 'USD',
        externalId: 'NEW-1',
      );
      final commit = await imp.commitRows(
        accountId: accountId,
        currency: usd,
        rows: [row],
      );
      expect(commit.written, 1);
      expect(commit.skipped, isEmpty);
    });

    test('kind column pins income/expense without a signed amount', () async {
      final file = CsvFileData(
        'date,description,amount,kind\n'
        '2026-11-01,Salary,2500.00,income\n'
        '2026-11-02,Store,12.34,expense\n',
      );
      final preview = await imp.buildPreview(
        file: file,
        mapping: imp.autoMap(file),
        accountId: accountId,
      );
      expect(preview.rows.first.isIncome, isTrue);
      expect(preview.rows.first.minor, 250000);
      expect(preview.rows.last.isIncome, isFalse);
      expect(preview.rows.last.minor, 1234);
    });
  });

  group('parseAmountCell kind interplay', () {
    test('signed cell without kind keeps the sign rule', () {
      expect(parseAmountCell('-2.00', usd), (minor: 200, isIncome: false));
      expect(parseAmountCell('2.00', usd), (minor: 200, isIncome: true));
    });
  });
}
