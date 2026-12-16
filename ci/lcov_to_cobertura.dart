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
//
// `--money-only` (data lane): parse and print ONLY the ruled money-path
// line; this branch writes no XML and prints no COVERAGE TOTAL (the default
// branch above still does both — that is what the app lane's `coverage:`
// regex reads). The money scope cannot be answered by
// the app lane — `flutter test --coverage` instruments the app package, so
// its lcov contains nothing but `lib/**` and the ruled files live in
// packages/data. Measured 2026-12-16: every `SF:` line of the app lane's
// artifact began with `lib/`, and the money line printed "unavailable" on
// every pipeline since it was wired (owner ruling 2026-12-14). A number that
// can never exist is not a report; it is decoration.
import 'dart:io';

void main(List<String> args) {
  final input = File(args.isNotEmpty ? args[0] : 'coverage/lcov.info');
  final output = File(args.length > 1 ? args[1] : 'coverage/cobertura.xml');
  final moneyOnly = args.contains('--money-only');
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
  if (!moneyOnly) {
    output.parent.createSync(recursive: true);
    output.writeAsStringSync(sb.toString());
    stdout.writeln('COVERAGE TOTAL: ${(rate * 100).toStringAsFixed(1)}%');
  }

  // Report-only money-path line (owner ruling 2026-12-14): same lcov data,
  // filtered to the ledger/backup/integrity paths. Never a verdict — no
  // threshold. Matched by suffix because the SF: prefix depends on the lane
  // that produced the file (the app lane reads `lib/...`, the data lane
  // reads `lib/src/...` once its own directory is stripped): an exact-match
  // filter is how this line silently became a permanent "unavailable".
  const moneySuffixes = [
    'lib/src/ledger_repository.dart',
    'lib/src/backup.dart',
    'lib/src/backup_crypto.dart',
    'lib/src/restore_gate.dart',
  ];
  final matched = fileTotals.keys.where((p) {
    if (moneySuffixes.any((s) => p.endsWith(s))) return true;
    // Ruled file, ruled tail: `integrity.dart` in a `lib/src/`, not any path
    // that happens to contain the word — a scope that widens itself is a
    // scope nobody ruled (review lane NIT).
    return p.contains('lib/src/') && p.endsWith('integrity.dart');
  }).toList()..sort();
  if (matched.isEmpty) {
    stdout.writeln(
      'COVERAGE MONEY-PATHS: not measured here — none of the ruled files '
      'appear in this lcov (${fileTotals.length} files scanned). They are '
      'compiled in packages/data; the data lane answers this with '
      '--money-only.',
    );
  } else {
    var mlf = 0, mlh = 0;
    for (final p in matched) {
      mlf += fileTotals[p]![0];
      mlh += fileTotals[p]![1];
    }
    final mrate = mlf == 0 ? 0.0 : mlh / mlf;
    // The source file rides on the line: a scope number whose lane nobody
    // can name is a number that can be quoted out of context (measurement
    // law — scope travels with the figure).
    stdout.writeln(
      'COVERAGE MONEY-PATHS: ${(mrate * 100).toStringAsFixed(1)}% '
      '(files: ${matched.length}, lines: $mlh/$mlf, from ${input.path})',
    );
    // Name them: a scope number nobody can inspect is not evidence.
    for (final p in matched) {
      final t = fileTotals[p]!;
      stdout.writeln('  · ${p.split('/').last} ${t[1]}/${t[0]}');
    }
  }
}

String _esc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');
