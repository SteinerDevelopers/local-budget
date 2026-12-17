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

/// The one undo window. Owner ruling, 2026-12-16 (#72): *nine seconds across
/// the board, for Help and for the actions.*
///
/// Before this constant there were three windows and no rule. The ledger
/// entry bar ran five seconds, the category and account delete bars ran nine
/// (added independently in !109 and !111), and the account archive bar set
/// nothing at all — so it took Flutter's four-second default, the shortest
/// offer in the app on the promise that needed the most recovery thought.
/// Help named five seconds everywhere, which was true only of the ledger
/// swipe and silent about everything else.
///
/// One constant is the fix for the drift itself, not just today's numbers:
/// an undo bar that hard-codes a duration can disagree with Help in a merge
/// that mentions neither, which is exactly how #72 happened twice over.
/// Every undo bar reads [undoWindow], and the Help articles and the Manage
/// tour interpolate [undoWindowSeconds] so the sentence a user reads is
/// generated from the behaviour it describes rather than written beside it.
///
/// Informational snackbars — "Saved", "That name is taken", export results —
/// deliberately keep Flutter's default. They close a loop, not a mistake, and
/// holding a status message on screen for nine seconds is its own nuisance.
library;

/// The window, spelled for prose. Interpolated into Help and the tour so no
/// article can promise a duration the app no longer offers.
const int undoWindowSeconds = 9;

/// The window, spelled for widgets. Use on every bar whose action is `Undo`.
const Duration undoWindow = Duration(seconds: undoWindowSeconds);
