import 'dart:convert';

import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/db/database.dart';
import 'package:udyoga/domain/book.dart';
import 'package:udyoga/domain/polite.dart';
import 'package:udyoga/domain/postcodes.dart';
import 'package:udyoga/domain/travel.dart';

import 'support.dart';

void main() {
  group('TravelTimes', () {
    const a = (lat: 51.5010, lon: -0.1416);
    const b = (lat: 51.5150, lon: -0.0920);

    test('parses route GeoJSON, caches repeated queries, and records known minutes', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        expect(req.url.host, 'routing.openstreetmap.de');
        expect(req.url.path, contains('/routed-car/route/v1/driving/'));
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'routes': [
              {
                'duration': 1500,
                'distance': 18300,
                'geometry': {
                  'coordinates': [
                    [-0.1416, 51.5010],
                    [-0.1200, 51.5080],
                    [-0.0920, 51.5150],
                  ],
                },
              },
            ],
          }),
          200,
        );
      });
      final times = TravelTimes(client, spacing: Duration.zero);
      final r1 = await times.route(TravelMode.car, a, b);
      final r2 = await times.route(TravelMode.car, a, b);
      expect(calls, 1);
      expect(r1, isNotNull);
      expect(r1!.line.length, 3);
      expect(r1.minutes, 25);
      expect(r1.km, 18.3);
      expect(r2!.minutes, 25);
      expect(times.known(TravelMode.car, a, b), 25);
    });

    test('retry requests a fresh route after a missing result', () async {
      var calls = 0;
      final times = TravelTimes(
        MockClient((_) async {
          calls++;
          return http.Response(
            calls == 1 ? '{"code":"NoRoute"}' : '{"code":"Ok","routes":[{"duration":120,"distance":500,"geometry":{"coordinates":[[0,51],[1,52]]}}]}',
            200,
          );
        }),
        spacing: Duration.zero,
      );
      expect(await times.route(TravelMode.car, a, b), isNull);
      expect((await times.route(TravelMode.car, a, b))?.minutes, 2);
      expect(calls, 2);
    });

    test('minutes and minutesToEach batch requests and cache results', () async {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        if (req.url.queryParameters.containsKey('sources') &&
            req.url.queryParameters['destinations'] == '0') {
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'durations': [
                [900],
              ],
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'code': 'Ok',
            'durations': [
              [600, 1800],
            ],
          }),
          200,
        );
      });
      final times = TravelTimes(client, spacing: Duration.zero);
      final list = await times.minutes(TravelMode.bike, [a], b);
      expect(list, [15]);
      final each = await times.minutesToEach(TravelMode.foot, a, [b, (lat: 51.52, lon: -0.08)]);
      expect(each, [10, 30]);
      // Repeated call hits cache.
      final again = await times.minutesToEach(TravelMode.foot, a, [b]);
      expect(again, [10]);
      expect(calls, 2);
    });

    test('throws TravelUnavailable on non-200 or invalid JSON', () async {
      final badStatus = TravelTimes(
        MockClient((_) async => http.Response('err', 503)),
        spacing: Duration.zero,
      );
      expect(badStatus.route(TravelMode.car, a, b), throwsA(isA<TravelUnavailable>()));

      final badJson = TravelTimes(
        MockClient((_) async => http.Response('<html>proxy</html>', 200)),
        spacing: Duration.zero,
      );
      expect(badJson.route(TravelMode.car, a, b), throwsA(isA<TravelUnavailable>()));
    });

    test('minutesText formats short and long durations cleanly', () {
      expect(minutesText(24.6), '25 min');
      expect(minutesText(60), '1 h');
      expect(minutesText(70), '1 h 10 min');
    });
  });

  group('estimateCommute', () {
    test('calculates driving rush-hour range, weekly hours, and monthly fuel', () {
      final m = estimateCommute(
        mode: TravelMode.car,
        oneWayMinutes: 20,
        oneWayKm: 16.09344, // 10 mi
        daysPerWeek: 5,
        pencePerMile: 18,
      );
      expect(m.oneWayMiles, closeTo(10, 0.01));
      expect(m.weeklyHours, closeTo(20 * 2 * 5 / 60, 0.01));
      expect(m.rushHourRange!.low, closeTo(25, 0.01));
      expect(m.rushHourRange!.high, closeTo(29, 0.01));
      expect(m.monthlyFuelGbp, closeTo(77.94, 0.1));
    });

    test('omits rush-hour range and fuel cost for bike and walk', () {
      for (final mode in [TravelMode.bike, TravelMode.foot]) {
        final m = estimateCommute(mode: mode, oneWayMinutes: 30, oneWayKm: 5);
        expect(m.rushHourRange, isNull);
        expect(m.monthlyFuelGbp, isNull);
        expect(m.weeklyHours, closeTo(5, 0.01));
      }
    });
  });

  group('PlaceLookup', () {
    test(
      'resolves exact postcode, outcode, town, Nominatim fallback, and respects forJob priority',
      () async {
        final db = memoryDatabase();
        final client = MockClient((req) async {
          final path = req.url.path;
          if (path == '/robots.txt') return http.Response('User-agent: *\nAllow: /', 200);
          if (req.url.host == 'api.postcodes.io' && path == '/postcodes' && req.method == 'POST') {
            final body = jsonDecode(req.body) as Map<String, Object?>;
            final pcs = (body['postcodes'] as List).cast<String>();
            return http.Response(
              jsonEncode({
                'result': [
                  for (final p in pcs)
                    {
                      'query': p,
                      'result': p == 'SW1A 1AA'
                          ? {
                              'postcode': 'SW1A 1AA',
                              'latitude': 51.5010,
                              'longitude': -0.1416,
                              'admin_district': 'Westminster',
                              'codes': {'admin_district': 'E09000033', 'msoa21': 'E02000984'},
                            }
                          : {
                              'postcode': 'HA6 2RN',
                              'latitude': 51.6130,
                              'longitude': -0.4320,
                              'admin_district': 'Hillingdon',
                              'codes': {'admin_district': 'E09000017', 'msoa21': 'E02000496'},
                            },
                    },
                ],
              }),
              200,
            );
          }
          if (req.url.host == 'api.postcodes.io' && path == '/outcodes/BT1') {
            return http.Response(
              jsonEncode({
                'result': {'outcode': 'BT1', 'latitude': 54.5973, 'longitude': -5.9301},
              }),
              200,
            );
          }
          if (req.url.host == 'api.postcodes.io' && path == '/places') {
            final q = req.url.queryParameters['q'] ?? '';
            if (q == 'Leeds') {
              return http.Response(
                jsonEncode({
                  'result': [
                    {'name_1': 'Leeds', 'latitude': 53.8008, 'longitude': -1.5491},
                  ],
                }),
                200,
              );
            }
            return http.Response(jsonEncode({'result': []}), 200);
          }
          if (req.url.host == 'nominatim.openstreetmap.org') {
            return http.Response(
              jsonEncode([
                {'name': 'Belfast', 'lat': '54.5973', 'lon': '-5.9301'},
              ]),
              200,
            );
          }
          return http.Response('not found', 404);
        });

        final postcodes = Postcodes(db, PoliteFetcher(db, client));
        final lookup = PlaceLookup(postcodes, client);

        final exact = await lookup.whereIs('sw1a1aa');
        expect(exact!.approx, isFalse);
        expect(exact.postcode, 'SW1A 1AA');

        final out = await lookup.whereIs('BT1');
        expect(out!.approx, isTrue);
        expect(out.label, 'BT1');

        final town = await lookup.whereIs('Leeds');
        expect(town!.approx, isTrue);
        expect(town.label, 'Leeds');

        final ni = await lookup.whereIs('Belfast');
        expect(ni!.approx, isTrue);
        expect(ni.label, 'Belfast');

        // Priority: typed postcode > advert postcode > outcode > town.
        final typed = await lookup.forJob(
          location: 'Leeds',
          description: 'Based at HA6 2RN',
          typedPostcode: 'SW1A 1AA',
        );
        expect(typed!.postcode, 'SW1A 1AA');
        expect(typed.approx, isFalse);

        final fromAdvert = await lookup.forJob(location: 'Northwood', description: 'Post code HA6 2RN');
        expect(fromAdvert!.postcode, 'HA6 2RN');
        expect(fromAdvert.approx, isFalse);

        final fromOut = await lookup.forJob(location: 'BT1, Belfast', description: '');
        expect(fromOut!.approx, isTrue);
        expect(fromOut.label, 'BT1');

        final fromTown = await lookup.forJob(location: 'Hybrid, Leeds, UK', description: '');
        expect(fromTown!.approx, isTrue);
        expect(fromTown.label, 'Leeds');
      },
    );
  });

  group('CommuteSettings persistence', () {
    test('defaults ON and survives reopening CareerBook', () async {
      final db = memoryDatabase();
      final book = CareerBook(await Store.open(db));
      expect((await book.commuteSettings()).on, isTrue);

      final saved = CommuteSettings(
        on: false,
        places: const [
          SavedPlace(id: 'home', label: 'Home', lat: 51.5, lon: -0.1, postcode: 'SW1A 1AA'),
          SavedPlace(id: 'partner', label: "Partner's work", lat: 51.6, lon: -0.2),
        ],
        primaryPlaceId: 'home',
        defaultMode: TravelMode.bike,
        daysPerWeek: 4,
        pencePerMile: 22,
      );
      await book.setCommuteSettings(saved);

      final reopened = CareerBook(await Store.open(db));
      final loaded = await reopened.commuteSettings();
      expect(loaded.on, isFalse);
      expect(loaded.places.length, 2);
      expect(loaded.primaryPlace?.label, 'Home');
      expect(loaded.defaultMode, TravelMode.bike);
      expect(loaded.daysPerWeek, 4);
      expect(loaded.pencePerMile, 22);
    });
  });

  group('filterByMaxCommute', () {
    test('keeps all when maxMinutes is null; filters and counts unknown when set', () async {
      final book = CareerBook(await Store.open(memoryDatabase()));
      Future<Job> add(String id) async {
        await book.save(
          book.db.jobListings,
          JobListingsCompanion.insert(
            id: id,
            title: 'Role $id',
            company: const Value('Trust'),
            location: const Value('London'),
            country: const Value('GB'),
            found: '2026-12-19',
          ),
          id,
        );
        return book.job(id);
      }

      final jobs = [await add('a'), await add('b'), await add('c')];
      final mins = {'a': 20.0, 'b': 45.0, 'c': null};
      expect(filterByMaxCommute(jobs, minutesByJobId: mins, maxMinutes: null).matched.length, 3);
      final filtered = filterByMaxCommute(jobs, minutesByJobId: mins, maxMinutes: 30);
      expect(filtered.matched.map((j) => j.id), ['a']);
      expect(filtered.unknown, 1);
    });
  });
}
