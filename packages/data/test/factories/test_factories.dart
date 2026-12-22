// Steiner Budget — test object factories for common domain entities.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:core/core.dart' show TransactionSource;
import 'package:data/data.dart';

/// Factory for creating test transactions with sensible defaults.
Transaction createTestTransaction({
  required int accountId,
  required int dateDays,
  required int amountMinor,
  String currencyCode = 'USD',
  TransactionSource source = TransactionSource.manual,
  int? merchantId,
  String? note,
}) {
  return Transaction(
    id: 0,
    accountId: accountId,
    dateDays: dateDays,
    amountMinor: amountMinor,
    currencyCode: currencyCode,
    source: source,
    merchantId: merchantId,
    note: note,
    isIncome: amountMinor > 0,
  );
}

/// Factory for creating test budgets.
Budget createTestBudget({
  required int categoryId,
  required String yearMonth,
  required int limitMinor,
  String currencyCode = 'USD',
  String periodType = 'monthly',
}) {
  return Budget(
    id: 0,
    categoryId: categoryId,
    yearMonth: yearMonth,
    limitMinor: limitMinor,
    currencyCode: currencyCode,
    periodType: periodType,
    
  );
}

/// Factory for creating test accounts.
Account createTestAccount({
  required String name,
  String currencyCode = 'USD',
}) {
  return Account(
    id: 0,
    name: name,
    currencyCode: currencyCode,
    isArchived: false,
    createdAtMs: DateTime.now().millisecondsSinceEpoch,
  );
}
