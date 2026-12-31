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

import 'package:core/core.dart' show BillDraft;
import 'package:core/src/bill_heuristics.dart' show BillDraft;
import 'package:core/src/civil.dart';
import 'package:core/src/clock.dart';
import 'package:core/src/currency.dart';
import 'package:core/src/money.dart';
import 'package:core/src/payee_sanity.dart';
import 'package:core/src/receipt.dart';

/// Paper kind driving the totals vocabulary (e2-capture.md §3 v1.1).
enum DocType { receipt, cardStatement, utilityBill }

/// Tier-2 extraction: deterministic heuristics over raw OCR lines.
///
/// Pipeline (feasibility §2): tier 1 = ML Kit OCR text, tier 2 = *this*,
/// tier 3 = optional on-device LLM. Heuristics must never be clever enough to
/// be wrong silently — anything uncertain is emitted at low confidence for
/// the review sheet instead of guessed.
class ReceiptHeuristics {
  ReceiptHeuristics({required this.currency, DateTime? now})
      : now = now ?? AppClock.now();

  final Currency currency;
  final DateTime now;

  /// Lines containing any of these are *never* the grand total. Note `DUE`
  /// is deliberately absent — `TOTAL DUE` is the strongest positive anchor.
  static final RegExp _totalBlacklist = RegExp(
    r'SUB[\s\-]?TOTAL|TOTAL[\s\-]?(TAX|VAT|DISCOUNT|SAVINGS|ITEMS|COUNT|'
    r'CARD|CASH|CHANGE|TENDERED|AUTH|APPROVED|BALANCE)|GRATUITY|TIP[\s\-]?LINE'
    r'|AMOUNT[\s\-]?(TENDERED|PAID|CHANGE|CREDIT|CASH)',
    caseSensitive: false,
  );

  /// Grand-total anchors with their confidence, most specific first — the
  /// first anchor matching a line wins, so `NET TOTAL` must precede the bare
  /// `TOTAL` that is a substring of it (e2-capture.md §3 priority). `TOTAL
  /// DUE`/`AMOUNT DUE` (utility bills) and the `*TOTAL` compounds rank above
  /// bare `TOTAL`; bare `AMOUNT` is a last resort at low confidence.
  static final List<({RegExp re, FieldConfidence confidence})> _totalAnchors = [
    (
      re: RegExp(r'\bGRAND\s+TOTAL\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bTOTAL\s+DUE\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bAMOUNT\s+DUE\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bNET\s+TOTAL\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bBALANCE\s+DUE\b', caseSensitive: false),
      confidence: FieldConfidence.medium
    ),
    (
      re: RegExp(r'\bTOTAL\b', caseSensitive: false),
      confidence: FieldConfidence.medium
    ),
    (
      re: RegExp(r'\bAMOUNT\b', caseSensitive: false),
      confidence: FieldConfidence.low
    ),
  ];

  /// One money token, matched **maximally**. Two alternatives, in order:
  ///
  /// * a *grouped* number — 1-3 leading digits then one or more separator
  ///   triples (`1,234.56`, `1.234,56`, `1 234,56`);
  /// * a *plain* number — any digit run with an optional decimal tail
  ///   (`1234.56`, `1500`, `42,50`).
  ///
  /// The plain alternative exists because the previous single pattern could
  /// only begin a number with 1-3 digits, so an ungrouped four-digit total
  /// `1234.56` matched as `123` and then, from the next scan position, as
  /// `4.56` — and because a money-looking tail outranks a bare head, the
  /// engine reported $4.56 for a $1,234.56 total (review 2026-12-12, finding
  /// A). `Money.tryParse` decides what the separators *mean*; this pattern's
  /// only job is to capture the whole token rather than a slice of it.
  static final RegExp _amountRe = RegExp(
    r'(?<amount>[-−(]?\s*(?:[$€£¥₹]|US\$|CA\$|AU\$|NZ\$|EUR|USD|GBP)?\s*'
    r'(?:\d{1,3}(?:[.,\s\u00A0]\d{3})+(?:[.,]\d{1,2})?|\d+(?:[.,]\d{1,2})?)'
    r'\s*[-−)]?)',
  );

