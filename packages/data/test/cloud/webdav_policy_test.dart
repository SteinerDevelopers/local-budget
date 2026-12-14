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

// Finding G (review 2026-12-12): the §3.1 endpoint rule was enforced where the
// user types the URL and nowhere else, and a server-supplied <href> was joined
// onto the base without containment. Both belong in the transport, because the
// transport is the thing that must refuse.
import 'dart:convert';
import 'dart:typed_data';

import 'package:data/cloud/cloud.dart';
import 'package:shelf/shelf.dart' show Request, Response;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

void main() {
  group('the endpoint rule is enforced per request', () {
    test('plain HTTP to a public host never leaves the process', () async {
      // No server here on purpose: reaching the network at all would fail as a
      // SocketException, so the exception type proves nothing was sent. The
      // Settings screen used to be the only place this was checked, which made
      // every other path — a migrated profile, a restored store, a caller that
      // simply never asked — an unchecked dial-out with the user's NAS
      // credentials in the header.
      final client = WebdavClient(
        baseUrl: 'http://backup.example.net/dav',
        user: 'nas',
        password: 'pw',
      );
      addTearDown(client.close);
      await expectLater(
        client.list('backups'),
        throwsA(isA<WebdavPolicyException>()),
      );
      await expectLater(
        client.put('backups/x.lzbak', Uint8List.fromList([1, 2, 3])),
        throwsA(isA<WebdavPolicyException>()),
      );
    });

    test('https to the same host is allowed', () async {
      final client = WebdavClient(
        baseUrl: 'https://backup.example.net/dav',
        user: 'nas',
        password: 'pw',
      );
      addTearDown(client.close);
      // Unreachable host, but the refusal must be transport-level now.
      await expectLater(
        client.list('backups'),
        throwsA(
          predicate<Object>(
            (e) => e is! WebdavPolicyException,
            'not a policy refusal',
          ),
        ),
      );
    });
  });

  group('a server cannot climb out of the backup folder', () {
    late List<String> seen;
    late String origin;

    setUp(() async {
      seen = [];
      final server = await shelf_io.serve(
        (Request rq) async {
          seen.add('${rq.method} ${rq.requestedUri.path}');
          if (rq.method == 'PROPFIND') {
            const body =
                '<?xml version="1.0"?><d:multistatus xmlns:d="DAV:">'
                '<d:response><d:href>/dav/bk/</d:href><d:propstat><d:prop>'
                '<d:resourcetype><d:collection/></d:resourcetype>'
                '</d:prop></d:propstat></d:response>'
                '<d:response><d:href>/dav/bk/good.lzbak</d:href><d:propstat>'
                '<d:prop><d:getcontentlength>10</d:getcontentlength>'
                '</d:prop></d:propstat></d:response>'
                // A hostile or merely odd server: this href resolves above the
                // requested collection.
                '<d:response><d:href>/dav/bk/../evil.lzbak</d:href>'
                '<d:propstat><d:prop><d:getcontentlength>99</d:getcontentlength>'
                '</d:prop></d:propstat></d:response>'
                '</d:multistatus>';
            return Response.ok(
              body,
              headers: {'content-type': 'application/xml'},
            );
          }
          return Response(404);
        },
        '127.0.0.1',
        0,
      );
      origin = 'http://127.0.0.1:${server.port}';
      addTearDown(() => server.close(force: true));
    });

    test('a dot-segment path is refused, not resolved', () async {
      final client = WebdavClient(
        baseUrl: '$origin/dav/bk',
        user: 'u',
        password: 'p',
      );
      addTearDown(client.close);
      await expectLater(
        client.get('../secrets.txt'),
        throwsA(isA<WebdavPolicyException>()),
      );
      await expectLater(
        client.delete('../good.lzbak'),
        throwsA(isA<WebdavPolicyException>()),
      );
      expect(
        seen.where((e) => e.contains('secrets')),
        isEmpty,
        reason: 'the request was never made',
      );
    });

    test('an escaping href is dropped from the listing', () async {
      final client = WebdavClient(
        baseUrl: '$origin/dav/bk',
        user: 'u',
        password: 'p',
      );
      addTearDown(client.close);
      final objects = await client.list('');
      expect(objects.map((o) => o.name), ['good.lzbak']);
      // Retention deletes by path; a `..` must never reach that code.
      expect(objects.any((o) => o.path.contains('..')), isFalse);
    });

    test('names with spaces are encoded once, not pasted raw', () async {
      final client = WebdavClient(
        baseUrl: '$origin/dav/bk',
        user: 'u',
        password: 'p',
      );
      addTearDown(client.close);
      await expectLater(client.get('my backup.lzbak'), throwsA(anything));
      expect(seen.last, contains('my%20backup.lzbak'));
      expect(seen.last, isNot(contains('my backup')));
    });
  });

  test('the check text is the user-facing reason, not a stack trace', () {
    final e = WebdavPolicyException(
      Uri.parse('http://evil.example/x'),
      'use https',
    );
    expect(e.toString(), contains('use https'));
    expect(jsonEncode({'m': e.toString()}), isNotNull);
  });
}
