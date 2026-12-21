import 'dart:convert';

import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/book.dart';
import 'package:udyoga/domain/feeds.dart';
import 'package:udyoga/domain/refresh.dart';
import 'package:udyoga/domain/search_coverage.dart';
import 'package:udyoga/domain/search_plans.dart';
import 'package:udyoga/ui/search_coverage.dart';

import 'app_harness.dart';
import 'support.dart';

void main() {
  const q = FeedQuery(terms: ['nurse'], country: 'GB');
  http.Response adPage(int start, int count, int total) => http.Response(
    jsonEncode({
      'count': total,
      'results': [
        for (var i = start; i < start + count; i++) {'id': '$i', 'title': 'Nurse $i'},
      ],
    }),
    200,
  );

  test('Adzuna follows pages up to the reported count and deduplicates overlapping rows', () async {
    final requests = <String>[];
    final feed = AdzunaFeed(
      MockClient((req) async {
        requests.add(req.url.pathSegments.last);
        return requests.length == 1 ? adPage(0, 30, 31) : adPage(29, 2, 31);
      }),
      appId: 'x',
      appKey: 'x',
    );
    final result = await feed.readPages(q);
    expect(requests, ['1', '2']);
    expect(result.total, 31);
    expect(result.jobs, hasLength(31));
    expect(result.problem, isEmpty);
  });

  test('paged searches bypass single-page validators to see later changes', () async {
    var reads = 0;
    final conditional = MockClient((_) async => http.Response('', 304));
    final paced = MockClient((req) async {
      if (req.url.pathSegments.last == '1') return adPage(0, 30, 31);
      return adPage(30 + reads++, 1, 31);
    });
    final feed = allFeeds(
      conditional,
      const FeedKeys(adzunaId: 'x', adzunaKey: 'x'),
      pagedClient: paced,
    ).whereType<AdzunaFeed>().single;
    expect((await feed.search(q)).last.title, 'Nurse 30');
    expect((await feed.search(q)).last.title, 'Nurse 31');
  });

  test('a short page below the site total is labelled partial', () async {
    final feed = AdzunaFeed(MockClient((_) async => adPage(0, 2, 20)), appId: 'x', appKey: 'x');
    final result = await feed.readPages(q);
    expect(result.jobs, hasLength(2));
    expect(result.problem, contains('incomplete'));
  });

  test('unknown errors never expose request details to history', () {
    expect(feedProblem(Exception('https://example.invalid/?key=private-placeholder')), 'search failed');
  });

  test('Reed changes offsets, retains the first page on failure and reports it', () async {
    final feed = ReedFeed(
      MockClient((req) async {
        if (req.url.queryParameters['resultsToSkip'] == '40') return http.Response('', 503);
        return http.Response(
          jsonEncode({
            'totalResults': 48,
            'results': [
              for (var i = 0; i < 40; i++) {'jobId': i, 'jobTitle': 'Nurse'},
            ],
          }),
          200,
        );
      }),
      key: 'x',
    );
    final result = await feed.readPages(q);
    expect(result.jobs, hasLength(40));
    expect(result.problem, contains('503'));
  });

  test('unchanged first term does not prevent reading the next term', () async {
    final feed = AdzunaFeed(
      MockClient(
        (req) async => req.url.queryParameters['what'] == 'nurse' ? http.Response('', 304) : adPage(1, 1, 1),
      ),
      appId: 'x',
      appKey: 'x',
    );
    final result = await feed.readPages(q.withTerms(['nurse', 'clinical']));
    expect(result.unchanged, 1);
    expect(result.total, isNull);
    expect(result.jobs, hasLength(1));
  });

  test('an unchanged repeated page stops early instead of padding the count', () async {
    var calls = 0;
    final feed = AdzunaFeed(
      MockClient((req) async {
        calls++;
        return adPage(0, 30, 98);
      }),
      appId: 'x',
      appKey: 'x',
    );
    final result = await feed.readPages(q);
    expect(calls, 2);
    expect(result.jobs, hasLength(30));
    expect(result.problem, contains('repeated'));
    expect(result.total, 98);
  });

  test('refresh persists real plan checks, failed and unknown totals, and respects off', () async {
    final book = CareerBook(await Store.open(memoryDatabase()));
    addTearDown(book.db.close);
    await book.saveProfile(sampleProfile);
    await book.savePlan(const SearchPlan(id: 'uk', name: 'UK', roles: ['nurse'], countries: ['GB']));
    final client = MockClient(
      (req) async => switch (req.url.host) {
        'api.adzuna.com' => adPage(1, 1, 1),
        'www.jobs.nhs.uk' => http.Response('<nhsJobs/>', 200),
        _ => http.Response('', 403),
      },
    );
    final refresher = Refresher(
      book,
      client,
      feeds: [
        AdzunaFeed(client, appId: 'x', appKey: 'x'),
        ReedFeed(client, key: 'x'),
        NhsJobsFeed(client),
      ],
    );
    await refresher.run(today: '2026-12-20', onlyPlans: {'uk'});
    final rows = await CareerBook(book.store).coverageFor('uk');
    expect(rows['adzuna']!.found, greaterThan(0));
    expect(rows['adzuna']!.counts, contains('100%'));
    expect(rows['reed']!.problem, contains('rejected'));
    expect(rows['nhs']!.counts, contains('unknown'));
    expect(await book.coverageFor('other'), isEmpty);
    await book.db.setLocalSetting(searchCoverageKey, 'off');
    await book.recordCoverage('uk', {}, {});
    expect((await book.coverageFor('uk')).keys, contains('adzuna'));
  });

  testWidgets('coverage expands, reports errors, and hides when disabled', (tester) async {
    final h = AppHarness(tester);
    await h.open(
      seed: (book) => book.recordCoverage(
        'default',
        {
          'example': FeedCoverage('Example feed', DateTime.utc(2026, 12, 20))
            ..failed(FeedException('error 503')),
        },
        {'example'},
      ),
    );
    await h.run(home: const Scaffold(body: ListViewForCoverage()));
    await h.tap(find.byKey(const Key('jobs.searchCoverage')));
    expect(find.text('Example feed'), findsOneWidget);
    expect(find.text('Retry plan'), findsOneWidget);
    expect(find.text('error 503'), findsOneWidget);
    await h.tap(find.byKey(const Key('settings.searchCoverage')));
    expect(find.byKey(const Key('jobs.searchCoverage')), findsNothing);
    expect(await h.book.coverageEnabled(), isFalse);
    await h.close();
  });
}

class ListViewForCoverage extends StatelessWidget {
  const ListViewForCoverage({super.key});

  @override
  Widget build(BuildContext context) => ListView(
    children: const [
      SearchCoverageSetting(),
      SearchCoverage([SearchPlan.byDefault]),
    ],
  );
}