  /// Longest bare integer still read as a price. An unformatted digit run
  /// past this is an identifier — EAN/UPC barcodes are 12-13, phone and
  /// account numbers cluster here too — and printing one is never an amount.
  /// Seven keeps the largest plausible 0-decimal price (¥1,500,000) readable.
  /// Grouped and symbol-bearing numbers are exempt: they carry their own proof
  /// of being money.
  static const int _maxBareDigits = 7;

  static final RegExp _digitsRe = RegExp(r'\d+');

  /// Document kind the totals vocabulary should follow (e2-capture.md §3 v1.1).
  /// Classification never *requires* a type: everything defaults to the
  /// retail `receipt` anchor list — the safest guess for an unknown paper.
  DocType classify(List<String> lines) => DocType.values.firstWhere(
        (t) => t != DocType.receipt && _signatureCount(t, lines) >= 2,
        orElse: () => DocType.receipt,
      );

  /// Distinct signature patterns of [type] present anywhere in [lines].
  int _signatureCount(DocType type, List<String> lines) {
    final pats = switch (type) {
      DocType.receipt => const <RegExp>[],
      DocType.cardStatement => _cardSignatures,
      DocType.utilityBill => _utilitySignatures,
    };
    final text = lines.join('\n').toUpperCase();
    return pats.where((p) => p.hasMatch(text)).length;
  }

  static final List<RegExp> _cardSignatures = [
    RegExp('STATEMENT BALANCE'),
    RegExp('(NEW|PREVIOUS|OPENING|PRESENT|CURRENT) BALANCE'),
    RegExp(r'MINIMUM (PAYMENT|PYMT|DUE)|MIN(?!U)\.? ?(PAYMENT|PYMT)'),
    RegExp('CREDIT LIMIT'),
    RegExp('FINANCE CHARGE'),
    RegExp('PAYMENT CREDIT'),
    RegExp('ANNUAL FEE'),
    RegExp(r'\bAPR\b|ANNUAL PERCENTAGE RATE'),
    RegExp('CASH ADVANCE'),
    RegExp('ACCOUNT SUMMARY'),
  ];

  static final List<RegExp> _utilitySignatures = [
    RegExp('SERVICE PERIOD|BILLING PERIOD|BILLING DATES'),
    RegExp('METER READ'),
    RegExp(r'KILOWATT|\bKWH\b|THERMS?|CU FT|GALLONS'),
    RegExp('DUE BY|PAY BY|DUE DATE'),
    // Account number *plus* the word BILL somewhere — utilities print both;
    // a lone "account number" line is too generic to count (spec §3 v1.1).
    RegExp(r'ACCOUNT\s*(NUMBER|NO\.?|#)'),
    RegExp(r'\bBILL\b'),
    // Provider statements from medical practices (Lance's radiology stub,
    // 2026-11-05) print no meter and no service period, and photo OCR
    // variance sheds the `PAY BY`/phone rows often enough that the bill
    // signature must not hinge on them: the service-statement heading and
    // the payment stub survive on every scan of the paper.
    RegExp(
      'STATEMENT OF SERVICE|MEDICAL STATEMENT|PATIENT (?:ACCOUNT|NAME|ID)',
    ),
    RegExp('MAKE CHECK PAYABLE|REMIT(?:TANCE)? TO'),
  ];

  /// Anchors per document type — classification only *replaces* the list;
  /// scanning stays bottom-up (e2-capture.md §3 v1.1). On the receipt route
  /// `STATEMENT/NEW/CURRENT BALANCE` is what a scanned statement "costs";
  /// the minimum-payment line is never the receipt total there. The BILL
  /// route inverts this deliberately: [BillDraft] pre-fills the minimum
  /// payment due — the check a cardholder actually writes (tester bounce,
  /// 2026-11-05).
  static List<({RegExp re, FieldConfidence confidence})> _anchorsFor(
    DocType type,
  ) =>
      switch (type) {
        DocType.receipt => _totalAnchors,
        DocType.cardStatement => _cardAnchors,
        DocType.utilityBill => _utilityAnchors,
      };

  static final List<({RegExp re, FieldConfidence confidence})> _cardAnchors = [
    (
      re: RegExp(r'\bSTATEMENT BALANCE\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\b(NEW|CURRENT|PRESENT) BALANCE\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bBALANCE DUE\b', caseSensitive: false),
      confidence: FieldConfidence.medium
    ),
    (
      re: RegExp(r'\bTOTAL\s+(AMOUNT\s+)?DUE\b', caseSensitive: false),
      confidence: FieldConfidence.low
    ), // on statements this is usually the minimum
    (
      re: RegExp(r'\bTOTAL\b', caseSensitive: false),
      confidence: FieldConfidence.low
    ),
  ];

