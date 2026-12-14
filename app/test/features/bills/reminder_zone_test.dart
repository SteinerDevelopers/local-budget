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

// Review 2026-12-13: an unresolvable platform zone used to leave the reminder
// clock on UTC, silently, for the life of the process. Its own file because it
// moves the process-global `tz.local`; tearDown hands it back.
//
// The offset is injected, and that is the point. On a UTC runner a "device
// offset" fallback and the old silent-UTC bug are the same clock — `+00:00` —
// so an assertion about the host's offset cannot tell the fix from the fault
// (the adversarial lane caught exactly that in the first draft of this file).
// A value the host cannot be, like +05:45, separates them in any timezone CI
// happens to run in.
import 'package:flutter_test/flutter_test.dart';
import 'package:local_budget/features/bills/bill_notifier.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

void main() {
  final kathmandu = const Duration(hours: 5, minutes: 45);

  late tz.Location prior;
  setUp(() {
    tzdata.initializeTimeZones();
    prior = tz.local;
  });
  tearDown(() {
    tz.setLocalLocation(prior);
    BillNotifier.resetZoneFallbackForTest();
  });

  group('the offset fallback', () {
    test('carries the offset it was given, not the host’s', () {
      BillNotifier.applyDeviceOffsetFallback(
        'no such zone id',
        offset: kathmandu,
      );

      expect(tz.local.name, 'device-offset+05:45');
      expect(
        BillNotifier.fireInstant(DateTime(2026, 12, 20)).timeZoneOffset,
        kathmandu,
        reason:
            'the pre-fix clock resolved this as UTC and would report '
            'Duration.zero here',
      );
    });

    test('a 09:30 reminder is the instant that device calls 09:30', () {
      BillNotifier.applyDeviceOffsetFallback('fixture', offset: kathmandu);
      final fire = BillNotifier.fireInstant(DateTime(2026, 12, 20));
      // 09:30 at +05:45 is 03:45 UTC. Written as arithmetic, so the assertion
      // does not depend on the machine running it.
      expect(
        fire.toUtc(),
        DateTime.utc(2026, 12, 20, 9, 30).subtract(kathmandu),
      );
    });

    test(
      'and the clock it replaces was a different instant by that offset',
      () {
        BillNotifier.applyDeviceOffsetFallback('fixture', offset: kathmandu);
        final fixed = BillNotifier.fireInstant(DateTime(2026, 12, 20));
        final utc = tz.TZDateTime(
          tz.getLocation('Etc/UTC'),
          2026,
          12,
          20,
          9,
          30,
        );
        // This is the size of the bug: 5h45 of drift here, up to ~13h on a real
        // device. A drift that large also pushed the fire instant behind the
        // "is it already past?" guard in schedule(), which drops it silently.
        expect(fixed.difference(utc).abs(), kathmandu);
      },
    );

    test('names the failure it is standing in for', () {
      BillNotifier.applyDeviceOffsetFallback(
        StateError('Asia/Kathmandu_Pro not in the tz database'),
        offset: kathmandu,
      );
      final src = BillNotifier.zoneSource;
      expect(src, isNotNull);
      expect(src!.trim(), isNotEmpty);
      expect(src, contains('device-offset+05:45'));
      expect(src, contains('not in the tz database'));
    });

    test('follows the device when its offset changes under the process', () {
      BillNotifier.applyDeviceOffsetFallback('fixture', offset: kathmandu);
      final before = BillNotifier.fireInstant(DateTime(2026, 12, 20));
      // Simulate the user landing in a zone with a different offset: the next
      // schedule() re-reads it, and both sides of the "is it already past?"
      // comparison move together because they read the same location.
      BillNotifier.applyDeviceOffsetFallback(
        'fixture; device offset changed',
        offset: const Duration(hours: 1),
      );
      final after = BillNotifier.fireInstant(DateTime(2026, 12, 20));
      expect(after.toUtc(), isNot(before.toUtc()));
      expect(after.timeZoneOffset, const Duration(hours: 1));
      expect(BillNotifier.zoneSource, contains('device offset changed'));
    });
  });

  group('the bootstrap catch', () {
    test(
      'a platform zone the harness cannot answer lands on the fallback',
      () async {
        // No FlutterTimezone implementation exists in a plain test, so the
        // platform call throws for the same reason it does on the ROMs this fix
        // is about: the id cannot be obtained or resolved.
        await BillNotifier.bootstrap().catchError((Object _) {});

        expect(
          BillNotifier.zoneSource,
          startsWith('device-offset'),
          reason: 'the catch has to leave a record; pre-fix it wrote nothing',
        );
        expect(BillNotifier.zoneSource, contains('unresolved'));
        expect(
          BillNotifier.active,
          isFalse,
          reason:
              'a fallback clock is not a working notifier: without the '
              'plugin nothing may claim reminders are live',
        );
      },
    );
  });
}
