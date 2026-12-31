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

// E2 capture flow, app side (#27): source sheet → fake intake/extractor →
// Review → exactly one transaction (or zero). Everything is hermetic (§7):
// the TextExtractor fake replaces OCR and the AttachmentStore points at a
// temp dir — no camera, no ML Kit, nothing outside the process.
import 'dart:convert' show base64Decode;
import 'dart:ffi' show DynamicLibrary;
import 'dart:io';
import 'dart:typed_data' show Uint8List;

import 'package:capture/capture.dart' show TextExtractor, TextRenderer;
import 'package:core/core.dart' show Currency, Money, TransactionSource;
import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/capture/capture_intake.dart';
import 'package:local_budget/features/capture/capture_services.dart';
import 'package:local_budget/features/capture/review_sheet.dart';
import 'package:local_budget/features/import/import_wizard_screen.dart';
import 'package:local_budget/features/ledger/transaction_row.dart';
import 'package:local_budget/features/manage/io.dart' show Io, PickedFile;
import 'package:local_budget/main.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

// Minimal decodable 1×1 PNG — the strip renders it; the fake extractor
// ignores the bytes entirely.
final Uint8List kPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDw'
  'AChwGA60e6kgAAAABJRU5ErkJggg==',
);

/// A real store that refuses whatever it is handed, so the flow under test is
/// the app's reaction to a refusal and not the store's own guard (that is
/// pinned in packages/data/test/attachment_store_test.dart).
class _RefusingStore extends AttachmentStore {
  _RefusingStore(super.root, this.error);

  final Object error;

  @override
  String saveOriginal(
    Uint8List bytes, {
    required String extension,
    required TransactionSource source,
    DateTime? now,
  }) => throw error;
}

class _FakeExtractor implements TextExtractor {
  _FakeExtractor(this.lines);
  final List<String> lines;
  @override
  Future<List<String>> extractText(Uint8List imageBytes) async => lines;
}

class _FakeIntake implements CaptureIntake {
  _FakeIntake({this.cancel = false, this.showScreenshot = true});
  @override
  bool allowScanner = true;
  final bool cancel;
  final bool showScreenshot;
  @override
  bool get hasScreenshotRow => showScreenshot;
  @override
  Future<CapturePick?> pick(CaptureChoice choice) async =>
      cancel ? null : CapturePick(bytes: kPng, choice: choice);
}

// E11 §5 share hand-off: page 1 rasterizes to the same 1×1 PNG; the fake
// extractor decides what the document "says", so the router verdict is the
// production code's, driven entirely by canned lines.
class _FakeRenderer implements TextRenderer {
  @override
  Future<Uint8List> renderPage1(Uint8List pdf) async => kPng;
}

class _FakeShares implements ShareIngest {
  _FakeShares(this.picks);
  final List<CapturePick> picks;
  @override
  Future<List<CapturePick>> initial() async => picks;
  @override
  Stream<List<CapturePick>> get stream => const Stream.empty();
}

class _NoIo implements Io {
  @override
  Future<PickedFile?> pickFile({List<String>? extensions}) async => null;
  @override
  Future<void> shareFile({
    required Uint8List bytes,
    required String fileName,
  }) async {}