  static final List<({RegExp re, FieldConfidence confidence})> _utilityAnchors =
      [
    (
      re: RegExp(r'\bTOTAL\s+AMOUNT\s+DUE\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bAMOUNT\s+DUE\b|\bDUE\s+AMOUNT\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bTOTAL\s+DUE\b', caseSensitive: false),
      confidence: FieldConfidence.high
    ),
    (
      re: RegExp(r'\bBALANCE\s+DUE\b', caseSensitive: false),
      confidence: FieldConfidence.medium
    ),
    (
      re: RegExp(r'\bTOTAL\b', caseSensitive: false),
      confidence: FieldConfidence.medium
    ),
    (
      re: RegExp(r'\bAMOUNT\b', caseSensitive: false),
      confidence: FieldConfidence.low
    ),
  ];

  static RegExp _blacklistFor(DocType type) => switch (type) {
        DocType.receipt => _totalBlacklist,
        DocType.cardStatement => RegExp(
            '${_totalBlacklist.pattern}|$_cardBlacklistSrc',
            caseSensitive: false,
          ),
        DocType.utilityBill => RegExp(
            '${_totalBlacklist.pattern}|$_utilityBlacklistSrc',
            caseSensitive: false,
          ),
      };

  /// The payment you must NOT mistake for the bill: minimums, past payments,
  /// credit lines, limits and finance charges (spec §3 v1.1).
  static const String _cardBlacklistSrc =
      r'MINIMUM (PAYMENT|PYMT|DUE)|MIN(?!U)\.? ?(PAYMENT|PYMT)'
      '|LAST PAYMENT|PARTIAL PAYMENT|CREDIT PAYMENT|PAYMENT RECEIVED'
      '|PREVIOUS BALANCE|OPENING BALANCE|NEW CHARGES|CREDIT LIMIT'
      '|AVAILABLE CREDIT|FINANCE CHARGE|CASH ADVANCE|ANNUAL FEE';

  /// Components of a utility bill that are not the check you write.
  static const String _utilityBlacklistSrc =
      'PREVIOUS BALANCE|AMOUNT PAID|PAYMENT RECEIVED|PAST DUE'
      '|AMOUNT ENCLOSED|BALANCE FORWARD';

  /// Merchant heuristic: first line with letters, short, not address-like,
  /// not a pure number/date. `high` when the very first line is already
  /// plausible (the usual printed-receipt layout), `medium` when the guess
  /// had to skip noise to find it (e2-capture.md §3).
  ({String name, FieldConfidence confidence})? guessMerchant(
    List<String> lines,
  ) {
    var index = 0;
    for (final raw in lines.take(6)) {
      final line = raw.trim();
      index++;
      if (!_isPlausibleMerchantLine(line)) continue;

      final result = _evaluateMerchantCandidate(line, lines, index);
      if (result != null) return result;
    }
    return null;
  }

  /// Check if a line passes basic merchant heuristics (length, letters, not pure number).
  bool _isPlausibleMerchantLine(String line) {
    if (line.length < 2 || line.length > 40) return false;
    final letters = line.replaceAll(RegExp('[^A-Za-zÀ-ÿ]'), '').length;
    return letters >= 2; // pure numbers/dates/punctuation fail
  }

  /// Evaluate a candidate merchant line, returning the result or null to continue.
  ({String name, FieldConfidence confidence})? _evaluateMerchantCandidate(
    String line,
    List<String> lines,
    int index,
  ) {
    // Digit-leading lines: E13 §4 — survivors enter at medium; only a doubled
    // first-line mark earns high.
    if (RegExp(r'^\d').hasMatch(line)) {
      if (!PayeeSanity.digitLeadingMerchant(line, lines)) return null;
      final twice = _isLineTwicePrinted(line, lines);
      return (
        name: line,
        confidence:
            index == 1 && twice ? FieldConfidence.high : FieldConfidence.medium,
      );
    }

    // Skip address/legal tails, URLs, labelled fields, samples, totals, junk.
    if (_isAddressOrLegalTail(line)) return null;
    if (_isUrlOrBrowserChrome(line)) return null;
    if (_isLabelledFieldLine(line)) return null;
    if (_isSampleWatermark(line)) return null;
    if (PayeeSanity.totalishWithDigits(line)) return null;

    // Junk names: E13 §3 — twice-printed junk may be the biller at medium.
    if (PayeeSanity.junkName(line)) {
      final twice = _isLineTwicePrinted(line, lines);
      if (twice) return (name: line, confidence: FieldConfidence.medium);
      return null;
    }

    // Clean candidate: high if first line, medium otherwise.
    return (
      name: line,
      confidence: index == 1 ? FieldConfidence.high : FieldConfidence.medium,
    );
  }

