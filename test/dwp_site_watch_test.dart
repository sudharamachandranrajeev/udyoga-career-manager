import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/site_watch.dart';

import 'support.dart';

const _watch = SiteWatchRule(id: 'one', site: 'dwp', name: 'Private watch', words: ['nurse']);

String _page(int index, {int? total = 4}) {
  final id = index.toString().padLeft(24, '0');
  return '''
    <main>
      ${total == null ? '' : '<p>Showing results $index to $index of $total</p>'}
      <hr>
      <div><a href="/jobs/$id?tracking=1">Clinic Nurse</a>
        <p>Sample Trust - Leeds</p>
        <p>£21.25 an hour</p>
        <div><span>Permanent</span> <span>Full time</span></div>
        <p>Join our new team.</p>
        <a href="/jobs/$id">Read more</a>
        <div>Added on 7 Dec 2026</div>
        <a href="/login">Save to favourites</a>
      </div>
      <hr>
      <a href="https://other.example/jobs/abcdeabcdeabcdeabcdeabcd">Fake job</a>
      <a href="https://other.example">Next page</a>
    </main>''';
}

void main() {
  test('DWP extracts the official vacancy once and drops tracking and unrelated links', () {
    final job = watchSites['dwp']!.parse(_page(1)).single;
    expect(job.title, 'Clinic Nurse');
    expect(job.employer, 'Sample Trust');
    expect(job.location, 'Leeds');
    expect(job.url, 'https://www.jobs.service.gov.uk/jobs/000000000000000000000001');
    expect(job.posted, '2026-12-07');
    expect(job.contract, 'Permanent · Full time');
    expect(job.salaryText, '£21.25 an hour');
    expect(job.salaryMin, isNull);
    expect(job.details, contains('Join our new team.'));
    expect(job.details, isNot(contains('favourites')));
  });

  Future<SiteWatchResult> run(String Function(int) fixture, {bool forbid = false}) async {
    final db = memoryDatabase();
    addTearDown(db.close);
    var now = DateTime(2026, 12, 20);
    final client = MockClient((req) async {
      expect(req.url.host, 'www.jobs.service.gov.uk');
      if (req.url.path == '/robots.txt') {
        return http.Response('User-agent: *\n${forbid ? "Disallow: /jobs" : "Allow: /"}', 200);
      }
      expect(forbid, isFalse);
      expect(req.url.path, '/jobs/search');
      expect(req.url.queryParameters.keys, ['pageNumber']);
      final page = int.parse(req.url.queryParameters['pageNumber']!);
      expect(page, inInclusiveRange(1, DwpJobsSite.pages));
      final body = fixture(page);
      return http.Response(body, body.isEmpty ? 503 : 200);
    });
    return SiteWatch(db, client, clock: () => now = now.add(const Duration(seconds: 15))).run([_watch]);
  }

  test('DWP refreshes the first page, resumes older pages after failure and wraps at the end', () async {
    final db = memoryDatabase();
    addTearDown(db.close);
    var now = DateTime(2026, 12, 20);
    final requests = <int>[];
    var failThird = true;
    final client = MockClient((req) async {
      if (req.url.path == '/robots.txt') return http.Response('', 404);
      final page = int.parse(req.url.queryParameters['pageNumber']!);
      requests.add(page);
      if (page == 3 && failThird) {
        failThird = false;
        return http.Response('', 503);
      }
      return http.Response(_page(page, total: 5), 200);
    });
    Future<SiteWatchResult> refresh() =>
        SiteWatch(db, client, clock: () => now = now.add(const Duration(seconds: 15))).run([_watch]);
    final failed = await refresh();
    expect(failed.listed, 2);
    expect(failed.problems.single, contains('page 3'));
    final resumed = await refresh();
    expect(resumed.coverage.single, contains('Pages 1, 3, 4'));
    expect((await refresh()).listed, 2);
    expect((await refresh()).listed, 3);
    expect(requests, [1, 2, 3, 1, 3, 4, 1, 5, 1, 2, 3]);
    final limited = await refresh();
    expect(limited.listed, 1);
    expect(limited.problems.single, contains('daily cap'));
    expect(requests.length, 12);
  });

  test('DWP starts with the first three pages and labels incomplete counts', () async {
    final result = await run((n) => _page(n));
    expect(result.listed, 3);
    expect(result.postings, hasLength(3));
    expect(result.problems, isEmpty);
    expect(result.coverage.single, contains('3 of 4'));
  });

  test('DWP stops after the advertised total and reports an unknown total honestly', () async {
    final complete = await run((n) => _page(n, total: 2));
    expect(complete.listed, 2);
    expect(complete.coverage, isEmpty);
    final unknown = await run((n) => _page(n, total: null));
    expect(unknown.coverage.single, contains('total unknown'));
  });

  test('DWP preserves page one after page two fails or repeats', () async {
    for (final next in ['', _page(1)]) {
      final result = await run((n) => n == 1 ? _page(n) : next);
      expect(result.listed, 1);
      expect(result.problems.single, contains('page 2'));
      expect(result.coverage.single, contains('1 of 4'));
    }
  });

  test('DWP respects robots.txt', () async {
    final result = await run((_) => fail('Unexpected request'), forbid: true);
    expect(result.failed, 1);
    expect(result.problems.single, contains('robots.txt'));
  });
}
