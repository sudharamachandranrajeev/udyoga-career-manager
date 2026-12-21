import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/advert_fetch.dart';

const _enhertsUrl =
    'https://www.enherts-tr.nhs.uk/careers/vacancies/#!/job/UK/Hertfordshire/Northwood/'
    'East_North_Hertfordshire_Teaching_NHS_Trust/Radiotherapy_Department/'
    'Radiotherapy_Department-v8474189?_ts=56408';

const _wrapperHtml = '''
<!doctype html>
<html>
<head><title>Current Vacancies | East and North Hertfordshire Teaching NHS Trust</title></head>
<body>
<section class="standard-content">
  <script
    id="TracFeed"
    async
    src="https://feeds.trac.jobs/js/v4/EmbeddedJobsBoard.js"
    data-JobsBoardID="7"
    data-IncludeCSS="false">
  </script>
</section>
</body>
</html>
''';

const _tracJobHtml = '''
<div id="hj-jobs-board-content">
  <section id="hj-job">
    <div class="hj-job-title">
      <h2>Patient Access Co-ordinator - Radiotherapy</h2>
      <h3 class="hj-grade">NHS AfC: Band 3</h3>
    </div>
    <section id="hj-job-summary">
      <div class="card"><div class="card-body">
        <dl>
          <dt>Main area</dt><dd>Radiotherapy Department</dd>
          <dt>Grade</dt><dd>NHS AfC: Band 3</dd>
          <dt>Contract</dt><dd>Fixed term: 12 months (Secondment cover)</dd>
          <dt>Hours</dt><dd>Full time - 37.5 hours per week</dd>
          <dt>Job ref</dt><dd>361-CAN-8474189</dd>
          <dt>Site</dt><dd>Mount Vernon Cancer Centre</dd>
          <dt>Town</dt><dd>Northwood</dd>
          <dt>Salary</dt><dd>£25,760 - £27,476 per annum, plus 15% High Cost Area Supplement</dd>
          <dt>Closing</dt><dd>29/12/2026 08:00</dd>
        </dl>
      </div></div>
    </section>
    <div class="hj-job-description">
      <h3>Job overview</h3>
      <p>We are recruiting for a Patient Access Co-ordinator to join our Radiotherapy team at Mount Vernon Cancer Centre.</p>
      <h3>Main duties of the job</h3>
      <p>Co-ordinate radiotherapy patient pathways and booking schedules. Please apply online before the closing date.</p>
      <h3>Person specification</h3>
      <p>Essential criteria include NHS administration experience and strong communication skills.</p>
    </div>
  </section>
</div>
''';

