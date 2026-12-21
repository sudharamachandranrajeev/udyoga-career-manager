import 'package:brahma_core/brahma_core.dart' show Store;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:udyoga/domain/book.dart';
import 'package:udyoga/domain/feeds.dart';
import 'package:udyoga/domain/job_alert_import.dart';
import 'package:udyoga/ui/job_alert_import.dart';

import 'app_harness.dart';
import 'support.dart';

const _alert = '''
From: alerts@example.org
Clerical Officer
https://jobs.hscni.net/Job/102/clerical-officer?tracking=ignored
Another post — https://www.linkedin.com/jobs/view/4100000001/?trk=ignored
https://uk.linkedin.com/jobs/view/4100000001
Manage alerts https://example.org/unsubscribe
''';

void main() {
  test('preview keeps only direct vacancy URLs and title suggestions', () {
    expect(
      directAlertUrl('https://www.jobs.service.gov.uk/jobs/000000000000000000000001?ref=mail'),
      'https://www.jobs.service.gov.uk/jobs/000000000000000000000001',
    );
    final result = previewJobAlert(_alert);
    expect(result.ignored, 2);
    expect(result.jobs, [
      (title: 'Clerical Officer', url: 'https://jobs.hscni.net/Job/102'),
      (title: 'Another post', url: 'https://www.linkedin.com/jobs/view/4100000001/'),
    ]);
    expect(
      directAlertUrl('https://uk.indeed.com/viewjob?jk=abc123&token=x'),
      'https://uk.indeed.com/viewjob?jk=abc123',
    );
    expect(
      directAlertUrl('https://www.civilservicejobs.service.gov.uk/csr/index.cgi?SID=x&jcode=1912345'),
      'https://www.civilservicejobs.service.gov.uk/csr/index.cgi?jcode=1912345',
    );
    expect(
      previewJobAlert('To: someone@example.org\nhttps://findajob.dwp.gov.uk/details/123').jobs.single.title,
      isEmpty,
    );
  });

  test('reject unsafe hosts, malformed identifiers, search and tracking links', () {
    for (final url in [
      'http://jobs.hscni.net/Job/102',
      'https://jobs.hscni.net.invalid/Job/102',
      'https://user@jobs.hscni.net/Job/102',
      'https://jobs.hscni.net:1234/Job/102',
      'https://127.0.0.1/job/999',
      'https://uk.indeed.com/viewjob?jk=abc&jk=def',
      'https://uk.indeed.com/viewjob?jk=%FF',
      'https://www.linkedin.com/jobs/search/',
      'https://tracker.invalid/?next=https://www.linkedin.com/jobs/view/123',
    ]) {
      expect(previewJobAlert(url).jobs, isEmpty, reason: url);
    }
    expect(() => previewJobAlert('a' * (maxAlertCharacters + 1)), throwsFormatException);
    expect(
      () => previewJobAlert(List.generate(51, (i) => 'https://jobs.hscni.net/Job/$i').join('\n')),
      throwsFormatException,
    );
  });

  test('import protects existing jobs, rejects invalid batches and is idempotent', () async {
    const day = '2026-12-20';
    final db = memoryDatabase();
    addTearDown(db.close);
    final book = CareerBook(await Store.open(db));
    final existing = await book.importPostings(
      [
        const Posting(
          source: 'hsc',
          sourceId: '102',
          title: 'Original title',
          url: 'https://jobs.hscni.net/Job/102/clerical-officer',
          description: 'Full advert',
        ),
      ],
      await book.profile(),
      today: day,
    );
    final jobs = previewJobAlert(_alert).jobs;
    await expectLater(
      book.importJobAlert([...jobs, (title: '', url: jobs.last.url)], day: day),
      throwsFormatException,
    );
    expect(await db.select(db.jobListings).get(), hasLength(1));
    expect(await book.importJobAlert(jobs, day: day), 1);
    expect(await book.importJobAlert(jobs, day: day), 0);
    final kept = await book.job(existing.single);
    expect(kept.title, 'Original title');
    expect(kept.description, 'Full advert');
    final imported = (await db.select(db.jobListings).get()).singleWhere((j) => j.source == 'job-alert');
    expect(imported.description, isEmpty);
    expect(imported.url, jobs.last.url);
  });

  testWidgets('only selected links save after review', (tester) async {
    final h = AppHarness(tester)..desktop();
    await h.open();
    await h.run(home: const JobAlertImportPage());
    await tester.enterText(find.byKey(const Key('jobAlert.text')), _alert);
    await h.tapText('Review links');
    expect(find.text('Add selected (0)'), findsOneWidget);
    await h.tap(find.byKey(const Key('jobAlert.check.0')));
    await h.tapText('Add selected (1)');
    expect(find.textContaining('Added 1 to Jobs.'), findsOneWidget);
    final db = h.session.db;
    final rows = await tester.runAsync(() => db.select(db.jobListings).get());
    expect(rows!.single.title, 'Clerical Officer');
    await h.close();
  });
}
