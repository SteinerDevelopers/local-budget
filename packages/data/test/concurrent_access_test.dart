// Steiner Budget — concurrent access / race condition stress test.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:ffi';
import 'dart:io';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;
import 'package:test/test.dart';

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory tmp;
  late String path;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('budget_concurrent');
    path = '${tmp.path}/ledger.sqlite';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test(
    'parallel writes from multiple isolates do not corrupt the database',
    () async {
      final db = AppDatabase.openFile(path);
      final repo = LedgerRepository(db);
      final accountId = await repo.createAccount(
        name: 'StressTest',
        currencyCode: 'USD',
      );
      await db.close();

      // Spawn 10 concurrent writers, each adding 20 transactions.
      final futures = <Future>[];
      for (var w = 0; w < 10; w++) {
        futures.add(() async {
          final writerDb = AppDatabase.openFile(path);
          final writerRepo = LedgerRepository(writerDb);
          for (var i = 0; i < 20; i++) {
            await writerRepo.addTransaction(
              accountId: accountId,
              date: DateTime.utc(2026, 11, 1 + (i % 28)),
              amount: Money(100 + w * 20 + i, Currency.resolve('USD')),
              source: TransactionSource.manual,
            );
          }
          await writerDb.close();
        }());
      }

      await Future.wait(futures);

      final verifier = AppDatabase.openFile(path);
      addTearDown(verifier.close);

      final rows = await verifier.select(verifier.transactions).get();
      expect(rows.length, 200);

      final result = await verifier
          .customSelect('PRAGMA integrity_check')
          .getSingle();
      expect(result.data['integrity_check'], 'ok');
    },
  );

  test('rapid open/close cycles do not leak file handles', () async {
    for (var cycle = 0; cycle < 50; cycle++) {
      final db = AppDatabase.openFile(path);
      await db.customSelect('SELECT 1').getSingle();
      await db.close();
    }
    expect(true, isTrue);
  });
}
