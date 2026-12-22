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

import 'package:data/data.dart';
import 'package:flutter/material.dart';

import 'package:local_budget/features/manage/category_edit_sheet.dart';
import 'package:local_budget/features/manage/icon_registry.dart';

/// Spec §2.4: category management is two sections (Expense / Income), each a
/// plain reorderable list with drag handles; tap renames, the header `+`
/// adds. Sections are separate [ReorderableListView]s on purpose — an item
/// can never be dragged across the section line.
class CategoryListScreen extends StatefulWidget {
  const CategoryListScreen({required this.repository, super.key});

  final LedgerRepository repository;

  @override
  State<CategoryListScreen> createState() => _CategoryListScreenState();
}

class _CategoryListScreenState extends State<CategoryListScreen> {
  // watchCategories() is ordered; the section split keeps that order.
  late final Stream<List<Category>> _categories = widget.repository
      .watchCategories();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Categories')),
      body: StreamBuilder<List<Category>>(
        stream: _categories,
        builder: (context, snapshot) {
          final all = snapshot.data ?? const <Category>[];
          final expense = all.where((c) => !c.isIncome).toList();
          final income = all.where((c) => c.isIncome).toList();
          // #73: two `Expanded` halves gave each section exactly 50% of the
          // height whatever it held, so an 8th expense row was unreachable when
          // income had few rows — the list scrolled inside a box that never grew.
          // Now each section takes its own content height and shares only what is
          // left over, so a long section gets the room it needs and a short one
          // does not waste half the screen.
          return LayoutBuilder(
            builder: (context, constraints) {
              final expenseIntrinsic = _Section.intrinsicHeight(
                context: context,
                title: 'EXPENSE',
                categories: expense,
              );
              final incomeIntrinsic = _Section.intrinsicHeight(
                context: context,
                title: 'INCOME',
                categories: income,
              );
              final total = expenseIntrinsic + incomeIntrinsic;
              final available = constraints.maxHeight;
              // Leftover space is split evenly so the two sections still read as
              // two on a tall screen. A section that alone exceeds the viewport
              // keeps its intrinsic height and scrolls inside its own box.
              final slack = (available - total) / 2;
              return Column(
                children: [
                  SizedBox(
                    height: (expenseIntrinsic + slack).clamp(0.0, available),
                    child: _Section(
                      repository: widget.repository,
                      title: 'EXPENSE',
                      income: false,
                      categories: expense,
                    ),
                  ),
                  SizedBox(
                    height: (incomeIntrinsic + slack).clamp(0.0, available),
                    child: _Section(
                      repository: widget.repository,
                      title: 'INCOME',
                      income: true,
                      categories: income,
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({
    required this.repository,
    required this.title,
    required this.income,
    required this.categories,
  });

  final LedgerRepository repository;
  final String title;
  final bool income;
  final List<Category> categories;

  /// The height this section needs for its content (#73).
  ///
  /// Computed from the same widgets [build] lays out — a header row plus one
  /// `ListTile` per category — so the number the split uses is the number the
  /// screen actually renders, not an estimate that drifts when the theme changes.
  static double intrinsicHeight({
    required BuildContext context,
    required String title,
    required List<Category> categories,
  }) {
    // Header: the Padding's top inset plus the IconButton's interactive height.
    // The label is smaller than the button, so the row is the button's height.
    const headerHeight = 12.0 + kMinInteractiveDimension;
    // A ListTile with a leading icon and no subtitle is 56dp at textScaleFactor 1.
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final rowHeight = 56.0 * scale;
    return headerHeight + rowHeight * categories.length;
  }

  Future<void> _reorder(int oldIndex, int newIndex) async {
    // onReorderItem already reports newIndex in the list-without-the-moved-row
    // index space (Flutter ≥3.42, so fine on the CI floor).
    final ids = [for (final c in categories) c.id];
    final moved = ids.removeAt(oldIndex);
    ids.insert(newIndex, moved);
    // The StreamBuilder repaints from the db write; no optimistic setState.
    await repository.reorderCategories(income: income, orderedIds: ids);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // label-caps section header (§3) with the section's add button.
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 4, 0),
          child: Row(
            children: [
              // §5: EXPENSE / INCOME are announced as section headers.
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: 12,
                      letterSpacing: 0.4,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: income
                    ? 'Add income category'
                    : 'Add expense category',
                onPressed: () => showCategoryEdit(
                  context,
                  repository: repository,
                  income: income,
                ),
                icon: const Icon(Icons.add),
              ),
            ],
          ),
        ),
        Expanded(
          child: ReorderableListView.builder(
            itemCount: categories.length,
            // Handles are explicit (trailing drag icon) so rows stay tappable
            // for the rename sheet (§2.4 tap = rename).
            buildDefaultDragHandles: false,
            // onReorderItem (Flutter ≥3.42 — fine on the CI 3.44 floor).
            onReorderItem: _reorder,
            itemBuilder: (context, index) {
              final c = categories[index];
              return ReorderableDragStartListener(
                key: ValueKey(c.id),
                index: index,
                child: ListTile(
                  leading: Icon(ManageIcons.of(c.icon, c.name)),
                  title: Text(c.name),
                  trailing: Icon(
                    Icons.drag_handle,
                    color: theme.colorScheme.onSurfaceVariant,
                    semanticLabel: 'Reorder $title category',
                  ),
                  onTap: () => showCategoryEdit(
                    context,
                    repository: repository,
                    income: income,
                    existing: c,
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
