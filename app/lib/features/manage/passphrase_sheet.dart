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

import 'package:flutter/material.dart';

import 'package:local_budget/design/tokens.dart';

/// One honest passphrase prompt (E5 §3): the sheet is the only place a
/// passphrase is ever typed — backup asks for it twice (type it right, or
/// lose your own file), restore asks once (a wrong one just fails to open).
Future<String?> showPassphraseSheet(
  BuildContext context, {
  required String title,
  bool withConfirm = false,
}) => showModalBottomSheet<String>(
  context: context,
  useSafeArea: true,
  isScrollControlled: true,
  shape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
  ),
  builder: (_) => _PassphraseSheet(title: title, withConfirm: withConfirm),
);

class _PassphraseSheet extends StatefulWidget {
  const _PassphraseSheet({required this.title, required this.withConfirm});

  final String title;
  final bool withConfirm;

  @override
  State<_PassphraseSheet> createState() => _PassphraseSheetState();
}

class _PassphraseSheetState extends State<_PassphraseSheet> {
  final _pass = TextEditingController();
  final _confirm = TextEditingController();
  bool _visible = false;
  String? _error;

  @override
  void dispose() {
    _pass.dispose();
    _confirm.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _pass.text;
    if (value.isEmpty) {
      setState(
        () => _error =
            'A backup without a passphrase is just a file '
            'anyone can open.',
      );
      return;
    }
    if (widget.withConfirm && value != _confirm.text) {
      setState(() => _error = 'The two entries do not match.');
      return;
    }
    Navigator.of(context).pop(value);
  }

  InputDecoration _decoration(String label) => InputDecoration(
    labelText: label,
    border: const OutlineInputBorder(),
    isDense: true,
    errorText: _error,
    suffixIcon: IconButton(
      // One eye for both fields — this sheet has exactly one secret.
      key: const Key('passphrase-visibility'),
      icon: Icon(
        _visible ? Icons.visibility_off_outlined : Icons.visibility_outlined,
      ),
      onPressed: () => setState(() => _visible = !_visible),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return Padding(
      // Keyboard OR nav bar — whichever is taller (Tokens.sheetBottom-
      // Inset). The 2026-11-04 pm screenshot: with the keyboard shut,
      // "Continue" painted half-under the 3-button bar; viewInsets
      // alone never carries the bar.
      padding: EdgeInsets.fromLTRB(
        Tokens.space4,
        Tokens.space4,
        Tokens.space4,
        Tokens.space4 + Tokens.sheetBottomInset(context),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(widget.title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: Tokens.space4),
          TextField(
            key: const Key('passphrase-field'),
            controller: _pass,
            obscureText: !_visible,
            autocorrect: false,
            decoration: _decoration('Passphrase'),
            onSubmitted: (_) => widget.withConfirm ? null : _submit(),
          ),
          if (widget.withConfirm) ...[
            const SizedBox(height: Tokens.space3),
            TextField(
              key: const Key('passphrase-confirm-field'),
              controller: _confirm,
              obscureText: !_visible,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Repeat passphrase',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: (_) => _submit(),
            ),
          ],
          const SizedBox(height: Tokens.space4),
          FilledButton(
            key: const Key('passphrase-next'),
            onPressed: _submit,
            child: const Text('Continue'),
          ),
          const SizedBox(height: Tokens.space2),
        ],
      ),
    );
  }
}