  @override
  Future<Uri?> saveFile({
    required Uint8List bytes,
    required String fileName,
    String? dialogTitle,
  }) async => Uri.parse('content://fake/saved/$fileName');
}

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  late Directory storeRoot;

  setUp(() => storeRoot = Directory.systemTemp.createTempSync('attach'));
  tearDown(() => storeRoot.deleteSync(recursive: true));

  List<FileSystemEntity> attachmentFiles() {
    final d = Directory('${storeRoot.path}/attachments');
    return d.existsSync() ? d.listSync() : const [];
  }

  CaptureServices services({
    List<String> lines = const [
      'GREENGROCER MARKET',
      '2026-10-28',
      'TOTAL 12.34',
    ],
    bool cancel = false,
    bool showScreenshot = true,
  }) => CaptureServices(
    intake: _FakeIntake(cancel: cancel, showScreenshot: showScreenshot),
    extractor: _FakeExtractor(lines),
    store: AttachmentStore(storeRoot),
  );

  Future<({AppDatabase db, LedgerRepository repo})> pumpCapture(
    WidgetTester tester,
    CaptureServices capture, {
    // #56: camera now gates on scanner consent; flows seed the answer so
    // each test tests its own subject. `consent: null` leaves the gate
    // unasked — only the consent test itself does that.
    String? consent = 'fast',
    LedgerRepository Function(AppDatabase db)? makeRepo,
  }) async {
    final db = AppDatabase.inMemory();
    final repo = makeRepo?.call(db) ?? LedgerRepository(db);
    await repo.ensureDefaults();
    if (consent != null) await repo.setSetting('scannerConsent', consent);
    await tester.pumpWidget(LocalBudgetApp(repository: repo, capture: capture));
    await tester.pumpAndSettle();
    return (db: db, repo: repo);
  }

  Future<void> openSourceSheet(WidgetTester tester) async {
    await tester.tap(find.byKey(const ValueKey('receipt-add-document')));
    await tester.pumpAndSettle();
  }

  /// Source sheet → Camera → Review sheet, extraction settled.
  Future<void> openReview(WidgetTester tester) async {
    await openSourceSheet(tester);
    await tester.tap(find.byKey(const Key('capture-camera')));
    await tester.pumpAndSettle();
  }

  Future<void> pressKeys(WidgetTester tester, String keys) async {
    for (final k in keys.split('')) {
      final key = find.byKey(Key('keypad-${k == '.' ? 'dot' : k}'));
      // The keypad scrolls below 4×touch-min (font-scale escape, §3) — a
      // finger scrolls first, so does the test.
      await tester.ensureVisible(key);
      await tester.pumpAndSettle();
      await tester.tap(key);
      await tester.pump();
    }
  }

  testWidgets('secondary FAB opens the source sheet with the decision-5 line', (
    tester,
  ) async {
    final ctx = await pumpCapture(tester, services());
    try {
      await openSourceSheet(tester);
      expect(find.text('Add from receipt'), findsOneWidget);
      expect(
        find.text('One receipt at a time — you review before it’s saved.'),
        findsOneWidget,
      );
      for (final name in ['camera', 'photos', 'pdf', 'screenshot']) {
        expect(find.byKey(Key('capture-$name')), findsOneWidget);
      }
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('screenshot row hides when the platform cannot offer it', (
    tester,
  ) async {
    final ctx = await pumpCapture(tester, services(showScreenshot: false));
    try {
      await openSourceSheet(tester);
      expect(find.byKey(const Key('capture-screenshot')), findsNothing);
      expect(find.byKey(const Key('capture-camera')), findsOneWidget);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('cancelled picker leaves the ledger untouched (§2.1)', (
    tester,
  ) async {
    final ctx = await pumpCapture(tester, services(cancel: true));
    try {
      await openSourceSheet(tester);
      await tester.tap(find.byKey(const Key('capture-camera')));
      await tester.pumpAndSettle();
      expect(find.byType(CaptureReviewSheet), findsNothing);
      expect(find.byType(TransactionRow), findsNothing);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('review prefills amount, date, merchant; gate needs a category', (
    tester,
  ) async {
    final ctx = await pumpCapture(tester, services());
    try {
      await openReview(tester);
      expect(find.byType(CaptureReviewSheet), findsOneWidget);
      expect(find.text('12.34'), findsOneWidget); // AmountPad display
      expect(find.textContaining('28 Oct'), findsOneWidget); // date strip
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        'GREENGROCER MARKET',
      );
      expect(find.text('Scan'), findsOneWidget); // source badge

      // Gate parity with QuickAdd: amount ok but no category → Save dead.
      final save = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Save'),
      );
      expect(save.onPressed, isNull);

      await tester.tap(find.widgetWithText(FilterChip, 'Food'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.byType(TransactionRow), findsOneWidget);
      final row = await ctx.db
          .customSelect(
            'SELECT image_ref, source, merchant_id FROM transactions',
          )
          .getSingle();
      expect(row.data['image_ref'], startsWith('attachments/'));
      expect(row.data['source'], TransactionSource.cameraScan.wireName);
      expect(row.data['merchant_id'], isNotNull); // merchant upserted
      final file = '${storeRoot.path}/${row.data['image_ref']}';
      expect(File(file).existsSync(), isTrue);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('E4 §4: merchant chips suggest, rank, fill, and retire', (
    tester,
  ) async {
    final ctx = await pumpCapture(tester, services());
    try {
      final cash = (await ctx.repo.defaultAccount()).id;
      Future<void> spend(String merchant, int day) => ctx.repo.addTransaction(
        accountId: cash,
        date: DateTime(2026, 10, day),
        amount: Money.tryParse('7.00', Currency.resolve('USD'))!,
        source: TransactionSource.statementImport,
        merchant: merchant,
      );
      await spend('Green Grocer', 21); // more recent use → ranks first
      await spend('Green Fare', 20);
      await spend('Zeta Zone', 22); // never matches a 'green' prefix

      await openReview(tester);
      final field = find.byType(TextField);
      await tester.enterText(field, 'green');
      await tester.pump();

      final wrap = find.byKey(const Key('merchant-suggest'));
      expect(wrap, findsOneWidget);
      final order = [
        for (final child in tester.widget<Wrap>(wrap).children)
          ((child as ActionChip).label as Text).data!,
      ];
      expect(order, [
        'Green Grocer',
        'Green Fare',
      ], reason: 'equal counts → most-recent use first; Zeta never matches');

      // Tap fills the exact stored name and retires the row.
      await tester.tap(find.widgetWithText(ActionChip, 'Green Grocer'));
      await tester.pump();
      expect(tester.widget<TextField>(field).controller!.text, 'Green Grocer');
      expect(wrap, findsNothing);

      // Partial again → chip back; exact (case-insensitive) match → gone.
      await tester.enterText(field, 'green gr');
      await tester.pump();
      expect(find.widgetWithText(ActionChip, 'Green Grocer'), findsOneWidget);
      await tester.enterText(field, 'GREEN GROCER');
      await tester.pump();
      expect(wrap, findsNothing, reason: 'nothing left to complete');

      // A prefix with no candidates shows nothing.
      await tester.enterText(field, 'zzz');
      await tester.pump();
      expect(wrap, findsNothing);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('ambiguous date + low-confidence amount flag; edit clears', (
    tester,
  ) async {
    final ctx = await pumpCapture(
      tester,
      services(lines: const ['CORNER STORE', '03/04/2026', 'AMOUNT 9.50']),
    );
    try {
      await openReview(tester);
      expect(find.text('9.5'), findsOneWidget); // filled from low-conf total
      expect(find.text('Day and month are unclear — check.'), findsOneWidget);
      expect(find.text('Check amount'), findsOneWidget);

      final handle = tester.ensureSemantics();
      // §5: TalkBack suffixes each flagged field.
      expect(
        find.descendant(
          of: find.byType(CaptureReviewSheet),
          matching: find.bySemanticsLabel(
            RegExp('Amount — needs checking|Date — needs checking'),
          ),
        ),
        findsNWidgets(2),
      );

      // First user edit clears the amount flag (§2.3 2.) — and only it.
      await pressKeys(tester, '5');
      await tester.pump();
      expect(find.text('Check amount'), findsNothing);
      expect(find.bySemanticsLabel('Amount — needs checking'), findsNothing);
      expect(find.text('Day and month are unclear — check.'), findsOneWidget);
      handle.dispose();
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('no date found flags the date instead of silently using today', (
    tester,
  ) async {
    final ctx = await pumpCapture(
      tester,
      services(lines: const ['CORNER STORE', 'AMOUNT 9.50']),
    );
    try {
      await openReview(tester);
      expect(find.text('No date found — check.'), findsOneWidget);
      expect(find.text('Check date.'), findsNothing);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('negative total flags Expense vs Income instead of defaulting', (
    tester,
  ) async {
    final ctx = await pumpCapture(
      tester,
      services(
        lines: const [
          'VERA BRADLEY',
          'Date: 12/27/2024',
          'TOTAL AMOUNT: (215.60)',
        ],
      ),
    );
    try {
      await openReview(tester);
      expect(
        find.text('Negative total — check Expense vs Income.'),
        findsOneWidget,
      );
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('no total found opens the pad empty with its helper', (
    tester,
  ) async {
    final ctx = await pumpCapture(
      tester,
      services(lines: const ['THANK YOU FOR VISITING']),
    );
    try {
      await openReview(tester);
      expect(find.text('No total found — type it in.'), findsOneWidget);
      // Pad placeholder (not a keypad digit): the keyed display reads '0'.
      expect(
        tester.widget<Text>(find.byKey(const Key('amount-value'))).data,
        '0',
      );
      final save = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Save'),
      );
      expect(save.onPressed, isNull);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('discard writes nothing — no row, no file', (tester) async {
    final ctx = await pumpCapture(tester, services());
    try {
      await openReview(tester);
      await tester.tap(find.widgetWithText(TextButton, 'Discard'));
      await tester.pumpAndSettle();
      expect(find.byType(CaptureReviewSheet), findsNothing);
      expect(find.byType(TransactionRow), findsNothing);
      expect(attachmentFiles(), isEmpty);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets(
    'delete unlinks the attachment; undo restores the row without it',
    (tester) async {
      final ctx = await pumpCapture(tester, services());
      try {
        await openReview(tester);
        await tester.tap(find.widgetWithText(FilterChip, 'Food'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Save'));
        await tester.pumpAndSettle();

        await tester.timedDrag(
          find.byType(TransactionRow),
          const Offset(-600, 0),
          const Duration(milliseconds: 100),
        );
        await tester.pumpAndSettle(); // commit + SnackBar
        expect(find.byType(TransactionRow), findsNothing);

        final rows = await ctx.db
            .customSelect('SELECT image_ref FROM transactions')
            .get();
        expect(rows, isEmpty); // row gone…
        expect(attachmentFiles(), isEmpty); // …and so is its file (§4)

        await tester.tap(find.text('Undo'));
        await tester.pumpAndSettle();
        final restored = await ctx.db
            .customSelect('SELECT image_ref FROM transactions')
            .getSingle();
        expect(
          restored.data['image_ref'],
          isNull,
        ); // row back, image not re-saved
        expect(find.byType(TransactionRow), findsOneWidget);
      } finally {
        await ctx.db.close();
      }
    },
  );

  // Device feedback 2026-11-04 pm: Review painted Save under a 3-button
  // nav bar; the fake view's zero padding hid it in every earlier test.
  testWidgets('review: portrait nav bar never covers Save', (tester) async {
    tester.view.physicalSize = const Size(1080, 2400); // logical 360×800
    tester.view.devicePixelRatio = 3;
    tester.view.viewPadding = const FakeViewPadding(bottom: 144); // 48 dp
    addTearDown(tester.view.reset);
    final ctx = await pumpCapture(tester, services());
    try {
      await openReview(tester);
      expect(tester.takeException(), isNull);
      final save = tester.getRect(find.widgetWithText(FilledButton, 'Save'));
      expect(save.bottom, lessThanOrEqualTo(800 - 48 + 0.5));
      expect(save.top, greaterThan(0));
    } finally {
      await ctx.db.close();
    }
  });

  // E11 §5 — a shared PDF that reads like a statement is the one share
  // Review gets wrong; the cheap sniff offers the Import wizard instead.
  // db + io must be present or the wizard could not open, so this harness
  // passes both — unlike pumpCapture above.
  group('shared statement hand-off (E11 §5)', () {
    const statementLines = [
      '12/01/2026 CORNER MARKET 24.60 1,204.60',
      '12/03/2026 SALARY CREDIT 2,400.00 3,604.60',
      '12/05/2026 UTILITY AUTO PAY 84.00 3,520.60',
    ];

    CaptureServices shared(List<String> lines, CaptureChoice choice) =>
        CaptureServices(
          intake: _FakeIntake(),
          extractor: _FakeExtractor(lines),
          renderer: _FakeRenderer(),
          store: AttachmentStore(storeRoot),
          shares: _FakeShares([CapturePick(bytes: kPng, choice: choice)]),
        );

    Future<({AppDatabase db, LedgerRepository repo})> pumpShared(
      WidgetTester tester,
      CaptureServices capture,
    ) async {
      final db = AppDatabase.inMemory();
      final repo = LedgerRepository(db);
      await repo.ensureDefaults();
      await tester.pumpWidget(
        LocalBudgetApp(repository: repo, db: db, capture: capture, io: _NoIo()),
      );
      await tester.pumpAndSettle();
      return (db: db, repo: repo);
    }

    testWidgets('a shared statement PDF offers the wizard', (tester) async {
      final ctx = await pumpShared(
        tester,
        shared(statementLines, CaptureChoice.pdf),
      );
      try {
        expect(find.text('Looks like a statement'), findsOneWidget);
        expect(
          find.text('Import it to review the rows before anything is saved.'),
          findsOneWidget,
        );
        expect(find.byType(CaptureReviewSheet), findsNothing);

        await tester.tap(find.byKey(const Key('share-open-import')));
        await tester.pumpAndSettle();
        expect(find.byType(ImportWizardScreen), findsOneWidget);
        expect(find.byKey(const Key('import-pick-document')), findsOneWidget);
      } finally {
        await ctx.db.close();
      }
    });

    testWidgets('declining the sniff keeps today’s receipt Review', (
      tester,
    ) async {
      final ctx = await pumpShared(
        tester,
        shared(statementLines, CaptureChoice.pdf),
      );
      try {
        await tester.tap(find.byKey(const Key('share-read-receipt')));
        await tester.pumpAndSettle();
        expect(find.byType(CaptureReviewSheet), findsOneWidget);
      } finally {
        await ctx.db.close();
      }
    });

    testWidgets('a receipt PDF and a camera share never see the dialog', (
      tester,
    ) async {
      // Bill-ish receipt: a total but no due date → not a statement.
      final ctx = await pumpShared(
        tester,
        shared(const [
          'GREENGROCER MARKET',
          '2026-10-28',
          'TOTAL 12.34',
        ], CaptureChoice.pdf),
      );
      try {
        expect(find.text('Looks like a statement'), findsNothing);
        expect(find.byType(CaptureReviewSheet), findsOneWidget);
      } finally {
        await ctx.db.close();
      }

      final ctx2 = await pumpShared(
        tester,
        shared(statementLines, CaptureChoice.camera),
      );
      try {
        expect(find.text('Looks like a statement'), findsNothing);
        expect(find.byType(CaptureReviewSheet), findsOneWidget);
      } finally {
        await ctx2.db.close();
      }
    });
  });

  testWidgets('camera asks scanner consent once, then never again (#56)', (
    tester,
  ) async {
    final capture = services();
    final pump = await pumpCapture(tester, capture, consent: null);
    try {
      await openSourceSheet(tester);
      await tester.tap(find.byKey(const Key('capture-camera')));
      await tester.pumpAndSettle();
      // The gate stands between the camera row and Review — owner-approved
      // words, decline rung truthfully capable of reading the receipt.
      expect(
        find.text('Fast scanning uses Google\u2019s scanner'),
        findsOneWidget,
      );
      expect(
        find.textContaining('still reads the text on your device'),
        findsOne,
      );
      await tester.tap(find.byKey(const Key('scanner-consent-fast')));
      await tester.pumpAndSettle();
      expect(find.byType(CaptureReviewSheet), findsOneWidget);
      expect(await pump.repo.setting('scannerConsent'), 'fast');
      // Second camera trip: remembered, no dialog. Exit via Discard — the
      // sheet's own clean teardown.
      await tester.tap(find.widgetWithText(TextButton, 'Discard'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('receipt-add-document')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('capture-camera')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('scanner-consent-fast')), findsNothing);
      expect(find.byType(CaptureReviewSheet), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Discard'));
      await tester.pumpAndSettle();
    } finally {
      await pump.db.close();
    }
  });

  // Review 2026-12-12: AC (a failed save was silence), AF (an OCR date in
  // the future crashed the calendar and wrote a receipt from tomorrow),
  // AG (an extractor that threw left the sheet spinning forever).
  //
  // AF and AG run the flow without an AttachmentStore — a configuration
  // CaptureServices documents on purpose ("no store means the row saves
  // without an attachment") — so these three say something about the ledger
  // and not about the fake image bytes, which the store now checks against
  // their extension (see the note on _FakeIntake).
  testWidgets('a capture save that fails says so and leaves no orphan (AC)', (
    tester,
  ) async {
    final ctx = await pumpCapture(
      tester,
      services(),
      makeRepo: _Unwritable.new,
    );
    try {
      await openReview(tester);
      await tester.tap(find.widgetWithText(FilterChip, 'Food'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      // Review is already gone by the time the write fails, so a swallowed
      // error is an entry the user believes they saved.
      expect(
        find.text('Could not save — nothing was recorded.'),
        findsOneWidget,
      );
      expect(find.byType(TransactionRow), findsNothing);
      expect(attachmentFiles(), isEmpty); // the orphaned original was unlinked
      expect(tester.takeException(), isNull); // nothing escaped to the zone
    } finally {
      await ctx.db.close();
    }
  });

  // Finding H (review 2026-12-12): the attachment guard refuses a file that is
  // too big or whose bytes are not its extension. Refusing the *file* was
  // implemented by throwing out of the same call that writes the ledger, so the
  // user lost the transaction they had just reviewed and were told nothing was
  // recorded. These two drive the flow with a store that refuses, and pin the
  // opposite contract: the money stays, the file does not, and the reason names
  // what to do about it.
  Future<({AppDatabase db, LedgerRepository repo})> pumpRefusing(
    WidgetTester tester,
    Object error,
  ) => pumpCapture(
    tester,
    CaptureServices(
      intake: _FakeIntake(),
      extractor: _FakeExtractor(const [
        'GREENGROCER MARKET',
        '2026-10-28',
        'TOTAL 12.34',
      ]),
      store: _RefusingStore(storeRoot, error),
    ),
  );

  testWidgets('an oversized photo is refused; the entry is not (H)', (
    tester,
  ) async {
    final ctx = await pumpRefusing(
      tester,
      const AttachmentTooLargeException(20 * 1024 * 1024, 12 * 1024 * 1024),
    );
    try {
      await openReview(tester);
      // Save is gated on a category, exactly as QuickAdd gates it.
      await tester.tap(find.widgetWithText(FilterChip, 'Food'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      // The ledger kept the row the user reviewed…
      expect(find.byType(TransactionRow), findsOneWidget);
      // …the store never got the bytes…
      expect(attachmentFiles(), isEmpty);
      // …and the message says both the limit and the way forward.
      final text = find.textContaining('12 MB');
      expect(text, findsOneWidget);
      expect(find.textContaining('saved without it'), findsOneWidget);
      expect(
        find.text('Could not save — nothing was recorded.'),
        findsNothing,
        reason: 'the entry was recorded; that sentence would be a lie',
      );
      expect(tester.takeException(), isNull);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets('mismatched bytes are refused; the entry is not (H)', (
    tester,
  ) async {
    final ctx = await pumpRefusing(
      tester,
      const AttachmentSignatureException('jpg'),
    );
    try {
      await openReview(tester);
      // Save is gated on a category, exactly as QuickAdd gates it.
      await tester.tap(find.widgetWithText(FilterChip, 'Food'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.byType(TransactionRow), findsOneWidget);
      expect(attachmentFiles(), isEmpty);
      expect(find.textContaining("don't match its name"), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      await ctx.db.close();
    }
  });

  testWidgets(
    'a receipt dated tomorrow is saved today, calendar and all (AF)',
    (tester) async {
      final now = DateTime.now();
      final tomorrow = DateTime(now.year, now.month, now.day + 1);
      final stamp =
          '${tomorrow.year}-'
          '${tomorrow.month.toString().padLeft(2, '0')}-'
          '${tomorrow.day.toString().padLeft(2, '0')}';
      final ctx = await pumpCapture(
        tester,
        CaptureServices(
          intake: _FakeIntake(),
          extractor: _FakeExtractor(['CORNER CAFE', stamp, 'TOTAL 4.50']),
        ),
      );
      try {
        await openReview(tester);
        // The scan says tomorrow; a receipt cannot be from tomorrow.
        expect(find.text('Tomorrow'), findsNothing);

        // The sheet's calendar stops at today: an unclamped prefill trips
        // showDatePicker's own assertion the moment it is tapped.
        await tester.tap(find.byKey(const Key('date-calendar')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(CalendarDatePicker), findsOneWidget);
        await tester.tapAt(const Offset(10, 10)); // dismiss on the barrier
        await tester.pumpAndSettle();

        await tester.tap(find.widgetWithText(FilterChip, 'Food'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Save'));
        await tester.pumpAndSettle();

        final row = await ctx.db
            .customSelect('SELECT date_days FROM transactions')
            .getSingle();
        expect(
          row.data['date_days'],
          DateTime.utc(now.year, now.month, now.day).millisecondsSinceEpoch ~/
              Duration.millisecondsPerDay,
        );
      } finally {
        await ctx.db.close();
      }
    },
  );

  testWidgets(
    'a document that will not rasterise is a blank review, not a frozen spinner (AG)',
    (tester) async {
      // `CapturePipeline.fromImage` already swallows a throwing extractor
      // ("a plugin that throws must not escape mid-capture"); the PDF door
      // was the open one. A page 1 that cannot be rasterised escaped `_run`,
      // left `_busy` true, and the sheet spun forever — no strip, no Save,
      // no Discard.
      final ctx = await pumpCapture(
        tester,
        CaptureServices(
          intake: _FakeIntake(),
          extractor: _FakeExtractor(const []),
          renderer: _ThrowingRenderer(),
        ),
      );
      try {
        await openSourceSheet(tester);
        await tester.tap(find.byKey(const Key('capture-pdf')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('No total found — type it in.'), findsOneWidget);

        // Usable, not merely alive: type it in, save it, it lands.
        await pressKeys(tester, '7.25');
        await tester.tap(find.widgetWithText(FilterChip, 'Food'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilledButton, 'Save'));
        await tester.pumpAndSettle();
        expect(find.byType(TransactionRow), findsOneWidget);
      } finally {
        await ctx.db.close();
      }
    },
  );
}

/// A renderer that fails the way a damaged or encrypted page does (AG).
class _ThrowingRenderer implements TextRenderer {
  @override
  Future<Uint8List> renderPage1(Uint8List pdf) async =>
      throw StateError('page 1 would not rasterise');
}

/// A repository whose transaction insert fails — the failure AC caught at
/// the call site, because by then the review sheet is gone.
class _Unwritable extends LedgerRepository {
  _Unwritable(super.db);

  @override
  Future<int> addTransaction({
    required int accountId,
    required DateTime date,
    required Money amount,
    required TransactionSource source,
    int? categoryId,
    String? merchant,
    String? note,
    String? imageRef,
    String? baseCurrencyCode,
    double? fxRate,
    bool isIncome = false,
    int? goalId,
    String? externalId,
  }) async => throw StateError('database is locked');
}
