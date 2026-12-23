// Steiner Budget — property-based tests for statement line parser.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:math';

import 'package:core/core.dart';
import 'package:data/data.dart';
import 'package:test/test.dart';

void main() {
  final rng = Random.secure();
  final usd = Currency.resolve('USD');

  group('Statement parser properties', () {
    test('never crashes on random input', () {
      for (var i = 0; i < 200; i++) {
        final len = rng.nextInt(500);
        final chars = List.generate(
          len,
          (_) => String.fromCharCode(rng.nextInt(128)),
        ).join();
        StatementLines.tryParse([chars], currency: usd);
      }
    });

    test('always returns null or a StatementParse (never throws)', () {
      for (var i = 0; i < 100; i++) {
        final result = StatementLines.tryParse(
          [r'random ${rng.nextDouble()} text'],
          currency: usd,
        );
        expect(result, anyOf(isNull, isA<StatementParse>()));
      }
    });

    test('parses well-formed CSV lines deterministically', () {
      const lines = [
        '10/01/2026,COFFEE SHOP,-4.50',
        '10/02/2026,GAS STATION,-35.00',
      ];
      final r1 = StatementLines.tryParse(lines, currency: usd);
      final r2 = StatementLines.tryParse(lines, currency: usd);
      expect(r1 != null, r2 != null);
      if (r1 != null && r2 != null) {
        expect(r1.rows.length, r2.rows.length);
        for (var i = 0; i < r1.rows.length; i++) {
          expect(r1.rows[i].description, r2.rows[i].description);
          expect(r1.rows[i].minor, r2.rows[i].minor);
        }
      }
    });

    test('extracts amounts from various formats without crashing', () {
      final formats = [
        '10/01/2026,TEST,-4.50',
        '10/01/2026,TEST,\u22124.50',
        '10/01/2026,TEST,4.50-',
        r'10/01/2026,TEST,-$4.50',
      ];
      for (final f in formats) {
        StatementLines.tryParse([f], currency: usd);
      }
    });

    test('handles empty and whitespace-only input gracefully', () {
      expect(StatementLines.tryParse(const [], currency: usd), isNull);
      expect(StatementLines.tryParse(const [''], currency: usd), isNull);
      expect(StatementLines.tryParse(const ['   '], currency: usd), isNull);
    });
  });
}
