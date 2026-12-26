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

// #18 — Manage screen (spec §2.4): the QuickAdd gear jumps here; Categories
// (rename / add-with-icon / drag-reorder), Base currency picker (verbatim
// §2.4 note) and About & help all live on this slice.
//
// Same drift rules as widget_test.dart: AppDatabase.close() must run INSIDE
// the test body — closing in tearDown deadlocks the fake-async zone and
// leaves drift's zero-duration markAsClosed timers pending at teardown.
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data' show Uint8List;

import 'package:data/data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/manage/io.dart' show Io, PickedFile;
import 'package:local_budget/main.dart';
import 'package:local_budget/undo_window.dart';
import 'package:sqlite3/open.dart' as sqlite3_open;

void main() {
  sqlite3_open.open.overrideFor(
    sqlite3_open.OperatingSystem.linux,
    () => DynamicLibrary.open('libsqlite3.so.0'),
  );

  ({AppDatabase db, LedgerRepository repo}) freshRepo() {
    final db = AppDatabase.inMemory();
    return (db: db, repo: LedgerRepository(db));
  }

  Future<void> pumpApp(
    WidgetTester tester,
    LedgerRepository repo, {
    AppDatabase? db,
    Directory? docsDir,
    Io? io,
  }) async {
    await tester.pumpWidget(
      LocalBudgetApp(repository: repo, db: db, docsDir: docsDir, io: io),
    );
    await tester.pumpAndSettle();
  }

  /// Month-header gear → the Manage screen — the direct path (owner
  /// 2026-11-04 pm: Manage must not hide behind Add + a scrolled chip).
  /// The QuickAdd chip jump keeps its own §2.4 test below and in a11y.
  Future<void> openManage(WidgetTester tester) async {
    await tester.tap(find.byKey(const Key('manage-open')));
    await tester.pumpAndSettle();
  }

  /// E6 §5 grew the list (Support section); the bottom rows exist only once
  /// scrolled — the ListView builds lazily, so finders must wait for them.
  /// The last ListView is Manage's: the ledger route sits below it in the
  /// overlay.
  Future<void> scrollToBottom(WidgetTester tester) async {
    await tester.dragUntilVisible(
      find.text('About & help'),
      find.byType(ListView).last,
      const Offset(0, -240),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openCategories(WidgetTester tester) async {
    await openManage(tester);
    await tester.tap(find.text('Categories'));
    await tester.pumpAndSettle();
  }

  List<String> sectionTitles(WidgetTester tester) => [
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
      (tile.title! as Text).data!,
  ];

  testWidgets('QuickAdd gear pops the sheet and lands on Manage (§2.4)', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      // Chip path kept verbatim here: the chip is the last child of a
      // row that can overflow, so scroll it into view first.
      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.text('Manage'),
        find.byKey(const Key('chip-row')),
        const Offset(-80, 0),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ActionChip, 'Manage'));
      await tester.pumpAndSettle();

      expect(find.widgetWithText(AppBar, 'Manage'), findsOneWidget);
      expect(find.text('Categories'), findsOneWidget);
      expect(find.text('Base currency'), findsOneWidget);
      await scrollToBottom(tester);
      expect(find.text('About & help'), findsOneWidget);
      // The QuickAdd sheet closed instead of stacking under Manage.
      expect(find.byKey(const Key('keypad-5')), findsNothing);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('month-header gear opens Manage directly (owner 2026-11-04 pm)', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openManage(tester);
      expect(find.widgetWithText(AppBar, 'Manage'), findsOneWidget);
      expect(find.text('Categories'), findsOneWidget);
      // The ledger stays underneath; back returns to it.
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('expense-add')), findsOneWidget);
    } finally {
      await r.db.close();
    }
  });

  // Review 2026-12-12, finding AI: every catch on this screen interpolated
  // `'$what failed: $e'` straight onto a snackbar, so a platform exception
  // object — its URI, its path, its driver text — became the sentence a user
  // read. The fixed sentence goes to the screen now and the detail to the
  // console; a thrown String stays, because in this repo those are
  // user-written sentences raised on purpose (the restore path).
  testWidgets(
    'a failed export shows the fixed sentence, not the exception (AI)',
    (tester) async {
      final r = freshRepo();
      final docs = Directory.systemTemp.createTempSync('manage-ai');
      try {
        await r.repo.ensureDefaults();
        await pumpApp(
          tester,
          r.repo,
          db: r.db,
          docsDir: docs,
          io: _ShareFails(
            StateError('share target /storage/emulated/0 is gone'),
          ),
        );
        await openManage(tester);
        await tester.dragUntilVisible(
          find.text('Export CSV'),
          find.byType(ListView).last,
          const Offset(0, -240),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Export CSV'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('All accounts'));
        await tester.pumpAndSettle();

        expect(find.text('That did not work.'), findsOneWidget);
        // Neither the exception's words nor its path reaches the screen…
        expect(find.textContaining('share target'), findsNothing);
        expect(find.textContaining('Bad state'), findsNothing);
        // …and the export never claims it worked.
        expect(find.textContaining('Export ready to share'), findsNothing);
      } finally {
        docs.deleteSync(recursive: true);
        await r.db.close();
      }
    },
  );

  testWidgets('a thrown sentence still reaches the user verbatim (AI)', (
    tester,
  ) async {
    final r = freshRepo();
    final docs = Directory.systemTemp.createTempSync('manage-ai');
    try {
      await r.repo.ensureDefaults();
      await pumpApp(
        tester,
        r.repo,
        db: r.db,
        docsDir: docs,
        io: _ShareFails('the share sheet was closed too soon'),
      );
      await openManage(tester);
      await tester.dragUntilVisible(
        find.text('Export CSV'),
        find.byType(ListView).last,
        const Offset(0, -240),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Export CSV'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('All accounts'));
      await tester.pumpAndSettle();

      expect(find.text('the share sheet was closed too soon'), findsOneWidget);
      expect(find.text('That did not work.'), findsNothing);
    } finally {
      docs.deleteSync(recursive: true);
      await r.db.close();
    }
  });

  testWidgets('base currency picker shows the verbatim §2.4 note and drives '
      'the ledger strip', (tester) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openManage(tester);

      expect(find.text('USD'), findsOneWidget); // trailing value, unset ⇒ USD

      await tester.tap(find.text('Base currency'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Used for balances display. Existing transactions keep their own '
          'currency.',
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('Euro'));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ListTile, 'Base currency'), findsOneWidget);
      expect(find.text('EUR'), findsOneWidget); // trailing updated

      await tester.pageBack();
      await tester.pumpAndSettle();
      // Balance strip re-read the setting: an empty month renders €0.00.
      expect(find.textContaining('€'), findsWidgets);
      expect(find.textContaining(r'$'), findsNothing);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('rename flows through to the QuickAdd chips', (tester) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openCategories(tester);

      await tester.tap(find.text('Food'));
      await tester.pumpAndSettle();
      expect(find.text('Rename category'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'Coffee');
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();

      expect(find.text('Coffee'), findsOneWidget);
      expect(find.text('Food'), findsNothing);

      await tester.pageBack(); // Manage
      await tester.pumpAndSettle();
      await tester.pageBack(); // Ledger
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(FilterChip, 'Coffee'), findsOneWidget);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('add category via the 4×8 icon grid lands at the end', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openCategories(tester);

      final before = await r.repo.categories();
      expect(before, hasLength(9)); // 7 expense + 2 income

      await tester.tap(find.byTooltip('Add expense category'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Pets');
      await tester.dragUntilVisible(
        find.byIcon(Icons.pets),
        find.byType(GridView),
        const Offset(0, -160),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.pets));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Add'));
      await tester.pumpAndSettle();

      // Appended at the end of the EXPENSE section; db is the truth here,
      // because the list lazily builds only what the viewport needs.
      final stored = await r.repo.categories(income: false);
      expect(stored, hasLength(8));
      expect(stored.map((c) => c.name).toList()[7], 'Pets');
      // And it persists as an Icons.* key, not an IconData (§2.4 storage).
      expect(stored.map((c) => c.icon).toList()[7], 'pets');
      expect(stored.map((c) => c.name).toList().sublist(0, 7), [
        'Food',
        'Housing',
        'Transport',
        'Utilities',
        'Fun',
        'Health',
        'Other',
      ]);

      // Visible in the list after scrolling to the section's end. Scroll
      // position directly: the whole tile is a drag handle, so any gesture
      // flick would start an item-drag instead of scrolling the list.
      final expenseScrollable = find.descendant(
        of: find.byType(ReorderableListView),
        matching: find.byType(Scrollable),
      );
      tester
          .state<ScrollableState>(expenseScrollable.first)
          .position
          .jumpTo(600);
      await tester.pumpAndSettle();
      expect(find.text('Pets'), findsOneWidget);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('drag handle reorders within the section and persists', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openCategories(tester);

      expect(sectionTitles(tester).take(2), ['Food', 'Housing']);

      await tester.timedDrag(
        find.byIcon(Icons.drag_handle).first,
        const Offset(0, 72),
        const Duration(milliseconds: 400),
      );
      await tester.pumpAndSettle();

      expect(sectionTitles(tester).take(2), ['Housing', 'Food']);
      final stored = await r.repo.categories(income: false);
      expect(stored.map((c) => c.name).toList().take(2), ['Housing', 'Food']);
      // The income section never shares the drag surface (§2.4 sections) —
      // db-truth, since offscreen sliver children are not built in the tree.
      final incomeStored = await r.repo.categories(income: true);
      expect(incomeStored.map((c) => c.name).toList(), [
        'Salary',
        'Other income',
      ]);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('stored icon key overrides the ledger row icon', (tester) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);

      // One Food entry first…
      await tester.tap(find.byKey(const ValueKey('expense-add')));
      await tester.pumpAndSettle();
      for (final k in ['1', '2']) {
        await tester.tap(find.byKey(Key('keypad-$k')));
        await tester.pump();
      }
      await tester.tap(find.widgetWithText(FilterChip, 'Food'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.restaurant_outlined), findsWidgets);

      // …then re-icon the category as a plane (§2.4 rename sheet).
      await openCategories(tester);
      await tester.tap(find.text('Food'));
      await tester.pumpAndSettle();
      await tester.dragUntilVisible(
        find.byIcon(Icons.flight),
        find.byType(GridView),
        const Offset(0, -160),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.flight));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();

      expect(find.byIcon(Icons.flight), findsWidgets);
      expect(find.byIcon(Icons.restaurant_outlined), findsNothing);
    } finally {
      await r.db.close();
    }
  });

  testWidgets('About & help explains the E1 gestures and the privacy promise', (
    tester,
  ) async {
    final r = freshRepo();
    try {
      // main() seeds on device; pumping the widget directly must too.
      await r.repo.ensureDefaults();
      await pumpApp(tester, r.repo);
      await openManage(tester);

      await scrollToBottom(tester);
      await tester.tap(find.text('About & help'));
      await tester.pumpAndSettle();

      expect(find.text('Steiner\u2019s Private Budget'), findsOneWidget);
      expect(
        find.text(
          'Everything you enter stays on this device unless you send it somewhere '
          'yourself. No account, no analytics — uninstalling removes what the app wrote.',
        ),
        findsOneWidget,
      );
      // A promise and the address to complain to live on one surface, so the
      // claim can be answered (and the address copied rather than retyped).
      expect(
        find.textContaining('hello@steinerdevelopers.dev'),
        findsOneWidget,
      );
      expect(find.text('Add an entry'), findsOneWidget);
      // Above line asserts a row that is on screen; the rows below the fold are
      // asserted only after a drag, in that order and not the other way round.
      // A ListView releases the children it has scrolled past, so asserting
      // 'Add an entry' *after* the drag measures nothing — measured, it fails
      // with the signature of a disposed child rather than a hidden one:
      //     Expected: exactly one matching candidate
      //       Actual: _TextWidgetFinder:<Found 0 widgets with text "Add an entry">
      // The drag exists because the contact line pushed 'Delete with undo' past
      // the bottom of an 800x600 viewport.
      // The keyed ListView pins the drag to the sheet, and `first` is the
      // sheet's own scroller for a structural reason, not by luck: under the
      // keyed ListView the tree is ListView -> Scrollable -> Viewport ->
      // SelectableText -> its own inner Scrollable, so pre-order hands back the
      // outer one first. (That the second candidate exists at all is exactly
      // the nesting the review lane warned about — it came from making the
      // address selectable.)
      final sheetScroll = find.descendant(
        of: find.byKey(const Key('help-sheet')),
        matching: find.byType(Scrollable),
      );
      await tester.dragUntilVisible(
        find.text('Delete with undo'),
        sheetScroll.first,
        const Offset(0, -160),
      );
      await tester.pumpAndSettle();
      expect(find.text('Delete with undo'), findsOneWidget);
      // The number a reader of Manage reads is the number the app runs.
      expect(
        find.textContaining('Undo for $undoWindowSeconds seconds'),
        findsOneWidget,
      );
    } finally {
      await r.db.close();
    }
  });
}

/// An [Io] whose `shareFile` fails with [thrown]: an exception object in one
/// test, a user-written String in the other — the branch finding AI keeps.
class _ShareFails implements Io {
  _ShareFails(this.thrown);

  final Object thrown;

  @override
  Future<PickedFile?> pickFile({List<String>? extensions}) async => null;

  @override
  Future<void> shareFile({
    required Uint8List bytes,
    required String fileName,
  }) async => throw thrown;

  @override
  Future<Uri?> saveFile({
    required Uint8List bytes,
    required String fileName,
    String? dialogTitle,
  }) async => null;
}
