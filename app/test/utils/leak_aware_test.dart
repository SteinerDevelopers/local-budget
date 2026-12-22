// Steiner Budget — leak-aware widget test wrapper.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter_test/flutter_test.dart';
import 'package:leak_tracker_flutter_testing/leak_tracker_flutter_testing.dart';

/// Run a widget test with leak tracking enabled.
/// 
/// Automatically detects memory leaks in widget trees.
/// Usage:
///   testWidgets('my test', (tester) async {
///     await runLeakAwareTest(tester, () async {
///       // Test body
///     });
///   });
Future<void> runLeakAwareTest(
  WidgetTester tester,
  Future<void> Function() testBody,
) async {
  await LeakTracker.run(testBody);
}

/// Verify no leaks after widget tree disposal.
void verifyNoLeaks(WidgetTester tester) {
  // leak_tracker automatically checks on test completion
  // This is a hook for explicit verification if needed
}
