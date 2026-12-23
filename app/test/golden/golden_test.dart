// Steiner Budget — golden/screenshot tests for visual regression.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:golden_toolkit/golden_toolkit.dart';
import 'package:local_budget/design/tokens.dart';
import 'package:local_budget/features/quickadd/keypad.dart';

void main() {
  setUpAll(() async {
    await loadAppFonts();
  });

  testGoldens('Keypad renders with correct layout', (tester) async {
    await tester.pumpWidgetBuilder(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(
          body: Keypad(
            onDigit: (_) {},
            onDot: () {},
            onBackspace: () {},
          ),
        ),
      ),
      surfaceSize: const Size(400, 500),
    );
    await tester.pumpAndSettle();
    await screenMatchesGolden(tester, 'keypad_layout');
  });

  testGoldens('QuickAdd amount display renders with tabular figures', (
    tester,
  ) async {
    late BuildContext ctx;
    await tester.pumpWidgetBuilder(
      Builder(
        builder: (context) {
          ctx = context;
          return MaterialApp(
            theme: ThemeData(useMaterial3: true),
            home: Scaffold(
              body: Center(
                child: Text(
                  '\u2212\$25.43',
                  style: Tokens.amount(ctx, size: Tokens.amountHeroSize),
                ),
              ),
            ),
          );
        },
      ),
      surfaceSize: const Size(400, 100),
    );
    await tester.pumpAndSettle();
    await screenMatchesGolden(tester, 'quickadd_amount');
  });

  testGoldens('Month title renders correctly', (tester) async {
    final now = DateTime.now();
    final title =
        '${now.year.toString().padLeft(4, '0')}-${now.month.toString().padLeft(2, '0')}';
    await tester.pumpWidgetBuilder(
      MaterialApp(
        theme: ThemeData(useMaterial3: true),
        home: Scaffold(body: Center(child: Text(title))),
      ),
      surfaceSize: const Size(400, 100),
    );
    await tester.pumpAndSettle();
    await screenMatchesGolden(tester, 'month_title');
  });
}
