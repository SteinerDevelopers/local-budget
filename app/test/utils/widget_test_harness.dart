// Steiner Budget — shared widget test harness.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:leak_tracker_flutter_testing/leak_tracker_flutter_testing.dart';

/// Wrap a widget test with leak tracking and in-memory database setup.
/// 
/// Usage:
///   testWidgets('my test', (tester) async {
///     await runWidgetTest(tester, (db) async {
///       // Test body with access to db
///     });
///   });
Future<void> runWidgetTest(
  WidgetTester tester,
  Future<void> Function(AppDatabase db) testBody,
) async {
  final db = AppDatabase.inMemory();
  
  await LeakTracker.run(
    () async {
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: Center(child: Text('Test')))),
      );
      
      await testBody(db);
      
      await db.close();
    },
  );
}

/// Pump a widget tree with standard test configuration.
Future<void> pumpTestWidget(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(MaterialApp(home: child));
  await tester.pumpAndSettle();
}
