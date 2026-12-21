import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/polite.dart';
import 'package:udyoga/domain/postcodes.dart';
import 'package:udyoga/domain/travel.dart';

import 'support.dart';

void main() {
  const home = (lat: 52.0, lon: -2.0);
  late PlaceLookup lookup;
  late TravelTimes router;
  late List<List<String>> batches;
  late int routeCalls;
  late bool cancelled;
  late bool cancelOnLookup;
  late int failBatch;
  late int failRoutes;

  setUp(() {
    final db = memoryDatabase();
    addTearDown(db.close);
    batches = [];
    routeCalls = 0;
    cancelled = false;
    cancelOnLookup = false;
    failBatch = failRoutes = 0;
    final client = MockClient((req) async {
      if (req.url.path == '/robots.txt') return http.Response('User-agent: *\nAllow: /', 200);
      if (req.url.path == '/postcodes' && req.method == 'POST') {
        final codes = (jsonDecode(req.body)['postcodes'] as List).cast<String>();
        batches.add(codes);
        if (cancelOnLookup) cancelled = true;
        if (batches.length == failBatch) return http.Response('', 503);
        return http.Response(
          jsonEncode({
            'result': [
              for (final (i, code) in codes.indexed)
                {
                  'query': code,
                  'result': {'latitude': 51 + i / 1000, 'longitude': -1},
                },
            ],
          }),
          200,
        );
      }
      if (req.url.path.contains('/table/v1/')) {
        routeCalls++;
        if (routeCalls == failRoutes) return http.Response('', 503);
        final count = req.url.queryParameters['destinations']!.split(';').length;
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'durations': [List.filled(count, 300)],
          }),
          200,
        );
      }
      fail('Unintended request to ${req.url.host} ${req.url.path}');
    });
    lookup = PlaceLookup(Postcodes(db, PoliteFetcher(db, client, sleep: (_) async {})), client);
    router = TravelTimes(client, spacing: Duration.zero);
  });

  Future<CommuteResult> run(int count) => lookup.commuteTimes(
    workplaces: {
      for (var i = 0; i < count; i++)
        'job$i': lookup.workplace(location: 'AB${i ~/ 10 + 1} ${i % 10}AA', description: ''),
    },
    origin: home,
    mode: TravelMode.car,
    router: router,
    cancelled: () => cancelled,
  );

  test('automatic lookups never send free text or foreign adverts to UK services', () async {
    expect(await lookup.forJob(location: 'Private Employer, City', description: ''), isNull);
    expect(await lookup.forJob(location: 'Berlin BT1', country: 'DE', description: 'AB1 2CD'), isNull);
    expect(
      await lookup.forJob(location: 'Berlin', country: 'DE', description: '', typedPostcode: 'AB1 2CD'),
      isNull,
    );
    expect(batches, isEmpty);
  });

  test('61 jobs use one batch and the next check reuses cached times', () async {
    expect((await run(61)).minutes.values, everyElement(5.0));
    expect((await run(61)).minutes.length, 61);
    expect(batches.single, hasLength(61));
    expect(routeCalls, 1);
  });

  test('cancelling during postcode lookup stops later batches and routing', () async {
    cancelOnLookup = true;
    expect((await run(101)).minutes, isEmpty);
    expect(batches, hasLength(1));
    expect(routeCalls, 0);
  });

  test('failed postcode batch preserves earlier results and supports retry', () async {
    failBatch = 2;
    final result = await run(101);
    expect(result.minutes, hasLength(100));
    expect(result.warning, isNotEmpty);
    expect((await run(101)).minutes, hasLength(101));
    expect(batches.last, hasLength(1));
  });

  test('failed second routing batch preserves the first and supports retry', () async {
    failRoutes = 2;
    final result = await run(81);
    expect(result.warning, isNotEmpty);
    expect(result.minutes.values.whereType<double>(), hasLength(80));
    expect((await run(81)).minutes.values, everyElement(5.0));
    expect(routeCalls, 3);
  });
}
