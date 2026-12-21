import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:udyoga/domain/site_watch.dart';

import 'support.dart';

const _guid = '11111111-2222-3333-4444-555555555555';
const _page =
    '''
<main><h2><a href="vacancies-details.aspx?ID=$_guid&amp;campaign=tracking">IRC905001 - Community Nurse</a></h2>
<p><b>REF:</b> IRC905001</p>
<p><b>DEPARTMENT:</b> Example Health &amp; Care</p>
<p>SALARY: £41,200 – £48,400 (under review)</p>
<p>LOCATION: Belfast, BT1 1AA</p>
<p>Closing Date: Friday 08 January 2027</p>
<h2>Quick Links</h2>
<a href="vacancies-details.aspx?ID=$_guid">IRC905001 - Community Nurse</a></main>
''';

void main() {
  const site = NorthernIrelandCivilServiceSite();
  test('NICS accepts official links only and reads the labelled data once', () {
    final job = site.parse(_page).single;
    expect(job.title, 'Community Nurse');
    expect(job.id, 'IRC905001');
    expect(job.employer, 'Example Health & Care');
    expect(job.location, 'Belfast, BT1 1AA');
    expect(job.closing, '2027-01-08');
    expect((job.salaryMin, job.salaryMax), (41200, 48400));
    expect(job.url, 'https://irecruit-ext.hrconnect.nigov.net/jobs/vacancies-details.aspx?ID=$_guid');
    expect(
      site.parse(
        _page.replaceAll('vacancies-details.aspx', 'https://example.org/jobs/vacancies-details.aspx'),
      ),
      isEmpty,
    );
    expect(site.parse(_page.replaceAll(_guid, 'no-id')), isEmpty);
    expect(site.parse(_page.replaceFirst('IRC905001', 'IRC905999')), isEmpty);
  });
  test('NICS checks once per site, filters locally and does not post rule data', () async {
    final db = memoryDatabase();
    addTearDown(db.close);
    final paths = <String>[];
    final client = MockClient((req) async {
      paths.add(req.url.path);
      expect(req.url.query, isEmpty);
      expect(req.method, 'GET');
      return req.url.path == '/robots.txt'
          ? http.Response('', 404)
          : http.Response.bytes(utf8.encode(_page), 200);
    });
    final result = await SiteWatch(db, client).run(const [
      SiteWatchRule(id: '1', name: 'Local matches', site: 'nics', words: ['nurse'], places: ['Belfast']),
      SiteWatchRule(id: '2', name: 'Other matches', site: 'nics', places: ['Armagh']),
    ]);
    expect(paths, ['/robots.txt', '/jobs/vacancies.aspx']);
    expect(result.postings.single.source, 'nics');
    expect(result.rulesFor['nics:IRC905001'], ['Local matches']);
  });
}
