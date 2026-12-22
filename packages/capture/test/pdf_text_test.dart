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

import 'dart:convert';
import 'dart:io' show ZLibCodec;
import 'dart:typed_data';

import 'package:capture/capture.dart';
import 'package:core/core.dart';
import 'package:test/test.dart';

/// Minimal generated PDF: content streams only (the reader locates streams
/// directly — a faithful shape of what receipt generators actually emit).
Uint8List pdfFixture(List<String> streams, {List<bool> flate = const []}) {
  final sb = StringBuffer('%PDF-1.4\n');
  for (var i = 0; i < streams.length; i++) {
    final isF = i < flate.length && flate[i];
    final body = isF
        ? ZLibCodec().encode(utf8.encode(streams[i]))
        : utf8.encode(streams[i]);
    sb.write('${i + 1} 0 obj\n'
        '<< ${isF ? '/Filter /FlateDecode ' : ''}/Length ${body.length} >>\n'
        'stream\n${String.fromCharCodes(body)}\nendstream\nendobj\n');
  }
  sb.write('%%EOF');
  return Uint8List.fromList(
    sb.toString().codeUnits.map((c) => c & 0xFF).toList(),
  );
}

/// One object whose stream body is [body] verbatim: an already-compressed
/// payload cannot go through [pdfFixture], which encodes its argument as text.
Uint8List _rawStreamPdf(Uint8List body) => Uint8List.fromList(
      '%PDF-1.4\n1 0 obj\n<< /Filter /FlateDecode '
              '/Length ${body.length} >>\n'
              'stream\n${String.fromCharCodes(body)}\nendstream\nendobj\n%%EOF'
          .codeUnits
          .map((c) => c & 0xFF)
          .toList(),
    );

String content(List<String> lines) {
  final ops = StringBuffer('BT /F1 12 Tf 72 720 Td');
  for (final l in lines) {
    ops.write(' (${l.replaceAll('(', r'\(').replaceAll(')', r'\)')}) Tj'
        ' 0 -14 Td');
  }
  ops.write(' ET');
  return ops.toString();
}

final receiptLines = [
  'GREEN GROCERS',
  '03/15/2026 14:22',
  'SUBTOTAL 9.78',
  'TOTAL 12.34',
];

class CountingRenderer implements TextRenderer {
  Uint8List? lastInput;
  int calls = 0;
  @override
  Future<Uint8List> renderPage1(Uint8List pdf) async {
    calls++;
    lastInput = pdf;
    return Uint8List.fromList([9, 9, 9]); // opaque "rendered page"
  }
}

class StubExtractor implements TextExtractor {
  StubExtractor(this.lines);
  final List<String> lines;
  @override
  Future<List<String>> extractText(Uint8List image) async => lines;
}

/// Implements only the original single-page API — what every existing
/// adapter looks like; the E11 extensions must delegate onto it.
class OnePageOnlyPdfText implements PdfText {
  @override
  List<String> readTextLayer(Uint8List pdf) => const ['A', '', 'B'];
}