void main() {
  group('advert_fetch', () {
    test('an unrelated number in a summary cannot hide a pay band', () {
      const advert = FetchedAdvert(
        url: 'https://jobs.example.org/job/1',
        title: 'Clerk',
        text: '',
        details: ['Band: 3'],
      );
      final summary = advert.withDetails('3 years of experience');
      expect(summary, '3 years of experience\nBand: 3');
      expect(advert.withDetails(summary), summary);
    });

    test('short summaries keep job facts and only plain same-site document links', () {
      final html = _tracJobHtml.replaceFirst('<h3>Job overview</h3>', '''
        <a href="https://jobs.example.org/files/role.pdf">Role</a>
        <a href="https://jobs.example.org/files/role.pdf">Duplicate</a>
        <a href="https://jobs.example.org/private.pdf?token=abc">Signed</a>
        <a href="https://another.example.org/other.doc">Other</a>
        <form><a href="https://jobs.example.org/upload.docx">Upload</a></form>
      ''');
      final advert = extractAdvertFromHtml(html, url: 'https://jobs.example.org/job/1')!;
      final description = advert.withDetails('Summary');
      expect(description, contains('Grade: NHS AfC: Band 3'));
      expect(description, contains('Hours: Full time'));
      expect(description, contains('Contract: Fixed term'));
      expect(advert.details.where((d) => d.startsWith('Document:')), [
        'Document: https://jobs.example.org/files/role.pdf',
      ]);
      expect(advert.withDetails(description), description);
    });

    test('resolves Trac EmbeddedJobsBoard hashbang URL and extracts full posting', () async {
      final requested = <Uri>[];
      final client = MockClient((req) async {
        requested.add(req.url);
        if (req.url.host == 'www.enherts-tr.nhs.uk') {
          return http.Response(_wrapperHtml, 200, headers: {'content-type': 'text/html; charset=utf-8'});
        }
        if (req.url.host == 'feeds.trac.jobs') {
          expect(req.url.path, contains('Radiotherapy_Department-v8474189'));
          expect(req.url.queryParameters['feedid'], '7');
          expect(req.url.queryParameters['SelfServiceRequest'], 'true');
          expect(req.url.queryParameters['_ts'], '56408');
          return http.Response(
            jsonEncode({'content': _tracJobHtml}),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('unexpected', 404);
      });

      final adv = await fetchAdvert(_enhertsUrl, client: client);
      expect(requested.length, 2);
      expect(adv, isNotNull);
      expect(adv!.title, 'Patient Access Co-ordinator - Radiotherapy');
      expect(adv.text, contains('Mount Vernon Cancer Centre'));
      expect(adv.text, contains('Main duties of the job'));

      final p = adv.posting;
      expect(p, isNotNull);
      expect(p!.title, 'Patient Access Co-ordinator - Radiotherapy');
      expect(p.company, 'East North Hertfordshire Teaching NHS Trust');
      expect(p.location, contains('Mount Vernon Cancer Centre'));
      expect(p.location, contains('Northwood'));
      expect(p.salaryMin, 25760);
      expect(p.salaryMax, 27476);
      expect(p.closing, '2026-12-29');
      expect(p.url, _enhertsUrl);
      expect(p.description, contains('Radiotherapy'));
    });

    test('tracEmbedRequest rejects untrusted feed origins', () {
      const evilWrapper = '''
        <script id="TracFeed" src="https://evil.example.com/EmbeddedJobsBoard.js" data-JobsBoardID="7"></script>
      ''';
      expect(tracEmbedRequest(_enhertsUrl, evilWrapper), isNull);
    });

    test('extracts schema.org JobPosting directly from HTML', () {
      const ldHtml = '''
      <!doctype html><html><head>
      <script type="application/ld+json">
      {
        "@context": "https://schema.org",
        "@type": "JobPosting",
        "title": "Service Desk Analyst",
        "description": "<p>Support hospital systems.</p>",
        "datePosted": "2026-12-01",
        "validThrough": "2026-12-30",
        "hiringOrganization": {"@type": "Organization", "name": "Example Trust"},
        "jobLocation": {"@type": "Place", "address": {"addressLocality": "London", "addressCountry": "GB"}}
      }
      </script>
      </head><body><h1>Service Desk Analyst</h1></body></html>
      ''';
      final adv = extractAdvertFromHtml(ldHtml, url: 'https://example.nhs.uk/jobs/123');
      expect(adv, isNotNull);
      expect(adv!.posting, isNotNull);
      expect(adv.posting!.title, 'Service Desk Analyst');
      expect(adv.posting!.company, 'Example Trust');
      expect(adv.posting!.closing, '2026-12-30');
    });

    test('extracts plain text HTML advert without JSON-LD when it reads like an advert', () {
      const plainHtml = '''
      <!doctype html><html><head><title>Operations Coordinator</title></head>
      <body><main>
        <h1>Operations Coordinator</h1>
        <p>Full-time, permanent role. Salary £32,000 per annum. Closing date: 2026-12-28.</p>
        <p>Job description: coordinate scheduling and clinic operations across sites.</p>
        <p>Person specification: experience with healthcare administration and spreadsheets.</p>
        <p>How to apply: submit your application online.</p>
      </main></body></html>
      ''';
      final adv = extractAdvertFromHtml(plainHtml, url: 'https://example.org/careers/ops-1');
      expect(adv, isNotNull);
      expect(adv!.posting, isNull);
      expect(adv.title, 'Operations Coordinator');
      expect(adv.text, contains('£32,000 per annum'));
    });

    test('returns null for thin JS shell and Cloudflare challenge pages', () async {
      final client = MockClient((req) async {
        if (req.url.path.contains('challenge')) {
          return http.Response(
            '<html><head><title>Just a moment...</title></head><body>_cf_chl_opt</body></html>',
            200,
          );
        }
        return http.Response('<html><body><div id="root">Loading...</div></body></html>', 200);
      });
      expect(await fetchAdvert('https://example.org/challenge', client: client), isNull);
      expect(await fetchAdvert('https://example.org/spa', client: client), isNull);
    });

    test('refuses fetchDenied boards and private/local hosts without making HTTP requests', () async {
      final client = MockClient((req) async => fail('Must not request ${req.url}'));
      for (final u in [
        'https://www.linkedin.com/jobs/view/123456/',
        'https://uk.indeed.com/viewjob?jk=abc123',
        'http://localhost:8080/job/1',
        'http://localhost./job/1',
        'http://127.0.0.1/job/1',
        'http://127.1/job/1',
        'http://0177.0.0.1/job/1',
        'http://0x7f.0.0.1/job/1',
        'http://user:pass@example.org/job/1',
        'http://192.168.1.10/job/1',
        'http://10.0.0.5/job/1',
        'http://100.64.0.1/job/1',
        'http://[::1]/job/1',
        'http://[::ffff:127.0.0.1]/job/1',
        'http://[fe80::1]/job/1',
        'http://[fe80::1%25eth0]/job/1',
        'file:///etc/passwd',
      ]) {
        expect(await fetchAdvert(u, client: client), isNull, reason: u);
      }
    });

    test('blocks redirects to private IPs and fetchDenied hosts, follows safe redirects', () async {
      final client = MockClient((req) async {
        if (req.url.path == '/redir-private') {
          return http.Response('', 302, headers: {'location': 'http://127.0.0.1:9000/secret'});
        }
        if (req.url.path == '/redir-denied') {
          return http.Response('', 302, headers: {'location': 'https://www.linkedin.com/jobs/view/123/'});
        }
        if (req.url.path == '/redir-ok') {
          return http.Response('', 302, headers: {'location': '/final-job'});
        }
        if (req.url.path == '/final-job') {
          return http.Response(
            '<html><body><main><h1>Band 4 Coordinator</h1>'
            '<p>Full-time permanent role. Salary £29,000 per annum. Closing date: 2026-12-30.</p>'
            '<p>Job description: support clinic coordination.</p>'
            '<p>Person specification: strong admin skills.</p>'
            '<p>Apply online.</p></main></body></html>',
            200,
          );
        }
        return http.Response('blocked destination reached', 200);
      });

      expect(await fetchAdvert('https://example.org/redir-private', client: client), isNull);
      expect(await fetchAdvert('https://example.org/redir-denied', client: client), isNull);
      final ok = await fetchAdvert('https://example.org/redir-ok', client: client);
      expect(ok, isNotNull);
      expect(ok!.title, 'Band 4 Coordinator');
    });

    test('blocks hostnames whose DNS resolves to private IPs', () async {
      final client = MockClient((req) async => fail('Must not request ${req.url}'));
      final adv = await fetchAdvert(
        'https://rebind.example.org/job/1',
        client: client,
        lookup: (_) async => [InternetAddress('10.0.0.5')],
      );
      expect(adv, isNull);
    });

    test('tracEmbedRequest rejects scheme-relative //! fragments', () {
      const evilFrag = 'https://www.enherts-tr.nhs.uk/careers/vacancies/!///evil.example.com/job/v12345';
      expect(tracEmbedRequest(evilFrag, _wrapperHtml), isNull);
    });

    test('extractAdvertFromHtml preserves authoritative JSON-LD employer over fallback', () {
      const ldHtml = '''
      <script type="application/ld+json">
      {"@context":"https://schema.org","@type":"JobPosting","title":"Analyst",
       "description":"Data role.","hiringOrganization":{"@type":"Organization","name":"Real Trust"}}
      </script>
      ''';
      final adv = extractAdvertFromHtml(
        ldHtml,
        url: 'https://example.nhs.uk/jobs/1',
        fallbackEmployer: 'Careers',
      );
      expect(adv?.posting?.company, 'Real Trust');
    });

    test('invalid UK calendar dates in Trac markup are ignored', () {
      const badDateHtml = '''
      <section id="hj-job">
        <div class="hj-job-title"><h2>Clerk</h2></div>
        <dl>
          <dt>Salary</dt><dd>£25,000 per annum</dd>
          <dt>Closing</dt><dd>99/99/2026</dd>
        </dl>
        <p>Full-time permanent role. Job description and person specification. Apply online.</p>
      </section>
      ''';
      final adv = extractAdvertFromHtml(badDateHtml, url: 'https://example.nhs.uk/jobs/9');
      expect(adv?.posting?.closing, isNull);
    });
  });
}
