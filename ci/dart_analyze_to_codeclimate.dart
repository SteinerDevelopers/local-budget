// dart_analyze_to_codeclimate.dart — converts `dart analyze --format=json` output
// to GitLab Code Quality (CodeClimate) JSON format.
//
// Usage: dart run ci/dart_analyze_to_codeclimate.dart <input.json> <output.json> [--project-root <path>]
//
// CodeClimate format: [{check_name, description, categories, severity, fingerprint, location:{path,lines:{begin}}}]

import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln('Usage: dart run ci/dart_analyze_to_codeclimate.dart <input.json> <output.json> [--project-root <path>]');
    exit(1);
  }

  final inputFile = File(args[0]);
  final outputFile = File(args[1]);
  
  // Extract --project-root if present
  String? projectRoot;
  for (int i = 2; i < args.length - 1; i++) {
    if (args[i] == '--project-root') {
      projectRoot = args[i + 1];
      break;
    }
  }

  if (!inputFile.existsSync()) {
    stderr.writeln('Input file not found: ${args[0]}');
    exit(1);
  }

  final input = jsonDecode(inputFile.readAsStringSync()) as Map<String, dynamic>;
  final diagnostics = (input['diagnostics'] as List?) ?? [];

  final issues = <Map<String, dynamic>>[];

  for (final diag in diagnostics) {
    final severity = _mapSeverity(diag['severity'] as String? ?? 'INFO');
    final rule = diag['code'] as String? ?? 'unknown';
    final message = diag['message'] as String? ?? '';
    var file = diag['file'] as String? ?? '';
    final range = diag['range'] as Map<String, dynamic>?;
    final startLine = (range?['startLine'] as num?)?.toInt() ?? 1;

    // Skip diagnostics with no file association (project-level analyzer hints)
    if (file.isEmpty) continue;

    // Strip project root prefix to get relative path
    if (projectRoot != null && file.startsWith(projectRoot)) {
      file = file.substring(projectRoot.length);
      if (file.startsWith('/')) file = file.substring(1);
    }

    issues.add({
      'check_name': rule,
      'description': '$rule: $message',
      'categories': <String>['Style'],
      'severity': severity,
      'fingerprint': '${file.hashCode ^ rule.hashCode ^ startLine}',
      'location': {
        'path': file,
        'lines': {'begin': startLine},
      },
    });
  }

  outputFile.writeAsStringSync(jsonEncode(issues));
  stdout.writeln('Converted ${diagnostics.length} diagnostics to CodeClimate JSON → ${args[1]}');
}

String _mapSeverity(String dartSeverity) {
  switch (dartSeverity.toUpperCase()) {
    case 'ERROR':
      return 'major';
    case 'WARNING':
      return 'minor';
    case 'INFO':
    default:
      return 'info';
  }
}
