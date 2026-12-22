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

import 'dart:typed_data';

import 'package:capture/capture.dart';
import 'package:core/core.dart';
import 'package:data/data.dart';

import 'package:local_budget/features/capture/capture_intake.dart';

/// External share / open-with ingest (§5, decision 5): the first shared
/// image/PDF goes to Review, the rest get the "one at a time" snackbar.
/// Abstract so the ledger tier tests the flow without the plugin.
abstract interface class ShareIngest {
  /// A share that launched the app (cold start).
  Future<List<CapturePick>> initial();

  /// Shares delivered while the app runs.
  Stream<List<CapturePick>> get stream;
}

/// A Tier-3 on-device structurer view bound to one currency (issue #29).
/// Resolved per capture because the ledger currency is runtime-mutable; the
/// app hands the pipeline a fresh view, never a stale currency.
typedef StructurerFor = LlmStructurer Function(Currency currency);

/// Everything the Ledger needs to run the capture flow (E2 §5). Android's
/// real services (image_picker / ML Kit / SAF — issue #28) get assembled in
/// `main.dart`; tests and goldens inject fakes, which is what keeps every
/// review-sheet test hermetic (§7) — no camera, no OCR engine, no disk
/// outside a temp directory.
///
/// `extractor`/`renderer`/`store`/`shares` are nullable so a build (or test)
/// can run the flow end to end with only the pieces it has: no extractor
/// means Review opens with empty fields, no renderer means a scanned PDF
/// degrades to "no total found", no store means the row saves without an
/// attachment, no shares means the app never listens for share intents.
class CaptureServices {
  const CaptureServices({
    required this.intake,
    this.extractor,
    this.renderer,
    this.scannedPdfPages,
    this.store,
    this.shares,
    this.structurerFor,
  });

  final CaptureIntake intake;
  final TextExtractor? extractor;
  final TextRenderer? renderer;

  /// E11 §2 — scanned-PDF pages for the document wizard, capped at
  /// [kRenderedPageCap] by the adapter. A tear-off of the concrete channel
  /// adapter's method: extension members never dispatch virtually, so the
  /// [TextRenderer] interface alone can only ever offer page 1.
  final Future<List<Uint8List>> Function(Uint8List pdf)? scannedPdfPages;

  final AttachmentStore? store;
  final ShareIngest? shares;

  /// Tier-3 fill-only structurer (Gemini Nano where the device offers it);
  /// null means the review draft is exactly what Tier 1–2 saw.
  final StructurerFor? structurerFor;
}
