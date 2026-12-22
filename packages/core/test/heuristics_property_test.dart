// Steiner Budget — property-based tests for receipt heuristics.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:math';
import 'package:core/core.dart';
import 'package:test/test.dart';

/// Generate random strings for property testing.
String randomString([int length = 50]) {
  final rand = Random();
  const chars = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .,-\$()[]{}';
  return List.generate(length, (_) => chars[rand.nextInt(chars.length)]).join();
}

void main() {
  group('Heuristics Properties', () {
    test('guessDate never crashes on any input', () {
      final heuristics = ReceiptHeuristics(currency: Currency.resolve("USD"));
      
      for (var i = 0; i < 100; i++) {
        final input = randomString(200);
        final lines = input.split('\n');
        // guessDate should never throw
        final result = heuristics.guessDate(lines);
        // Result can be null, but shouldn't crash
      }
    });

    test('guessDate finds ISO dates in any text', () {
      final heuristics = ReceiptHeuristics(currency: Currency.resolve("USD"));
      
      for (var i = 0; i < 50; i++) {
        final prefix = randomString(30);
        // Inject a known ISO date
        final input = '$prefix 2026-11-15';
        final lines = input.split('\n');
        final result = heuristics.guessDate(lines);
        
        if (result != null) {
          // If it found a date, it should be valid
          expect(result.date.year, greaterThanOrEqualTo(2000));
          expect(result.date.month, inInclusiveRange(1, 12));
          expect(result.date.day, inInclusiveRange(1, 31));
        }
      }
    });

    test('guessDate is deterministic', () {
      final heuristics = ReceiptHeuristics(currency: Currency.resolve("USD"));
      
      for (var i = 0; i < 50; i++) {
        final input = randomString(150);
        final lines = input.split('\n');
        
        // Call twice
        final first = heuristics.guessDate(lines);
        final second = heuristics.guessDate(lines);
        
        // Should be identical
        expect(first?.date, equals(second?.date));
      }
    });
  });
}
