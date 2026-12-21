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

import 'dart:io' show BytesBuilder, ZLibCodec;
import 'dart:typed_data';

import 'package:capture/capture.dart' show TextExtractor;

import 'package:capture/src/interfaces.dart' show TextExtractor;

/// Tier-1 alternative for PDFs with a real text layer (e2-capture.md §3,
/// feasibility §2.5). Adapters in the app may delegate to richer extractors;
/// the pure-Dart implementation below covers ordinary generated e-receipts.
abstract interface class PdfText {
  /// Text lines in file order. An empty line is inserted between content
  /// streams so callers can approximate "page 1" (streams ≈ pages in the
  /// generated PDFs receipts actually are — decision 5 imports one document).
  List<String> readTextLayer(Uint8List pdf);
}

/// A scanned PDF becomes an image the Tier-1 [TextExtractor] can read
/// (rendered by pdfium in the app adapter, C5).
abstract interface class TextRenderer {
  /// Page 1 of [pdf] as PNG bytes.
  Future<Uint8List> renderPage1(Uint8List pdf);
}

/// Below this many characters on page 1 the document is treated as scanned
/// (e2-capture.md §3; pinned by test — the review copy depends on it).
const int kTextLayerMinChars = 20;

/// Max pages rendered + OCR'd from one scanned PDF (e11 §2): a 40-page PDF
/// must not hang the phone; the wizard discloses "first N pages" truncation.
const int kRenderedPageCap = 10;

/// Largest PDF [SimplePdfText] will look at at all (review X2). The reader
/// takes a latin-1 view of every byte (`String.fromCharCodes`) and regexes
/// it, so its working set is a multiple of the file before one stream is
/// decoded; above this the answer is the one it already gives for garbage —
/// no text layer, never a throw — and the document falls through to render
/// or to the manual sheet. No bill or statement this app ingests is near it.
const int kPdfMaxFileBytes = 20 << 20;

/// Largest total of *inflated* bytes one document may produce (review X2).
/// `ZLibCodec` returns whatever a stream expands to: measured here, a 30 KB
/// Flate stream became 31 MB of text and killed the isolate that asked for
/// it. Content streams of real receipts are a few kilobytes, so 5 MB is
/// three orders of magnitude of headroom while staying far inside a phone's
/// memory; a stream past the budget is skipped exactly like an undecodable
/// one.
const int kPdfInflateBudgetBytes = 5 << 20;

/// Per-page view of a PDF text layer (e11 §2). The default groups
/// [PdfText.readTextLayer]'s flat output at its stream-boundary markers —
/// `SimplePdfText` already walks every content stream, so this is a real
/// multi-page walk, and adapters inherit it with zero churn (Dart's
/// `implements` ignores bodies declared on interface members, hence the
/// extension).
extension PdfTextPages on PdfText {
  /// Lines grouped per page, page order; pages that yielded nothing vanish.
  List<List<String>> readTextLayerPages(Uint8List pdf) {
    final pages = <List<String>>[];
    var cur = <String>[];
    for (final l in readTextLayer(pdf)) {
      if (l.isEmpty) {
        if (cur.isNotEmpty) pages.add(cur);
        cur = <String>[];
      } else {
        cur.add(l);
      }
    }
    if (cur.isNotEmpty) pages.add(cur);
    return pages;
  }
}

/// Multi-page rendering (e11 §2). Default renders page 1 only; an adapter
/// that truly renders several pages declares `renderPages` on its *concrete*
/// class and is called through that type — extension members never dispatch
/// virtually through the interface. Implementations must honor
/// [kRenderedPageCap].
extension TextRendererPages on TextRenderer {
  /// Pages of [pdf] as PNG bytes, page order.
  Future<List<Uint8List>> renderPages(Uint8List pdf) async => [
        await renderPage1(pdf),
      ];
}

/// True when the first page's text layer is rich enough to trust Tier 2.
bool hasTextLayer(List<String> lines) {
  var chars = 0;
  for (final l in lines) {
    if (l.isEmpty) break; // stream boundary = page boundary
    chars += l.trim().length;
  }
  return chars >= kTextLayerMinChars;
}

/// Minimal, dependency-free text-layer reader for the receipts this app
/// ingests: uncompressed *or* Flate-compressed content streams, literal and
/// hex strings, the seven text-showing/positioning operators.
///
/// Deliberate limits (all fail *safe* — no output ⇒ looks scanned ⇒ OCR):
/// CID/Identity-H encoded fonts (custom glyph maps) produce nothing, Type
/// 3/fonts without ToUnicode likewise, and only WinAnsi-ish byte values are
/// interpreted (ASCII is exact; high bytes pass through as latin-1).
class SimplePdfText implements PdfText {
  const SimplePdfText();

  static final RegExp _streamRe =
      RegExp(r'stream\r?\n([\s\S]*?)\r?\nendstream', multiLine: true);

