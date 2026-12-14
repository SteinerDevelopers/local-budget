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

/// The app's single source of "now".
///
/// Production behaviour is exactly `DateTime.now()` — one static field test and
/// nothing else. The indirection exists for one reason: a rendered pixel and a
/// stored timestamp must be reproducible, and the wall clock is the only input
/// to a render that moves by itself. Golden refs built from `DateTime.now()`
/// failed every pipeline from 1 December on — twelve screens, on `main` as much
/// as on a feature branch, with no widget touched — because the refs had been
/// cut in November.
///
/// Freezing the clock from *outside* was tried and measured to fail:
/// `faketime "2026-11-24 12:00:00" flutter test` printed the pinned instant for
/// `date` and then hung the Dart toolchain for 22+ minutes against a 4-minute
/// baseline (Budget pipeline 1166; playbook `docs/ci-cd.md`, "The clock of a
/// golden cannot be frozen with LD_PRELOAD"). A pin has to live where the code
/// can see it, which is this file.
///
/// `core` keeps its dependency-free purity, so the test seam is named after the
/// house convention (`resetFullyDrawnForTest`, `backupSyncForTest`) rather than
/// annotated with `@visibleForTesting` from `package:meta`. Callers that already
/// accept an explicit `now` parameter keep precedence over the pin: the override
/// only replaces the fallback that used to be `DateTime.now()`.
class AppClock {
  AppClock._();

  static DateTime? _pinned;

  /// The current instant: the device clock unless a test pinned one.
  static DateTime now() => _pinned ?? DateTime.now();

  /// True while a test holds the clock. Production is always `false`.
  static bool get isPinned => _pinned != null;

  /// Pin "now" for the whole process (test-only — named per the house
  /// convention). Pair it with [resetForTest] in `tearDownAll`.
  static void pinForTest(DateTime instant) => _pinned = instant;

  /// Hand the clock back to the device. Idempotent.
  static void resetForTest() => _pinned = null;
}
