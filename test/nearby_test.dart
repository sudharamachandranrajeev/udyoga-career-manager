import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/nearby.dart';

const _work = (lat: 54.6001, lon: -5.9002);
const _from = (lat: 54.5003, lon: -5.8305);
const _endpoint = 'https://maps.example.org/api/interpreter';

void main() {
  test('Overpass requires an explicit HTTPS host and path without login or query details', () {
    expect(nearbyEndpoint(_endpoint)?.host, 'maps.example.org');
    for (final s in [
      '',
      'http://maps.example.org/api',
      'https://maps.example.org/api?key=x',
      'https://user@maps.example.org/api',
      'https://maps.example.org/api#x',
      'https://localhost/api',
      'https://127.0.0.1/api',
      'https://machine.local/api',
      'https://[::1]/api',
      'https://0x7f.0.0.1/api',
      'https://maps.example.org:999/api',
    ]) {
      expect(nearbyEndpoint(s), isNull, reason: s);
    }
  });

  test('search shares only selected categories, adding the route only when requested', () {
    final q = nearbyQuery(workplace: _work, kinds: {NearbyKind.parking});
    expect(q, contains('parking'));
    expect(q, contains('(around:800,54.6001,-5.9002)'));
    expect(q, isNot(contains('54.5003')));
    expect(q, isNot(contains('pharmacy')));
    final along = nearbyQuery(
      workplace: _work,
      kinds: {NearbyKind.halal, NearbyKind.indian},
      route: [_from, _work],
    );
    expect(along, contains('(around:250,54.5003,-5.8305,54.6001,-5.9002)'));
    expect(along, contains('diet:halal'));
    expect(along, contains('indian'));
    expect(() => nearbyQuery(workplace: _work, kinds: {}), throwsFormatException);
    expect(
      () => nearbyQuery(workplace: (lat: double.nan, lon: 0.0), kinds: {NearbyKind.food}),
      throwsFormatException,
    );
    expect(
      () => nearbyQuery(workplace: _work, kinds: {NearbyKind.food}, route: [_from]),
      throwsFormatException,
    );
  });

  test(
    'mock response includes nodes and centres, rejects duplicates, bad coordinates and other categories',
    () async {
      final parking = {
        'type': 'node',
        'id': 1,
        'lat': 54.61,
        'lon': -5.91,
        'tags': {'amenity': 'parking'},
      };
      final client = MockClient((request) async {
        expect(request.url.toString(), _endpoint);
        expect(request.method, 'POST');
        expect(request.followRedirects, isFalse);
        expect(request.bodyFields['data'], contains('parking'));
        return http.Response(
          jsonEncode({
            'elements': [
              parking,
              parking,
              {...parking, 'id': 2, 'lat': 100.0},
              {
                ...parking,
                'id': 3,
                'tags': {'amenity': 'bank'},
              },
              {
                'type': 'way',
                'id': 1,
                'center': {'lat': _work.lat, 'lon': _work.lon},
                'tags': {'name': 'Corner shop', 'shop': 'supermarket', 'diet:halal': 'yes'},
              },
            ],
          }),
          200,
        );
      });
      final result = await searchNearby(
        client,
        endpoint: _endpoint,
        workplace: _work,
        kinds: {NearbyKind.parking, NearbyKind.halal},
      );
      expect(result.places.map((p) => p.name), ['Corner shop', 'Parking']);
      expect(result.places.first.km, 0);
      expect(result.limited, isFalse);
    },
  );

  test('empty data is distinct from errors, redirects and oversized replies', () async {
    expect(parseNearby('{"elements":[]}', _work, {NearbyKind.bank}).places, isEmpty);
    expect(
      () => parseNearby('{"remark":"timeout","elements":[]}', _work, {NearbyKind.bank}),
      throwsFormatException,
    );
    for (final reply in [
      http.Response('', 302),
      http.Response('bad', 200),
      http.Response('x' * 512001, 200),
    ]) {
      await expectLater(
        searchNearby(
          MockClient((_) async => reply),
          endpoint: _endpoint,
          workplace: _work,
          kinds: {NearbyKind.parking},
        ),
        throwsFormatException,
      );
    }
  });
}