  @override
  List<String> readTextLayer(Uint8List pdf) {
    // Above the ceiling the file is refused whole — the answer the reader
    // already gives for garbage, and cheaper than computing it (review X2).
    if (pdf.length > kPdfMaxFileBytes) return const [];
    final raw = String.fromCharCodes(pdf); // latin-1 byte view
    final out = <String>[];
    var lastEnd = 0;
    var first = true;
    var budget = kPdfInflateBudgetBytes;
    for (final m in _streamRe.allMatches(raw)) {
      final dict = raw.substring(lastEnd, m.start);
      lastEnd = m.end;
      final flate = dict.contains('/FlateDecode');
      final body = m.group(1)!;
      final String text;
      if (flate) {
        if (budget <= 0) continue; // this document already spent its ceiling
        final inflated = _inflate(body, budget);
        if (inflated == null) continue; // junk *or* oversized: no text here
        budget -= inflated.length;
        text = String.fromCharCodes(inflated);
      } else {
        text = body;
      }
      // Font programs, ToUnicode CMaps and metadata payloads ride the
      // same `stream…endstream` envelope as page content and can contain
      // bytes shaped like text operators; decoding them turns the CMap
      // itself into "text" (field probe on a real statement PDF, 2026-11).
      if (_looksLikeContent(text)) {
        out.addAll(_contentText(text, firstStream: first));
      }
      first = false;
    }
    return out;
  }

  /// A decompressed stream is page content only if it opens text blocks and
  /// shows/positions text; junk streams rarely carry both markers, and one
  /// that slips through still lacks any date+amount shape downstream.
  static bool _looksLikeContent(String s) =>
      s.contains('BT') &&
      RegExp(r'\bTj\b|\bTJ\b|\bTd\b|\bTD\b|\bT\*\b').hasMatch(s);

  /// Inflate under a hard ceiling. `ZLibCodec().decode` returns whatever a
  /// stream expands to — measured, 30 KB became 31 MB and killed the isolate
  /// that asked (review X2) — so the decoder runs chunked into a sink that
  /// refuses to hold more than [budget] bytes and the refusal unwinds the
  /// inflate instead of finishing it. Null means "no text from this stream":
  /// not zlib, truncated, or oversized, all the same answer to the caller.
  static Uint8List? _inflate(String body, int budget) {
    final sink = _BudgetSink(budget);
    try {
      final input = ZLibCodec().decoder.startChunkedConversion(sink);
      final bytes = _bytesOf(body);
      // Sliced, so a stream that outgrows the budget stops at the budget
      // rather than at the end of its inflate.
      const slice = 1 << 16;
      for (var at = 0; at < bytes.length; at += slice) {
        final to = at + slice < bytes.length ? at + slice : bytes.length;
        input.add(bytes.sublist(at, to));
      }
      input.close();
    } on Object {
      return null;
    }
    return sink.bytes();
  }

  static Uint8List _bytesOf(String s) =>
      Uint8List.fromList(s.codeUnits.map((c) => c & 0xFF).toList());

  /// One content stream → lines. New output line on any positioning operator
  /// (`Td TD T* Tm BT`) or the quote operators; strings concatenate with a
  /// boundary rule that never splits digit runs (kerned text).
  ///
  /// A literal string is matched by its *opener* and walked by
  /// [_literalEnd] rather than by a regex body: balanced unescaped
  /// parentheses are literal text (PDF 3.2.3), so `(TOTAL 1.50 (SALE))` is
  /// one string — the regex stopped at the inner `)` and read the line as
  /// `SALE`, losing both the amount and the label (review X4).
  static List<String> _contentText(String s, {required bool firstStream}) {
    final lines = <String>[];
    final cur = StringBuffer();
    final tok = RegExp(
      r'\(' // literal string — body walked below
      r'|\[[^\[\]]*\]' // TJ array
      r'|<[0-9A-Fa-f\s]*>' // hex string
      r'|BT|ET|Td|TD|Tm|T\*|Tj|TJ' // block/position/show operators
      '''|['"]''', // quote show-and-next-line operators
    );
    const flushers = {'Td', 'TD', 'Tm', 'T*', 'BT', 'ET', "'", '"'};
    void flush() {
      if (cur.isNotEmpty) {
        lines.add(cur.toString());
        cur.clear();
      }
    }

    var at = 0;
    while (at < s.length) {
      final m = _next(tok, s, at);
      if (m == null) break;
      at = m.end;
      final t = m.group(0)!;
      final c0 = t.codeUnitAt(0);
      if (c0 == 0x28) {
        final end = _literalEnd(s, m.start);
        if (end == null) break; // never closes: stop reading this stream
        _append(cur, _decodeLiteral(s.substring(m.start, end)));
        at = end;
      } else if (c0 == 0x5B) {
        for (final sub in _stringTokens(t)) {
          _append(
            cur,
            sub.codeUnitAt(0) == 0x28 ? _decodeLiteral(sub) : _decodeHex(sub),
          );
        }
      } else if (c0 == 0x3C) {
        _append(cur, _decodeHex(t)); // <
      } else if (flushers.contains(t)) {
        flush();
      } // else: Tj/TJ show in place — nothing to do
    }
    flush();
    if (!firstStream && lines.isNotEmpty) lines.insert(0, '');
    return lines;
  }

