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

/// RFC 4180 CSV codec shared by export and import (E5 spec §2/§4).
///
/// Deliberately hand-rolled: the grammar is small, and a dependency would
/// have to be re-audited against every quirky bank dump anyway. Round-trip
/// guarantee: `decodeCsv(encodeCsv(rows)) == rows` for every row list that
/// contains no all-empty placeholder rows — a lone blank *line* decodes as
/// end-of-file, not as a row, which is what real statement dumps need (the
/// import wizard skips stray blank lines the same way).
///
/// That guarantee stops at the formula guard, deliberately: a **text** cell
/// whose first character is `= + - @`, TAB or CR is written with a leading
/// `'`, so it decodes back with that apostrophe in front (see [_formulaLead];
/// CWE-1236). An export that stays inert in Excel beats one that round-trips.
library;

/// Characters a spreadsheet *evaluates* at the start of a cell — a payee
/// texted `=HYPERLINK("http://evil","x")` by an imported statement executes
/// when the user opens their own year export (CWE-1236; the XLSX writer is
/// immune because it emits `inlineStr` cells, which is exactly why the CSV
/// path needs this). A leading `'` is the conventional neutraliser: inert in
/// every reader, honest to the eye.
const _formulaLead = {'=', '+', '-', '@', '\t', '\r'};

/// One field character (comma, quote, CR, LF) forces quoting.
///
/// [numeric] marks a cell that holds a number rather than text — the signed
/// amount column — and skips the formula guard, whose apostrophe would turn
/// `-12.34` into a string a spreadsheet no longer adds up.
String _esc(String field, {bool numeric = false}) {
  var f = field;
  if (!numeric && f.isNotEmpty && _formulaLead.contains(f[0])) f = "'$f";
  final needsQuotes =
      f.contains('"') ||
      f.contains(',') ||
      f.contains('\n') ||
      f.contains('\r');
  return needsQuotes ? '"${f.replaceAll('"', '""')}"' : f;
}

/// Serialize rows as RFC 4180 with CRLF endings.
///
/// [numericColumns] are the 0-based indexes whose cells are numbers, not
/// text; every other cell passes the formula guard above.
String encodeCsv(
  List<List<String>> rows, {
  Set<int> numericColumns = const {},
}) {
  final sb = StringBuffer();
  for (final row in rows) {
    for (var i = 0; i < row.length; i++) {
      if (i > 0) sb.write(',');
      sb.write(_esc(row[i], numeric: numericColumns.contains(i)));
    }
    sb.write('\r\n');
  }
  return sb.toString();
}

/// Pick the delimiter of a header/first line: `,` `;` or tab, whichever
/// occurs most outside quotes; `,` when it's a tie (bank default).
String sniffDelimiter(String firstLine) {
  var comma = 0;
  var semi = 0;
  var tab = 0;
  var inQuotes = false;
  for (var i = 0; i < firstLine.length; i++) {
    final c = firstLine[i];
    if (c == '"') {
      if (inQuotes && i + 1 < firstLine.length && firstLine[i + 1] == '"') {
        i++;
      } else {
        inQuotes = !inQuotes;
      }
      continue;
    }
    if (inQuotes) continue;
    switch (c) {
      case ',':
        comma++;
      case ';':
        semi++;
      case '\t':
        tab++;
    }
  }
  if (semi > comma && semi >= tab) return ';';
  if (tab > comma && tab > semi) return '\t';
  return ',';
}

/// Full parser: quoted fields, doubled quotes, embedded delimiters and
/// newlines, LF/CRLF/CR endings. A trailing terminator does not produce a
/// phantom row. Blank lines are dropped — import callers must not see them.
///
/// A `"` opens a quoted field **only at a field start**; inside an
/// already-started unquoted field it is literal content, the tolerant
/// convention. Flipping quote state there merged two columns and ate the
/// quote: `date,desc"1,2.50` decoded as two fields, and every later row of
/// the dump failed as an opaque unreadable line (review Y).
///
/// [problems], when supplied, collects what the parser could not honour —
/// today an unclosed quote at end of input, which otherwise returned a short
/// row with no diagnostic at all (review Y).
List<List<String>> decodeCsv(
  String text, {
  String delimiter = ',',
  List<String>? problems,
}) {
  final rows = <List<String>>[];
  var field = StringBuffer();
  var row = <String>[];
  var inQuotes = false;
  var rowHasContent = false;
  var fieldStarted = false;
  var openQuoteLine = 0;
  var line = 1;

  void endField() {
    row.add(field.toString());
    field = StringBuffer();
    fieldStarted = false;
  }

  void endRow() {
    endField();
    final blank = row.every((f) => f.isEmpty);
    if (!blank) rows.add(row);
    row = <String>[];
    rowHasContent = false;
  }

  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (inQuotes) {
      if (c == '"') {
        if (i + 1 < text.length && text[i + 1] == '"') {
          field.write('"');
          i++;
        } else {
          inQuotes = false;
        }
      } else {
        field.write(c);
      }
      continue;
    }
    switch (c) {
      case '"':
        if (fieldStarted) {
          field.write(c);
        } else {
          inQuotes = true;
          openQuoteLine = line;
        }
        rowHasContent = true;
        fieldStarted = true;
      case ';':
      case ',':
      case '\t':
        if (c == delimiter) {
          endField();
          rowHasContent = true;
        } else {
          field.write(c);
          rowHasContent = true;
          fieldStarted = true;
        }
      case '\r':
        if (i + 1 < text.length && text[i + 1] == '\n') i++;
        line++;
        if (rowHasContent || field.isNotEmpty || row.isNotEmpty) endRow();
      case '\n':
        line++;
        if (rowHasContent || field.isNotEmpty || row.isNotEmpty) endRow();
      default:
        field.write(c);
        rowHasContent = true;
        fieldStarted = true;
    }
  }
  if (inQuotes) {
    problems?.add('unclosed quote on line $openQuoteLine');
  }
  if (rowHasContent || field.isNotEmpty || row.isNotEmpty) endRow();
  return rows;
}
