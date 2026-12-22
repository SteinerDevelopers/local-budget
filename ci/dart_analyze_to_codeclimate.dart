// dart_analyze_to_codeclimate.dart — converts `dart analyze --format=json` output
// to GitLab Code Quality (CodeClimate) JSON format.
//
// Usage: dart run ci/dart_analyze_to_codeclimate.dart <input.json> <output.json> [--project-root <path>]
//
// Handles two dart analyze JSON formats:
//   Dart 3.12+: {code, severity, type, location:{file, range:{start:{line}}}, problemMessage}
//   Dart 3.13:  {code, severity, message, file, range:{startLine}}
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

    // Handle both message formats: top-level 'message' (3.13) and 'problemMessage' (3.12)
    final message = (diag['message'] as String?) ?? (diag['problemMessage'] as String?) ?? '';

    // Handle both file locations: top-level 'file' (3.13) and nested 'location.file' (3.12)
    var file = (diag['file'] as String?) ?? '';
    if (file.isEmpty) {
      final loc = diag['location'] as Map<String, dynamic>?;
      file = (loc?['file'] as String?) ?? '';
    }

    // Handle both range formats: 'range.startLine' (3.13) and 'location.range.start.line' (3.12)
    int startLine = 1;
    final range = diag['range'] as Map<String, dynamic>?;
    if (range != null) {
      startLine = (range['startLine'] as num?)?.toInt() ?? 1;
    } else {
      final loc = diag['location'] as Map<String, dynamic>?;
      final locRange = loc?['range'] as Map<String, dynamic>?;
      final start = locRange?['start'] as Map<String, dynamic>?;
      startLine = (start?['line'] as num?)?.toInt() ?? 1;
    }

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
  stdout.writeln('Converted ${issues.length} of ${diagnostics.length} diagnostics to CodeClimate JSON → ${args[1]}');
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