void main() {
  const pdfText = SimplePdfText();
  final usd = Currency.resolve('USD');

  group('SimplePdfText', () {
    test('literal strings split into lines on Td', () {
      final lines = pdfText.readTextLayer(pdfFixture([content(receiptLines)]));
      expect(lines, receiptLines);
      expect(hasTextLayer(lines), isTrue);
    });

    test('FlateDecode streams are transparent', () {
      final lines = pdfText
          .readTextLayer(pdfFixture([content(receiptLines)], flate: [true]));
      expect(lines, receiptLines);
    });

    test('a Flate bomb is refused at the inflate budget', () {
      // Measured: ~30 KB of zlib expands to 31 MB, which killed the isolate
      // that asked for it. The reader stops at the ceiling and answers the
      // way it answers any unreadable stream — no text, never a throw — so
      // one attachment cannot cost more than the budget (review X2).
      final packed =
          Uint8List.fromList(ZLibCodec().encode(Uint8List(32 << 20)));
      expect(packed.length, lessThan(64 << 10)); // the fixture's whole point
      expect(pdfText.readTextLayer(_rawStreamPdf(packed)), isEmpty);
    });

    test('a file past the read ceiling is refused before it is scanned', () {
      // The scan is linear in file size and a statement is never this big;
      // "too large" gets the same answer as "no text layer" (review X2).
      expect(
        pdfText.readTextLayer(Uint8List(kPdfMaxFileBytes + 1)),
        isEmpty,
      );
    });

    test('balanced parentheses are content, not the end of a string', () {
      // PDF 3.2.3 leaves unescaped () inside a literal string. The token
      // scan stopped at the inner `)`, so this line came back as `SALE`:
      // label and amount both gone (review X4).
      expect(
        pdfText.readTextLayer(pdfFixture(['BT (TOTAL 1.50 (SALE)) Tj ET'])),
        ['TOTAL 1.50 (SALE)'],
      );
    });

    test('balanced parentheses inside a TJ kerning array too', () {
      expect(
        pdfText.readTextLayer(
          pdfFixture(['BT [(TOTAL 1.50 (SALE)) -20 ( 4.00)] TJ ET']),
        ),
        ['TOTAL 1.50 (SALE) 4.00'],
      );
    });

    test('an unterminated literal ends the stream without throwing', () {
      expect(
        pdfText.readTextLayer(pdfFixture(['BT (oops Tj ET'])),
        isEmpty,
      );
    });

    test('escapes: parentheses and octal latin-1', () {
      final lines = pdfText.readTextLayer(
        pdfFixture([
          content(['Total (incl) VAT', r'Caf\351']),
        ]),
      );
      expect(lines, ['Total (incl) VAT', 'Café']);
    });

    test('TJ kerning arrays concatenate; digit runs stay intact', () {
      const ops = 'BT [(TOTA) -20 (L) 5 ( ) -10 (1) 2 (2.50)] TJ T*'
          ' [(2) -1 (4.00)] TJ ET';
      final lines = pdfText.readTextLayer(pdfFixture([ops]));
      expect(lines, ['TOTAL 12.50', '24.00']);
    });

    test('hex strings decode', () {
      const ops =
          'BT <4752414E4420544F54414C2039392E3030> Tj ET'; // GRAND TOTAL 99.00
      final lines = pdfText.readTextLayer(pdfFixture([ops]));
      expect(lines, ['GRAND TOTAL 99.00']);
    });

    test('image-only stream yields no text', () {
      final bytes = pdfFixture(['\u00FF\u00D8\u00FF\u00DB junk no operators']);
      expect(pdfText.readTextLayer(bytes), isEmpty);
      expect(hasTextLayer(pdfText.readTextLayer(bytes)), isFalse);
    });

    test('font/CMap junk that mimics operators yields no text', () {
      // Field-probe regression (2026-11): a ToUnicode-CMap-shaped Flate
      // stream carries operator-shaped bytes; decoding it poured binary
      // residue into the router's input on a real statement PDF.
      const cmap = '10 dict begin begincmap <0003> <0020> endbfchar '
          '(CMAP-JUNK-marker) Tj \u0080\u00FF AdobeUCS endcmap';
      final bytes = pdfFixture(
        [cmap, content(receiptLines)],
        flate: [true, false],
      );
      final lines = pdfText.readTextLayer(bytes);
      expect(lines.where((l) => l.contains('CMAP-JUNK')), isEmpty);
      expect(lines, contains('GREEN GROCERS'));
    });

    test('page boundary: sentinel between streams; page 1 decides', () {
      final bytes = pdfFixture([
        content(['OK']), // tiny page 1
        content(receiptLines), // real text on page 2
      ]);
      final lines = pdfText.readTextLayer(bytes);
      expect(lines.first, 'OK');
      expect(lines, contains(''));
      expect(hasTextLayer(lines), isFalse); // page 1 alone ⇒ scanned
    });

    test('undecodable Flate stream is skipped, never throws', () {
      final bad = Uint8List.fromList(
        utf8.encode('1 0 obj\n<< /Filter /FlateDecode >>\nstream\n') +
            utf8.encode('not-deflate') +
            utf8.encode('\nendstream\nendobj'),
      );
      expect(pdfText.readTextLayer(bad), isEmpty);
    });
  });

  group('readTextLayerPages / renderPages (E11 §2)', () {
    test('two streams group into two pages; flat readTextLayer untouched', () {
      final bytes = pdfFixture([
        content(['PAGE ONE LINE', 'TOTAL 5.00']),
        content(receiptLines),
      ]);
      expect(pdfText.readTextLayerPages(bytes), [
        ['PAGE ONE LINE', 'TOTAL 5.00'],
        receiptLines,
      ]);
      // The original single-page API keeps its '' boundary sentinel.
      expect(pdfText.readTextLayer(bytes), contains(''));
    });

    test('single page: exactly one group, no empty edge pages', () {
      expect(
        pdfText.readTextLayerPages(pdfFixture([content(receiptLines)])),
        [receiptLines],
      );
    });

    test('Flate page counts as a page; silent streams vanish', () {
      final bytes = pdfFixture(
        [
          content(['P1']),
          '',
          content(['P2']),
        ],
        flate: [false, false, true],
      );
      expect(pdfText.readTextLayerPages(bytes), [
        ['P1'],
        ['P2'],
      ]);
    });

    test('extension delegates through any PdfText implementation', () {
      expect(OnePageOnlyPdfText().readTextLayerPages(Uint8List(0)), [
        ['A'],
        ['B'],
      ]);
    });

    test('renderPages defaults to page 1', () async {
      final renderer = CountingRenderer();
      final pages =
          await renderer.renderPages(pdfFixture([content(receiptLines)]));
      expect(pages, [
        Uint8List.fromList([9, 9, 9]),
      ]);
      expect(renderer.calls, 1);
    });

    test('kRenderedPageCap guards scanned-PDF page budgets', () {
      expect(kRenderedPageCap, 10);
    });
  });

  group('pipeline.fromPdf', () {
    test('text-layer PDF goes straight to Tier 2 — no render, no OCR',
        () async {
      final renderer = CountingRenderer();
      final pipe = CapturePipeline(
        currency: usd,
        extractor: StubExtractor(['BOGUS']),
        now: DateTime(2026, 11, 2),
      );
      final draft = await pipe.fromPdf(
        pdfFixture([content(receiptLines)]),
        renderer: renderer,
      );
      expect(renderer.calls, 0);
      expect(draft.merchant, 'GREEN GROCERS');
      expect(draft.date, DateTime(2026, 3, 15));
      expect(draft.total!.minorUnits, 1234);
    });

    test('scanned PDF renders page 1 and OCRs it', () async {
      final renderer = CountingRenderer();
      final pipe = CapturePipeline(
        currency: usd,
        extractor: StubExtractor(receiptLines),
        now: DateTime(2026, 11, 2),
      );
      final scanned = pdfFixture(
        ['\u00FF\u00D8 binary image data with no text operators whatsoever'],
      );
      final draft = await pipe.fromPdf(scanned, renderer: renderer);
      expect(renderer.calls, 1);
      expect(draft.merchant, 'GREEN GROCERS');
      expect(draft.total!.minorUnits, 1234);
    });

    test('scanned + no renderer: partial text layer still helps', () async {
      final pipe = CapturePipeline(currency: usd, now: DateTime(2026, 11, 2));
      final draft = await pipe.fromPdf(
        pdfFixture([
          content(['TOTAL 9.99']),
        ]),
      ); // < 20 chars
      expect(draft.total!.minorUnits, 999);
    });
  });
}
