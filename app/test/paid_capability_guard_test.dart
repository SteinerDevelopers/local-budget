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

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// #12 — paid only ever adds; nothing once-free gets walled off.
///
/// The owner confirmed this boundary on 2026-12-27: cloud backups, widgets,
/// Insights, and live-FX visibility are the Pro-only surfaces. The other
/// current flavor checks are legacy transfer/free-support behavior and are
/// listed separately below; they are not new paid rows.
///
/// This is a source guard, not a widget test. It scans every Dart file under
/// lib/ and ignores whole-line // comments. A new gate site must have a nearby
/// // #issue reference; an unreferenced site fails the test. The baseline
/// sites are explicit so an empty or wrong scan cannot pass vacuously.
final _issueReference = RegExp(r'^//\s*#\d+');

String _relativePath(File file) {
  final prefix = '${Directory.current.path}/lib/';
  final absolute = file.absolute.path;
  return absolute.startsWith(prefix)
      ? 'lib/${absolute.substring(prefix.length)}'
      : file.path;
}

void main() {
  test(
    'current free capability surface has no unreferenced tier gate (#12)',
    () {
      final lib = Directory('lib');
      expect(
        lib.existsSync(),
        isTrue,
        reason: 'this guard scans lib/ — run it from the app/ package root',
      );

      final knownGateSites = <String, List<String>>{
        'cloud backups': [
          'lib/main.dart: if (FeatureFlags.proTrio) await initCloudAutoBackups(dir);',
          'lib/main.dart: cloud: FeatureFlags.proTrio ? _cloudHub(dir) : null,',
          'lib/main.dart: if (FeatureFlags.proTrio) await pauseAutoBackups();',
          'lib/features/ledger/ledger_screen.dart: cloud: FeatureFlags.proTrio ? widget.cloud : null,',
          'lib/features/manage/manage_screen.dart: if (FeatureFlags.proTrio && widget.cloud != null)',
        ],
        'widgets': [
          'lib/main.dart: if (FeatureFlags.proTrio) {',
          'lib/features/manage/manage_screen.dart: if (FeatureFlags.proTrio)',
        ],
        'Insights': [
          'lib/features/analytics/insights_view.dart: FeatureFlags.proTrio ? child : const SizedBox.shrink();',
          'lib/features/reports/reports_screen.dart: if (s != ReportSegment.insights || FeatureFlags.proTrio)',
        ],
        'live-FX visibility': [
          'lib/features/manage/manage_screen.dart: this.liveFxVisible = FeatureFlags.proTrio,',
        ],
        'legacy transfer/free support': [
          'lib/main.dart: if (!FeatureFlags.proTrio && transfer != null) {',
          'lib/features/manage/manage_screen.dart: if (FeatureFlags.proTrio) _checkFree();',
          'lib/features/manage/manage_screen.dart: if (!FeatureFlags.proTrio)',
          'lib/features/manage/manage_screen.dart: if (FeatureFlags.proTrio && _freeVisible)',
        ],
      };
      final remainingKnownSites = knownGateSites.values
          .expand((sites) => sites)
          .toList();
      final found = <String>{};
      final offenders = <String>[];

      for (final entity in lib.listSync(recursive: true)) {
        if (entity is! File || !entity.path.endsWith('.dart')) continue;
        final lines = entity.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i];
          if (!line.contains('FeatureFlags.proTrio') ||
              line.trimLeft().startsWith('//')) {
            continue;
          }
          final key = '${_relativePath(entity)}: ${line.trim()}';
          found.add(key);
          final knownIndex = remainingKnownSites.indexOf(key);
          if (knownIndex >= 0) {
            // Consume one baseline entry per occurrence. A duplicate of a
            // known line is a new gate, not something the Set could hide.
            remainingKnownSites.removeAt(knownIndex);
            continue;
          }

          // Five lines is enough for the usual // #123 comment immediately
          // above a gate. Require a whole-line comment so a string in the app
          // cannot impersonate an issue reference.
          final hasIssueReference = lines
              .sublist(i > 5 ? i - 5 : 0, i + 1)
              .any((line) => _issueReference.hasMatch(line.trimLeft()));
          if (!hasIssueReference) {
            offenders.add(
              '$key — new tier gate has no nearby // #<issue> reference',
            );
          }
        }
      }

      expect(
        found,
        isNotEmpty,
        reason:
            'the scan found no gate sites; check the app/ working directory',
      );
      expect(
        remainingKnownSites,
        isEmpty,
        reason:
            'known gate sites disappeared; review this deliberate boundary '
            'change and update the guard with its issue reference:\n'
            '${remainingKnownSites.join('\n')}',
      );
      expect(
        offenders,
        isEmpty,
        reason:
            'a new tier gate needs a nearby // #<issue> reference, or an '
            'owner-reviewed update to this baseline:\n${offenders.join('\n')}',
      );
    },
  );
}