  /// Literal and hex strings inside a `[…]` TJ array, in document order;
  /// kerning numbers are not strings. Nesting-aware like the top-level
  /// walk, for the `[(Total (net)) -260 (12.34)]` a real generator emits.
  static List<String> _stringTokens(String arr) {
    final out = <String>[];
    final open = RegExp('[(<]');
    var at = 0;
    while (at < arr.length) {
      final m = _next(open, arr, at);
      if (m == null) break;
      at = m.end;
      if (m.group(0) == '(') {
        final end = _literalEnd(arr, m.start);
        if (end == null) break;
        out.add(arr.substring(m.start, end));
        at = end;
      } else {
        final end = arr.indexOf('>', m.start);
        if (end < 0) break;
        out.add(arr.substring(m.start, end + 1));
        at = end + 1;
      }
    }
    return out;
  }

  /// Next token at or after [at]. `RegExp.firstMatch` takes no start
  /// position, so the walk restarts its own match iterable from where the
  /// literal scanner left off.
  static Match? _next(RegExp tok, String s, int at) {
    for (final m in tok.allMatches(s, at)) {
      return m;
    }
    return null;
  }

  /// Index just past the `)` closing the literal that opens at [open], or
  /// null when it never closes. No regex carries balanced nesting (3.2.3);
  /// a `\` consumes the character after it, which is never a delimiter —
  /// octal `\ddd` ends on a digit, and skipping one unit there cannot
  /// mis-count a parenthesis.
  static int? _literalEnd(String s, int open) {
    var depth = 0;
    for (var i = open; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x5C) {
        i++;
      } else if (c == 0x28) {
        depth++;
      } else if (c == 0x29 && --depth == 0) {
        return i + 1;
      }
    }
    return null;
  }

  /// Concatenation with the letter↔digit separator guard: kerned text split
  /// across strings rejoins ("TO"+"TAL"), digit runs never get a hole
  /// ("1"+"2.34"), but "TOTAL"+"12.34" still reads as two words.
  static void _append(StringBuffer buf, String add) {
    if (add.isEmpty) return;
    if (buf.isEmpty) {
      buf.write(add);
      return;
    }
    final a = buf.toString().codeUnitAt(buf.length - 1);
    final b = add.codeUnitAt(0);
    final aLetter = (a >= 0x41 && a <= 0x5A) || (a >= 0x61 && a <= 0x7A);
    final aDigit = a >= 0x30 && a <= 0x39;
    final bLetter = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A);
    final bDigit = b >= 0x30 && b <= 0x39;
    if ((aLetter && bDigit) || (aDigit && bLetter)) buf.write(' ');
    buf.write(add);
  }

  static String _decodeLiteral(String t) {
    final body = t.substring(1, t.length - 1);
    final out = StringBuffer();
    var i = 0;
    while (i < body.length) {
      final c = body[i];
      if (c == r'\' && i + 1 < body.length) {
        final n = body[i + 1];
        switch (n) {
          case 'n':
            out.write('\n');
            i += 2;
          case 'r':
            out.write('\r');
            i += 2;
          case 't':
            out.write('\t');
            i += 2;
          case 'b':
          case 'f':
            i += 2;
          case r'\':
          case '(':
          case ')':
            out.write(n);
            i += 2;
          default:
            // octal \ddd (up to 3 digits, max \377)
            final m = RegExp(r'\\(\d{1,3})').matchAsPrefix(body, i);
            final oct = m == null ? null : int.tryParse(m.group(1)!, radix: 8);
            if (m != null && oct != null) {
              out.writeCharCode(oct & 0xFF);
              i += m.group(0)!.length;
            } else {
              out.write(n);
              i += 2;
            }
        }
      } else {
        out.write(c);
        i++;
      }
    }
    return out.toString();
  }

  static String _decodeHex(String t) {
    final hex = t.substring(1, t.length - 1).replaceAll(RegExp(r'\s'), '');
    final out = StringBuffer();
    for (var i = 0; i + 1 < hex.length; i += 2) {
      // A `[…]` array hands this tokens it found by scanning, not by a hex
      // regex, and a malformed one must read as no text — not as a throw the
      // capture pipeline never expects (the X2 rule: garbage is an answer).
      final byte = int.tryParse(hex.substring(i, i + 2), radix: 16);
      if (byte == null) break;
      out.writeCharCode(byte);
    }
    return out.toString();
  }
}

/// Inflate collector that refuses to hold more than its byte budget: the
/// throw is how the chunked decoder learns to stop early, both for memory
/// and for the CPU of a bomb that would inflate forever (review X2). It is
/// control flow, caught by [_inflate]; nothing escapes to the caller.
final class _BudgetSink implements Sink<List<int>> {
  _BudgetSink(this._budget);

  final int _budget;
  final _out = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (_out.length + data.length > _budget) throw _OverInflateBudget();
    _out.add(data);
  }

  @override
  void close() {}

  Uint8List bytes() => _out.toBytes();
}

final class _OverInflateBudget extends Error {}
