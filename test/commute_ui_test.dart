import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/app/providers.dart';
import 'package:udyoga/app/settings_page.dart';
import 'package:udyoga/domain/feeds.dart';
import 'package:udyoga/domain/profile.dart';
import 'package:udyoga/domain/travel.dart';
import 'package:udyoga/ui/job_page.dart';
import 'package:udyoga/ui/jobs_page.dart';

import 'app_harness.dart';

void main() {
  http.Client mockCommuteClient() => MockClient((req) async {
    if (req.url.path == '/robots.txt') return http.Response('User-agent: *\nAllow: /', 200);
    if (req.url.host == 'api.postcodes.io' && req.url.path == '/postcodes' && req.method == 'POST') {
      final body = jsonDecode(req.body) as Map<String, Object?>;
      final pcs = (body['postcodes'] as List).cast<String>();
      return http.Response(
        jsonEncode({
          'result': [
            for (final p in pcs)
              {
                'query': p,
                'result': p == 'HA6 2RN'
                    ? {
                        'postcode': 'HA6 2RN',
                        'latitude': 51.6130,
                        'longitude': -0.4320,
                        'admin_district': 'Hillingdon',
                        'codes': {'admin_district': 'E09000017', 'msoa21': 'E02000496'},
                      }
                    : {
                        'postcode': 'SW1A 1AA',
                        'latitude': 51.5010,
                        'longitude': -0.1416,
                        'admin_district': 'Westminster',
                        'codes': {'admin_district': 'E09000033', 'msoa21': 'E02000984'},
                      },
              },
          ],
        }),
        200,
      );
    }
    if (req.url.host == 'routing.openstreetmap.de' && req.url.path.contains('/route/v1/')) {
      return http.Response(
        jsonEncode({
          'code': 'Ok',
          'routes': [
            {
              'duration': 1440, // 24 min
              'distance': 18300, // 18.3 km
              'geometry': {
                'coordinates': [
                  [-0.1416, 51.5010],
                  [-0.4320, 51.6130],
                ],
              },
            },
          ],
        }),
        200,
      );
    }
    if (req.url.host == 'routing.openstreetmap.de' && req.url.path.contains('/table/v1/')) {
      return http.Response(
        jsonEncode({
          'code': 'Ok',
          'durations': [
            [1200, 3000], // 20 min, 50 min
          ],
        }),
        200,
      );
    }
    return http.Response('{}', 200);
  });

  testWidgets('Settings shows Commute map ON by default and persists toggle + saved place removal', (
    tester,
  ) async {
    final h = AppHarness(tester);
    await h.open(
      seed: (book) async {
        await book.setCommuteSettings(
          const CommuteSettings(
            places: [SavedPlace(id: 'home', label: 'Home', lat: 51.5010, lon: -0.1416, postcode: 'SW1A 1AA')],
            primaryPlaceId: 'home',
          ),
        );
      },
    );
    await h.run(home: const SettingsPage(), client: mockCommuteClient());
    await tester.pumpAndSettle();

    final toggle = find.byKey(const ValueKey('settings.commuteOn'));
    expect(toggle, findsOneWidget);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(find.text('Home'), findsOneWidget);

    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect((await h.book.commuteSettings()).on, isFalse);

    final removeBtn = find.byTooltip('Remove Home');
    await tester.ensureVisible(removeBtn);
    await tester.pumpAndSettle();
    await tester.tap(removeBtn);
    await tester.pumpAndSettle();
    expect((await h.book.commuteSettings()).places, isEmpty);
  });

  testWidgets('opening a job before adding a home does not send a workplace lookup', (tester) async {
    final h = AppHarness(tester);
    late String id;
    await h.open(
      seed: (book) async {
        id = (await book.importPostings(
          [
            const Posting(
              source: 'manual',
              sourceId: 'no-home',
              title: 'Nurse',
              location: 'An example address HA6 2RN',
              country: 'GB',
            ),
          ],
          const CandidateProfile(),
          today: '2026-12-19',
        )).single;
      },
    );
    final hosts = <String>[];
    final client = MockClient((req) async {
      hosts.add(req.url.host);
      return http.Response('{}', 200);
    });
    await h.run(home: JobPage(id), client: client);
    await h.settle();
    expect(find.text('Add home location'), findsOneWidget);
    expect(hosts.where((host) => host.contains('postcodes.io') || host.contains('openstreetmap')), isEmpty);
    await h.close();
  });

  testWidgets('JobPage renders CommuteCard metrics and respects toggle OFF', (tester) async {
    late String jobId;
    final h = AppHarness(tester);
    await h.open(
      seed: (book) async {
        await book.saveProfile(const CandidateProfile(name: 'Test User', country: 'GB'));
        await book.setCommuteSettings(
          const CommuteSettings(
            on: true,
            places: [SavedPlace(id: 'home', label: 'Home', lat: 51.5010, lon: -0.1416, postcode: 'SW1A 1AA')],
            primaryPlaceId: 'home',
            daysPerWeek: 5,
            pencePerMile: 18,
          ),
        );
        final added = await book.importPostings(
          [
            const Posting(
              source: 'manual',
              sourceId: 'job-1',
              title: 'Radiotherapy Coordinator',
              company: 'Example NHS Trust',
              location: 'Northwood HA6 2RN',
              country: 'GB',
              description: 'Role at Mount Vernon.',
            ),
          ],
          const CandidateProfile(name: 'Test User', country: 'GB'),
          today: '2026-12-19',
        );
        jobId = added.single;
      },
    );
    final overrides = [
      travelTimesProvider.overrideWithValue(TravelTimes(mockCommuteClient(), spacing: Duration.zero)),
    ];
    await h.run(home: JobPage(jobId), client: mockCommuteClient(), overrides: overrides);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('commute-card')), findsOneWidget);
    expect(find.textContaining('24 min'), findsOneWidget);
    expect(find.textContaining('11.4 mi'), findsOneWidget);
    expect(find.textContaining('Peak / rush-hour estimate:'), findsOneWidget);
    expect(find.textContaining('Weekly commute (5 days):'), findsOneWidget);
    expect(find.textContaining('Estimated fuel:'), findsOneWidget);

    await tester.runAsync(() => h.book.setCommuteSettings(const CommuteSettings(on: false)));
    ProviderScope.containerOf(tester.element(find.byType(JobPage))).invalidate(commuteSettingsProvider);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('commute-card')), findsNothing);
  });

  testWidgets('JobsPage Max commute filter chip filters jobs by travel time', (tester) async {
    final h = AppHarness(tester);
    await h.open(
      seed: (book) async {
        const p = CandidateProfile(name: 'Test User', country: 'GB');
        await book.saveProfile(p);
        await book.setCommuteSettings(
          const CommuteSettings(
            on: true,
            places: [SavedPlace(id: 'home', label: 'Home', lat: 51.5010, lon: -0.1416, postcode: 'SW1A 1AA')],
            primaryPlaceId: 'home',
          ),
        );
        await book.importPostings(
          const [
            Posting(
              source: 'manual',
              sourceId: 'near-job',
              title: 'Near Job',
              company: 'Trust A',
              location: 'Westminster SW1A 1AA',
              country: 'GB',
              description: 'Close role',
            ),
            Posting(
              source: 'manual',
              sourceId: 'far-job',
              title: 'Far Job',
              company: 'Trust B',
              location: 'Northwood HA6 2RN',
              country: 'GB',
              description: 'Further role',
            ),
          ],
          p,
          today: '2026-12-19',
        );
      },
    );
    await h.run(
      home: const JobsPage(),
      client: mockCommuteClient(),
      overrides: [
        travelTimesProvider.overrideWithValue(TravelTimes(mockCommuteClient(), spacing: Duration.zero)),
      ],
    );
    await tester.pumpAndSettle();

    expect(find.text('Near Job'), findsOneWidget);
    expect(find.text('Far Job'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('jobs-max-commute')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('jobs-max-commute')));
    await tester.pumpAndSettle();
    expect(find.textContaining('workplace postcodes with postcodes.io'), findsOneWidget);
    expect(find.textContaining('your starting point and matching workplaces'), findsOneWidget);
    expect(find.textContaining('routing.openstreetmap.de'), findsOneWidget);
    await tester.ensureVisible(find.text('30 min'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('30 min'));
    await tester.pump();
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();

    expect(find.text('Near Job'), findsOneWidget);
    expect(find.text('Far Job'), findsNothing);
  });
}
