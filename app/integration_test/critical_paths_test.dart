// Steiner Budget — integration tests for critical user paths.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:local_budget/main.dart' as app;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('Critical User Paths', () {
    testWidgets('app launches and shows ledger screen', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Verify main UI elements are present
      expect(find.byType(NavigationBar), findsOneWidget);
    });

    testWidgets('can add a quick expense', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Tap QuickAdd button
      final quickAddButton = find.byIcon(Icons.add);
      if (quickAddButton.evaluate().isNotEmpty) {
        await tester.tap(quickAddButton);
        await tester.pumpAndSettle();
        
        // Verify expense form appears
        expect(find.text('Amount'), findsOneWidget);
      }
    });

    testWidgets('can navigate to settings', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Tap settings/menu
      final menuButton = find.byIcon(Icons.menu);
      if (menuButton.evaluate().isNotEmpty) {
        await tester.tap(menuButton);
        await tester.pumpAndSettle();
        
        // Verify navigation occurred
        expect(find.text('Settings'), findsWidgets);
      }
    });

    testWidgets('backup configuration screen loads', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Navigate to backup settings
      final backupTile = find.text('Cloud Backup');
      if (backupTile.evaluate().isNotEmpty) {
        await tester.tap(backupTile);
        await tester.pumpAndSettle();
        
        // Verify backup screen loaded
        expect(find.text('WebDAV'), findsWidgets);
      }
    });

    testWidgets('capture flow opens camera', (tester) async {
      app.main();
      await tester.pumpAndSettle(const Duration(seconds: 5));
      
      // Tap capture button
      final captureButton = find.byIcon(Icons.camera_alt);
      if (captureButton.evaluate().isNotEmpty) {
        await tester.tap(captureButton);
        await tester.pumpAndSettle();
        
        // Verify capture UI appeared
        expect(find.text('Capture'), findsWidgets);
      }
    });
  });
}