  /// Check if a line appears twice in the lines list (case-insensitive).
  bool _isLineTwicePrinted(String line, List<String> lines) {
    final up = line.trim().toUpperCase();
    return lines.where((l) => l.trim().toUpperCase() == up).length >= 2;
  }

  /// Address or legal tail: street abbreviations + digits.
  bool _isAddressOrLegalTail(String line) {
    return RegExp(
          r'\b(ST|STREET|RD|ROAD|AVE|AVENUE|BLVD|SUITE|STE|INC|LLC|LTD|BOX)\b',
          caseSensitive: false,
        ).hasMatch(line) &&
        RegExp(r'\d').hasMatch(line);
  }

  /// URL or browser chrome — a photo of a webpage leads with the address bar.
  bool _isUrlOrBrowserChrome(String line) {
    return RegExp(
      r'https?://|www\.|\.(?:COM|NET|ORG|INFO)\b',
      caseSensitive: false,
    ).hasMatch(line);
  }

  /// Labelled field lines of a template statement (THANK, VISIT, RECEIPT, etc).
  bool _isLabelledFieldLine(String line) {
    return RegExp(
      r'^(THANK|THANKS|VISIT|SCAN|RECEIPT|INVOICE|TEL|PHONE|VAT\s+ID|TAX\s+ID'
      r'|BILLING|CUSTOMER\s+SERVICE|ACCOUNT\s+NUMBER|MEMBER\s+SINCE'
      // Device trace 2026-11-05 (SL219A, CFPB raster): labelled field
      // lines of a template statement led the page and minted a junk
      // payee — labelled data is never a merchant name.
      '|NAME|ADDRESS|ACCOUNT|DATE|PAYMENT)',
      caseSensitive: false,
    ).hasMatch(line);
  }

  /// Template/sample watermark text (SAMPLE, SPECIMEN, HANDOUT).
  bool _isSampleWatermark(String line) {
    return RegExp(r'\b(SAMPLE|SPECIMEN|HANDOUT)\b', caseSensitive: false)
        .hasMatch(line);
  }

