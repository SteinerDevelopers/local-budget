// Steiner Budget — UI test factories for common widgets and test data.
// Copyright (C) 2026 Steiner Developers, L.L.C.
// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter/material.dart';

/// Create a standard test app wrapper with material theme.
Widget wrapInTestApp(Widget child) {
  return MaterialApp(
    home: Scaffold(body: child),
  );
}

/// Common test text for buttons and labels.
const testButtonText = 'Test Button';
const testLabelText = 'Test Label';
const testTitleText = 'Test Title';
