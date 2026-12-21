import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:udyoga/domain/board_links.dart';
import 'package:udyoga/domain/job_alert_import.dart';
import 'package:udyoga/ui/site_page.dart';

import 'app_harness.dart';

void main() {
  const page = 'https://uk.indeed.com/jobs?q=clerk';
  const data = {
    'url': page,
    'links': [
      {'href': 'https://uk.indeed.com/viewjob?jk=ABC1&ref=mail', 'text': 'Clerk'},
      {'href': 'https://uk.indeed.com/viewjob?jk=ABC1', 'text': 'Duplicate'},
      {'href': 'https://uk.indeed.com/account', 'text': 'Identity'},
      {'href': 'https://www.linkedin.com/jobs/view/123456/', 'text': 'Other board'},
    ],
  };
  test('only canonical direct same-board vacancies, no mixed navigation', () {
    expect(boardPreview(page, data).jobs, [(title: 'Clerk', url: 'https://uk.indeed.com/viewjob?jk=ABC1')]);
    expect(() => boardPreview('$page&next=1', data), throwsFormatException);
    for (final u in [
      'https://uk.indeed.com/login',
      'https://uk.indeed.com.fake.org/jobs',
      'http://uk.indeed.com/jobs',
    ]) {
      expect(supportedBoard(u), isFalse);
    }
    final many = boardPreview(page, {
      'url': page,
      'links': [
        for (var i = 0; i < 55; i++) {'href': 'https://uk.indeed.com/viewjob?jk=k$i', 'text': 'Role $i'},
      ],
    });
    expect(many.limited, isTrue);
    expect(many.jobs, hasLength(50));
  });
  test('only detail pages with a board-specific job number are importable', () {
    for (final path in [
      'www.reed.co.uk/jobs/part-time-jobs-in-sw1a',
      'www.totaljobs.com/jobs/it/in-sw1',
      'www.nijobs.com/jobs/it/in-bt1',
      'www.cv-library.co.uk/jobs-in-sw1',
    ]) {
      expect(directAlertUrl('https://$path'), isNull);
    }
    for (final path in [
      'www.reed.co.uk/jobs/clerk/123456',
      'www.totaljobs.com/job/clerk/example-job12345',
      'www.nijobs.com/job/clerk/example-job54321',
      'www.cv-library.co.uk/job/12345/Clerk',
    ]) {
      expect(directAlertUrl('https://$path?source=alert'), 'https://$path');
    }
  });

  test('NICS, Glassdoor and academic job links drop tracking data', () {
    for (final url in [
      'https://irecruit-ext.hrconnect.nigov.net/jobs/vacancies-details.aspx?ID=12345678-aaaa-bbbb-cccc-123456789abc&ref=mail',
      'https://www.glassdoor.co.uk/job-listing/title-example?jl=123456789&ref=mail',
      'https://www.jobs.ac.uk/job/ABC123/research-assistant?ref=mail',
    ]) {
      final direct = directAlertUrl(url);
      expect(direct, isNotNull);
      expect(direct, isNot(contains('ref=mail')));
      expect(directAlertUrl(direct!), direct);
    }
  });
  testWidgets('open search results require explicit review and selection before saving', (tester) async {
    final h = AppHarness(tester)..desktop();
    await h.open();
    await h.run();
    h.browser.nativeUrl = page;
    h.browser.reads[boardLinksScript] = data;
    unawaited(openSite(tester.element(find.byType(Scaffold).first), url: page, title: 'Search'));
    await h.settle();
    expect(h.browser.scripts, isNot(contains(boardLinksScript)));
    await h.tap(find.byKey(const ValueKey('site.more')));
    await h.tap(find.byKey(const ValueKey('site.jobLinks')));
    expect(find.text('Add selected (0)'), findsOneWidget);
    expect(await tester.runAsync(() => h.book.db.select(h.book.db.jobListings).get()), isEmpty);
    await h.tap(find.byKey(const ValueKey('jobAlert.check.0')));
    await h.tap(find.text('Add selected (1)'));
    final jobs = await tester.runAsync(() => h.book.db.select(h.book.db.jobListings).get());
    expect(jobs!.single.title, 'Clerk');
    expect(jobs.single.url, 'https://uk.indeed.com/viewjob?jk=ABC1');
    await h.close();
  });
}