  /// Extract the grand total. Scans bottom-up because the grand total sits
  /// near the bottom of nearly every real receipt; the first anchor hit from
  /// the bottom wins, blacklist excluded. An explicit currency code/symbol on
  /// the anchor line overrides the device base currency (e2-capture.md §3:
  /// currency comes from the anchor line, falling back to base).
  ///
  /// v1.1 (device feedback, 2026-11-03): the anchor list follows the
  /// [classify]d document type; an amount left of the anchor on the same line
  /// counts; an amount-free anchor line looks *down* up to two non-empty
  /// non-blacklisted lines (OCR column split); decimals beat bare integers
  /// (`TOTAL 4 ITEMS 42.50` is 42.50, not 4); amounts re-joined across lines
  /// must carry a symbol or decimal and inherit confidence minus one level.
  ///
  /// v1.2 (device feedback, 2026-11-04): refund/return slips print the total
  /// accounting-negative — `TOTAL AMOUNT:  (215.60)`. A money-looking
  /// negative resolves to its magnitude demoted one level (amber "check
  /// amount"; the user confirms Expense vs Income); column-header anchors
  /// never look down into the item table.
  ({Money amount, FieldConfidence confidence, bool negative})? guessTotal(
    List<String> lines,
  ) {
    final type = classify(lines);
    final anchors = _anchorsFor(type);
    final blacklist = _blacklistFor(type);
    for (var i = lines.length - 1; i >= 0; i--) {
      final line = lines[i].trim();
      if (line.isEmpty) continue;
      if (blacklist.hasMatch(line)) continue;
      for (final anchor in anchors) {
        final match = anchor.re.firstMatch(line);
        if (match == null) continue;
        var source = line;
        var merged = false;
        // 1. Amount to the right of the anchor (the classic shape).
        var parsed =
            _bestAmount(line.substring(match.end), requireExact: false);
        // 2. …or to its left on the same line (`42.50 TOTAL` POS layouts).
        //    Must look like money (symbol or decimal) — digits glued to the
        //    label (`TOTAL2`) are OCR noise, not a left-aligned amount.
        parsed ??=
            _bestAmount(line.substring(0, match.start), requireExact: true);
        // A column header (`ITEM QTY PRICE TOTAL`) is an anchor word with no
        // amount of its own; looking down from it would grab the first item
        // price (device photo, 2026-11-04). Not an anchor — keep scanning.
        if (parsed == null && _columnHeaderRe.hasMatch(line)) continue;
        // 3. …or on one of the next two lines (anchor and right-aligned
        //    amount OCR'd as separate blocks; e2-capture.md §3 v1.1).
        if (parsed == null) {
          var seen = 0;
          for (var j = i + 1; j < lines.length && seen < 2; j++) {
            final next = lines[j].trim();
            if (next.isEmpty) continue;
            seen++;
            if (blacklist.hasMatch(next)) continue;
            final p = _bestAmount(next, requireExact: true);
            if (p != null) {
              parsed = p;
              source = next;
              merged = true;
              break;
            }
          }
        }
        if (parsed == null) continue; // no amount anywhere near this anchor
        final cur =
            _lineCurrency(merged ? '$line $source' : line, parsed.token);
        var amount = cur == null || cur.code == parsed.amount.currency.code
            ? parsed.amount
            : (Money.tryParse(parsed.token, cur) ?? parsed.amount);
        if (amount.isNegative) amount = -amount; // re-resolved currency too
        return (
          amount: amount,
          confidence: merged || parsed.negative
              ? _demote(anchor.confidence)
              : anchor.confidence,
          negative: parsed.negative,
        );
      }
    }
    return null;
  }

  static FieldConfidence _demote(FieldConfidence c) => switch (c) {
        FieldConfidence.high => FieldConfidence.medium,
        FieldConfidence.medium || FieldConfidence.low => FieldConfidence.low,
      };

  /// "Exact money" = a decimal amount or one carrying a currency symbol —
  /// the guard that keeps a barcode (`123456789012`) below a bare `TOTAL`
  /// from becoming the total when lines get re-joined across blocks.
  static bool _looksLikeMoney(String token) =>
      RegExp(r'\d[.,]\d{1,2}\b').hasMatch(token) ||
      RegExp(r'[$€£¥₹]').hasMatch(token);

  /// First amount in [s]; a token that looks like money (decimal or symbol)
  /// wins over a bare integer regardless of position, so `TOTAL 4 ITEMS
  /// 42.50` yields 42.50 instead of the item count 4. With [requireExact]
  /// only money-looking tokens count at all. Accounting negatives — return
  /// slips print `(215.60)` / `-215.60` — resolve to their magnitude with
  /// [negative] set: the figure itself is real, but the sign's meaning
  /// (charge vs credit) belongs to a human, so callers demote one
  /// confidence level. A bare negative integer (`-1` in a qty column) is a
  /// count, not money, and stays out.
  ({String token, Money amount, bool negative})? _bestAmount(
    String s, {
    required bool requireExact,
  }) {
    ({String token, Money amount, bool negative})? firstInt;

    for (final m in _amountRe.allMatches(s)) {
      final result =
          _evaluateAmountToken(m.namedGroup('amount')!, requireExact);
      if (result == null) continue;

      if (result.exact) {
        return (
          token: result.token,
          amount: result.parsed,
          negative: result.negative
        );
      }
      firstInt ??=
          (token: result.token, amount: result.parsed, negative: false);
    }

    return firstInt;
  }

  /// Evaluate a single amount token, returning the parsed result or null.
  ({String token, Money parsed, bool negative, bool exact})?
      _evaluateAmountToken(
    String token,
    bool requireExact,
  ) {
    final exact = _looksLikeMoney(token);
    if (requireExact && !exact) return null;
    if (!_isPlausibleAmount(token, exact)) return null;

    var parsed = Money.tryParse(token, currency);
    if (parsed == null || parsed.isZero) return null;

    final negative = parsed.isNegative;
    if (negative && !exact) return null;
    if (negative) parsed = -parsed;

    return (token: token, parsed: parsed, negative: negative, exact: exact);
  }

