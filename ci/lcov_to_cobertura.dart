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

// lcov.info -> cobertura.xml, because this Flutter floor prints lcov
// and GitLab's MR coverage widget speaks cobertura. No dependency, no
// plugin, testable on the host: the converter is a program, not a
// prayer. Also prints the house's COVERAGE TOTAL line — the job's
// `coverage:` regex reads exactly that.
import 'dart:io';

void main(List<String> args) {
  final input = File(args.isNotEmpty ? args[0] : 'coverage/lcov.info');
  final output = File(args.length > 1 ? args[1] : 'coverage/cobertura.xml');
  if (!input.existsSync()) {
    stderr.writeln('no lcov at ${input.path}');
    exit(2);
  }
  final files = <String, Map<int, int>>{}; // path -> line -> hits
  final fileTotals = <String, List<int>>{}; // path -> [LF, LH]
  String? cur;
  for (final line in input.readAsLinesSync()) {
    if (line.startsWith('SF:')) {
      cur = line.substring(3).replaceFirst('${Directory.current.path}/', '');
      files.putIfAbsent(cur, () => <int, int>{});
      fileTotals.putIfAbsent(cur, () => <int>[0, 0]);
    } else if (line.startsWith('DA:') && cur != null) {
      final parts = line.substring(3).split(',');
      final n = int.tryParse(parts[0]);
      final hits = int.tryParse(parts[1]);
      if (n != null && hits != null) files[cur]![n] = hits;
    } else if (line.startsWith('LF:') && cur != null) {
      fileTotals[cur]![0] = int.tryParse(line.substring(3)) ?? 0;
    } else if (line.startsWith('LH:') && cur != null) {
      fileTotals[cur]![1] = int.tryParse(line.substring(3)) ?? 0;
    }
  }
  var lf = 0, lh = 0;
  for (final t in fileTotals.values) {
    lf += t[0];
    lh += t[1];
  }
  final rate = lf == 0 ? 0.0 : lh / lf;
  final sb = StringBuffer()
    ..writeln('<?xml version="1.0" encoding="UTF-8" standalone="no"?>')
    ..writeln(
      '<coverage line-rate="$rate" branch-rate="0" lines-covered="$lh" '
      'lines-valid="$lf" version="0.1">',
    )
    ..writeln('  <packages>')
    ..writeln('    <package name="app" line-rate="$rate">')
    ..writeln('      <classes>');
  for (final entry in files.entries) {
    final t = fileTotals[entry.key]!;
    final frate = t[0] == 0 ? 0.0 : t[1] / t[0];
    sb
      ..writeln(
        '        <class filename="${_esc(entry.key)}" line-rate="$frate">',
      )
      ..writeln('          <lines>');
    final lines = entry.value.keys.toList()..sort();
    for (final n in lines) {
      sb.writeln(
        '            <line number="$n" hits="${entry.value[n]}" branch="false"/>',
      );
    }
    sb
      ..writeln('          </lines>')
      ..writeln('        </class>');
  }
  sb
    ..writeln('      </classes>')
    ..writeln('    </package>')
    ..writeln('  </packages>')
    ..writeln('</coverage>');
  output.parent.createSync(recursive: true);
  output.writeAsStringSync(sb.toString());
  stdout.writeln('COVERAGE TOTAL: ${(rate * 100).toStringAsFixed(1)}%');

  // Report-only money-path line (owner ruling 2026-12-14): same lcov data,
  // filtered to the ledger/backup/integrity paths. Never a verdict — no
  // threshold, and an empty filter prints "unavailable" and moves on.
  const moneyPaths = [
    'packages/data/lib/src/ledger_repository.dart',
    'packages/data/lib/src/backup.dart',
    'packages/data/lib/src/backup_crypto.dart',
    'packages/data/lib/src/restore_gate.dart',
  ];
  final matched = fileTotals.keys.where((p) {
    if (moneyPaths.contains(p)) return true;
    return p.startsWith('packages/data/lib/src/') && p.contains('integrity');
  }).toList();
  if (matched.isEmpty) {
    stdout.writeln(
      'COVERAGE MONEY-PATHS: unavailable (no matching lcov entries)',
    );
  } else {
    var mlf = 0, mlh = 0;
    for (final p in matched) {
      mlf += fileTotals[p]![0];
      mlh += fileTotals[p]![1];
    }
    final mrate = mlf == 0 ? 0.0 : mlh / mlf;
    stdout.writeln(
      'COVERAGE MONEY-PATHS: ${(mrate * 100).toStringAsFixed(1)}% '
      '(files: ${matched.length}, lines: $mlh/$mlf)',
    );
  }
}

String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
