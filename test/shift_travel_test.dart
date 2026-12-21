import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/shift_travel.dart';

import 'package:udyoga/domain/travel.dart';
import 'package:udyoga/ui/shift_travel.dart';

import 'app_harness.dart';

void main() {
  final shiftEnd = DateTime.utc(2026, 12, 20, 22, 30);
  final homeBy = DateTime.utc(2026, 12, 21, 1, 30);
  Future<List<ShiftJourney>> late(http.Client client, {DateTime? deadline}) => shiftJourneys(
    client,
    endpoint: Uri.parse('https://example.org/graphql'),
    from: (lat: 51.1, lon: 0.1),
    to: (lat: 51.0, lon: 0.0),
    time: deadline ?? homeBy,
    arriveBy: true,
    shiftEnd: shiftEnd,
  );
  Map<String, Object> ticket(String id, {String currency = 'GBP'}) => {
    'id': id,
    'product': {
      '__typename': 'DefaultFareProduct',
      'price': {
        'amount': 2.2,
        'currency': {'code': currency},
      },
    },
  };
  Map<String, Object> trip(String start, String end, {List<Object>? tickets, List<Object>? onward}) => {
    'node': {
      'start': start,
      'end': end,
      'legs': [
        {'mode': 'BUS', 'fareProducts': tickets},
        if (onward != null) {'mode': 'RAIL', 'fareProducts': onward},
      ],
    },
  };
  http.Response response(List<Object> edges) => http.Response(
    jsonEncode({
      'data': {
        'planConnection': {'edges': edges},
      },
    }),
    200,
  );
  test('late shift checks both dates and orders latest eligible departure first', () async {
    final result = await late(
      MockClient((req) async {
        final vars = jsonDecode(req.body)['variables'];
        expect(vars['window'], 'PT10800S');
        expect(vars['when'], {'latestArrival': homeBy.toIso8601String()});
        expect(req.followRedirects, isFalse);
        return response([
          trip('2026-12-20T22:29:00Z', '2026-12-20T23:05:00Z'),
          trip('2026-12-20T22:30:00Z', '2026-12-20T23:20:00Z', tickets: [ticket('a')], onward: [ticket('b')]),
          trip('2026-12-21T00:45:00Z', '2026-12-21T01:30:00Z', tickets: [ticket('c')], onward: [ticket('c')]),
          trip('2026-12-21T00:50:00Z', '2026-12-21T01:31:00Z'),
          trip('2026-12-21T00:50:00', '2026-12-21T01:20:00'),
        ]);
      }),
    );
    expect(result, hasLength(2));
    expect(result.first.end.toUtc(), homeBy);
    expect(result.first.farePence, 220, reason: 'Shared ticket across two legs');
    expect(result.last.farePence, 440, reason: 'Separate tickets');
  });
  test('reject inappropriate return windows before transmitting any location', () async {
    final client = MockClient((_) async => fail('should never send'));
    for (final cutoff in [
      shiftEnd,
      shiftEnd.subtract(const Duration(minutes: 1)),
      shiftEnd.add(const Duration(hours: 13)),
    ]) {
      await expectLater(late(client, deadline: cutoff), throwsFormatException);
    }
  });
  test('ambiguous or non-GBP fares do not produce a price', () async {
    final result = await late(
      MockClient(
        (_) async => response([
          trip('2026-12-20T23:10:00Z', '2026-12-20T23:35:00Z', tickets: [ticket('a'), ticket('b')]),
          trip('2026-12-20T23:20:00Z', '2026-12-20T23:55:00Z', tickets: [ticket('x', currency: 'EUR')]),
          trip('2026-12-20T23:30:00Z', '2026-12-20T23:55:00Z', tickets: [ticket('q')], onward: []),
        ]),
      ),
    );
    expect(result.map((r) => r.farePence), [null, null, null]);
  });
  test('a server without fare products still returns the timetable', () async {
    var requests = 0;
    final result = await late(
      MockClient((req) async {
        requests++;
        if (requests == 1) return http.Response('{"errors":[{"message":"Unknown field fareProducts"}]}', 200);
        expect(req.body, isNot(contains('fareProducts')));
        return response([trip('2026-12-20T23:10:00Z', '2026-12-20T23:35:00Z')]);
      }),
    );
    expect(result.single.farePence, isNull);
    expect(requests, 2);
  });
  test('a routing error must not look like an empty timetable', () async {
    await expectLater(
      late(
        MockClient(
          (_) async => http.Response(
            '{"data":{"planConnection":{"edges":[],"routingErrors":[{"code":"NO_STOPS"}]}}}',
            200,
          ),
        ),
      ),
      throwsFormatException,
    );
  });
  test('monthly estimate uses daily return cost without doubling the fare', () {
    expect(monthlyTravelPence('5.60', 3), 7280);
    expect(monthlyTravelPence('0', 5), 0);
    for (final value in ['-3', 'NaN', '3.001', '']) {
      expect(monthlyTravelPence(value, 3), isNull);
    }
    expect(monthlyTravelPence('5.60', 8), isNull);
  });
  testWidgets('monthly return costs work offline using the saved commute days', (tester) async {
    final app = AppHarness(tester);
    await app.open(seed: (book) => book.setCommuteSettings(const CommuteSettings(daysPerWeek: 3)));
    await app.run(
      home: const Scaffold(
        body: SingleChildScrollView(child: ShiftPanel((lat: 51.1, lon: 0.1), (lat: 51.2, lon: 0.2))),
      ),
    );
    await app.tapText('Estimate monthly fares');
    await tester.enterText(find.byKey(const Key('shift.returnFare')), '5.60');
    await tester.pump();
    expect(find.textContaining('£72.80'), findsOneWidget);
    await app.close();
  });
  test('shift timetable rejects unsafe server addresses', () {
    for (final address in [
      'http://test.invalid/api',
      'https://user@host/path',
      'https://example.org/?q=secret',
    ]) {
      expect(timetableEndpoint(address), isNull);
    }
  });
  test('a shift search uses the time boundary and keeps only public transport', () async {
    final when = DateTime.utc(2026, 12, 20, 8);
    final client = MockClient((req) async {
      final vars = jsonDecode(req.body)['variables'];
      expect(vars['when']['latestArrival'], when.toIso8601String());
      expect(vars['origin']['location']['coordinate']['latitude'], 51);
      final edges = [
        for (final mode in ['BUS', 'WALK'])
          {
            'node': {
              'start': '2026-12-20T07:00:00Z',
              'end': '2026-12-20T07:55:00Z',
              'legs': [
                {
                  'mode': mode,
                  'route': {'shortName': '34'},
                  'from': {'name': 'Town'},
                  'to': {'name': 'Station'},
                },
              ],
            },
          },
      ];
      return http.Response(
        jsonEncode({
          'data': {
            'planConnection': {'edges': edges},
          },
        }),
        200,
      );
    });
    final options = await shiftJourneys(
      client,
      endpoint: Uri.parse('https://example.org/graphql'),
      from: (lat: 51.0, lon: 0.0),
      to: (lat: 51.1, lon: 0.1),
      time: when,
      arriveBy: true,
    );
    expect(options.single.steps, contains('BUS 34'));
  });
}