  /// Check if a token is a plausible amount (not a barcode/account number).
  bool _isPlausibleAmount(String token, bool exact) {
    // An unformatted run longer than _maxBareDigits is a barcode or an
    // account number, not a price.
    if (!exact &&
        (_digitsRe.stringMatch(token)?.length ?? 0) > _maxBareDigits) {
      return false;
    }
    return true;
  }

  /// An item-table header line: an anchor word (`TOTAL` as column title)
  /// sitting in column vocabulary, never carrying an amount of its own.
  static final RegExp _columnHeaderRe = RegExp(
    r'\b(QTY|QUANTITY|PRICE|EACH|UNIT|ITEM)\b',
    caseSensitive: false,
  );

  static final RegExp _currencyCodeRe = RegExp(
    r'\b(USD|EUR|GBP|JPY|KRW|CNY|RMB|CHF|SEK|NOK|DKK|PLN|CZK|HUF|INR|BRL|MXN'
    r'|NZD|SGD|ISK|BHD|KWD|CAD|AUD)\b',
  );

  /// Explicit currency written on the anchor line: a 3-letter code (exact)
  /// or an unambiguous symbol. `$` is deliberately never re-resolved — it is
  /// ambiguous across a dozen currencies and already parses cleanly as the
  /// user's base — and `¥` means JPY unless the token has decimals (JPY has
  /// zero minor units, so `¥12.40` is a Chinese receipt).
  Currency? _lineCurrency(String line, String amountToken) {
    final code = _currencyCodeRe.firstMatch(line);
    if (code != null) {
      final c = code.group(1)!;
      return Currency.find(c == 'RMB' ? 'CNY' : c);
    }
    if (line.contains('\u20AC')) return Currency.find('EUR'); // €
    if (line.contains('\u00A3')) return Currency.find('GBP'); // £
    if (line.contains('\u20B9')) return Currency.find('INR'); // ₹
    if (line.contains('\u00A5') || line.contains('\uFFE5')) {
      // ¥ — halfwidth and fullwidth forms. A trailing decimal separator with
      // 1–2 digits (never a 3-digit thousands group) rules out JPY.
      return RegExp(r'\d[.,]\d{1,2}\s*$').hasMatch(amountToken)
          ? Currency.find('CNY')
          : Currency.find('JPY');
    }
    return null;
  }

  /// Date extraction with explicit ambiguity reporting (feasibility §2: dates
  /// are locale-ambiguous — flag, don't guess).
  ({DateTime date, bool ambiguous, FieldConfidence confidence})? guessDate(
    List<String> lines,
  ) {
    final text = lines.join('\n');

    // Try ISO format first.
    final isoResult = _tryIsoDate(text);
    if (isoResult != null) return isoResult;

    // Try month name format ("5 Mar 2026" / "Mar 5, 2026").
    final monthNameResult = _tryMonthNameDate(text);
    if (monthNameResult != null) return monthNameResult;

    // Try numeric d/m/y format.
    return _tryNumericDate(text);
  }

  /// Try to parse ISO date (YYYY-MM-DD).
  ({DateTime date, bool ambiguous, FieldConfidence confidence})? _tryIsoDate(
    String text,
  ) {
    final iso = RegExp(r'(\d{4})-(\d{2})-(\d{2})').firstMatch(text);
    if (iso == null) return null;

    final d = _safeDate(
      int.parse(iso.group(1)!),
      int.parse(iso.group(2)!),
      int.parse(iso.group(3)!),
    );
    if (d == null) return null;

    return (date: d, ambiguous: false, confidence: FieldConfidence.high);
  }

