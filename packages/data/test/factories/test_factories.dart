// Steiner Budget — test object factories for common domain entities.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:data/data.dart';

/// Factory for creating test transactions with sensible defaults.
Transaction createTestTransaction({
  required int accountId,
  required int dateDays,
  required int amountMinor,
  String currencyCode = 'USD',
  String source = 'manual',
  int? merchantId,
  String? note,
}) {
  return Transaction(
    id: null, // AUTOINCREMENT
    accountId: accountId,
    dateDays: dateDays,
    amountMinor: amountMinor,
    currencyCode: currencyCode,
    source: source,
    merchantId: merchantId,
    note: note,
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
    id: null,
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
    id: null,
    name: name,
    currencyCode: currencyCode,
  );
}