  /// Try to parse month name date ("5 Mar 2026" / "Mar 5, 2026").
  ({DateTime date, bool ambiguous, FieldConfidence confidence})?
      _tryMonthNameDate(String text) {
    final monthName = RegExp(
      r'\b(?<d1>\d{1,2})[\s\-]'
      '(?<m1>jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)'
      r'[\s\-,]*(?<y1>\d{2,4})\b'
      r'|\b(?<m2>jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|jun(?:e)?|jul(?:y)?|aug(?:ust)?|sep(?:t(?:ember)?)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?)'
      r'[\s\-](?<d2>\d{1,2}),?\s*(?<y2>\d{2,4})\b',
      caseSensitive: false,
    ).firstMatch(text);

    if (monthName == null) return null;

    final dayStr = monthName.namedGroup('d1') ?? monthName.namedGroup('d2');
    final monStr = monthName.namedGroup('m1') ?? monthName.namedGroup('m2');
    final yearStr = monthName.namedGroup('y1') ?? monthName.namedGroup('y2');
    final month = monStr == null ? null : _monthNumber(monStr);

    if (dayStr == null || yearStr == null || month == null) return null;

    final d = _safeDate(_expandYear(yearStr), month, int.parse(dayStr));
    if (d == null) return null;

    return (date: d, ambiguous: false, confidence: FieldConfidence.high);
  }

  /// Try to parse numeric date (d/m/y or m/d/y).
  ({DateTime date, bool ambiguous, FieldConfidence confidence})?
      _tryNumericDate(String text) {
    final numeric = RegExp(r'\b(\d{1,2})[./](\d{1,2})[./](\d{2,4})\b')
        .allMatches(text)
        .toList();

    for (final m in numeric) {
      final a = int.parse(m.group(1)!);
      final b = int.parse(m.group(2)!);
      final year = _expandYear(m.group(3)!);

      final (day, month, ambiguous) = _resolveDayMonth(a, b);
      final d = _safeDate(year, month, day);

      if (d != null) {
        return (
          date: d,
          ambiguous: ambiguous,
          confidence: ambiguous ? FieldConfidence.low : FieldConfidence.medium,
        );
      }
    }

    return null;
  }

  /// Resolve day and month from two numbers, flagging ambiguity.
  (int, int, bool) _resolveDayMonth(int a, int b) {
    if (a > 12 && b <= 12) {
      return (a, b, false); // Day > 12, so it's d/m
    } else if (b > 12 && a <= 12) {
      return (b, a, false); // Second > 12, so it's m/d
    } else {
      return (a, b, true); // Ambiguous: assume D/M (device default)
    }
  }

  DateTime? _safeDate(int y, int m, int d) {
    if (m < 1 || m > 12 || d < 1 || d > 31) return null;
    final candidate = DateTime(y, m, d);
    if (candidate.year != y || candidate.month != m || candidate.day != d) {
      return null;
    }
    // Receipts are never more than a day in the future; more than 3 years
    // back is noise on modern receipts. Both bounds are civil-day arithmetic:
    // a 24-hour Duration from a local midnight lands on the wrong day for the
    // two transitions a year, which made this guard answer two different ways
    // for the same printed date (review 2026-12-12, finding I).
    final days = epochDay(candidate) - epochDay(now);
    if (days > 1 || days < -(365 * 3 + 2)) return null;
    return candidate;
  }

  static int _expandYear(String y) =>
      y.length <= 2 ? 2000 + int.parse(y) : int.parse(y);

  static final Map<String, int> _months = {
    for (final e in const [
      ('jan', 1),
      ('feb', 2),
      ('mar', 3),
      ('apr', 4),
      ('may', 5),
      ('jun', 6),
      ('jul', 7),
      ('aug', 8),
      ('sep', 9),
      ('oct', 10),
      ('nov', 11),
      ('dec', 12),
    ])
      e.$1: e.$2,
  };

  static int? _monthNumber(String name) =>
      _months[name.toLowerCase().substring(0, 3)];

  /// Run all heuristics.
  ReceiptDraft extract(List<String> lines) {
    final merchant = guessMerchant(lines);
    final total = guessTotal(lines);
    final date = guessDate(lines);
    return ReceiptDraft(
      merchant: merchant?.name,
      merchantConfidence:
          merchant == null ? FieldConfidence.low : merchant.confidence,
      total: total?.amount,
      totalConfidence: total?.confidence ?? FieldConfidence.low,
      totalWasNegative: total?.negative ?? false,
      date: date?.date,
      dateConfidence: date?.confidence ?? FieldConfidence.low,
      dateIsAmbiguous: date?.ambiguous ?? false,
      rawLines: List.unmodifiable(lines),
    );
  }
}
