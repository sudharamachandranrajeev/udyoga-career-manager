import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:udyoga/db/database.dart';
import 'package:udyoga/domain/job_comparison.dart';
import 'package:udyoga/ui/job_comparison.dart';

import 'app_harness.dart';

void main() {
  test('monthly costs and both work and travel time count, including net losses', () {
    final value = JobValue.calculate(
      net: 3000,
      workHours: 35,
      commuteHours: 5,
      travel: 120,
      parking: 80,
      childcare: 200,
    )!;
    expect(value.left, 2600);
    expect(value.hourly, 15);
    expect(JobValue.calculate(net: 50, travel: 100, workHours: 40)!.left, -50);
    for (final hours in [0.0, -1.0, 169.0, double.infinity, double.nan]) {
      expect(JobValue.calculate(net: 1000, workHours: hours), isNull);
    }
    expect(JobValue.calculate(net: 1000, workHours: 40, childcare: -1), isNull);
  });

  test('group by employer or role, retain interview before rejection, exclude drafts and skips', () {
    JobApplication app(String id, String stage, String company, String title) => JobApplication(
      id: id,
      hlc: '',
      deleted: false,
      title: title,
      company: company,
      location: '',
      url: '',
      stage: stage,
      followUpNote: '',
      reference: '',
      notes: '',
      updated: '2026-12-01',
    );
    JobEvent event(String id, String kind) => JobEvent(
      id: '$id-$kind',
      hlc: '',
      deleted: false,
      applicationId: id,
      at: '2026-12-01',
      kind: kind,
      summary: '',
    );
    final apps = [
      app('1', 'rejected', 'Example Trust', 'Nurse'),
      app('2', 'checks', 'example   trust', 'Clerk'),
      app('3', 'preparing', 'Other', 'Nurse'),
      app('4', 'withdrawn', 'Other', 'Clerk'),
      app('5', 'applied', 'Elsewhere', 'Nurse'),
    ];
    final events = [event('1', 'interview'), event('1', 'interview'), event('4', 'didnt_apply')];
    final employer = applicationResults(apps, events, byRole: false);
    expect(employer, hasLength(2));
    expect(employer.first.sent, 2);
    expect(employer.first.interviews, 1);
    expect(employer.first.offers, 1);
    final role = applicationResults(apps, events, byRole: true);
    expect(role.first.label, 'Nurse');
    expect(role.first.sent, 2);
    expect(role.first.interviews, 1);
    expect(role.first.offers, 0);
  });

  testWidgets('comparison defaults on, recalculates, clears invalid figures and respects settings', (
    tester,
  ) async {
    final h = AppHarness(tester);
    await h.open();
    await h.run(
      home: const Scaffold(body: Column(children: [JobComparisonButton(), JobComparisonSetting()])),
    );
    await h.tap(find.byKey(const Key('jobs.compare')));
    Future<void> enter(int row, String text) async {
      await tester.enterText(find.byKey(ValueKey('compare.0.$row')), text);
      await tester.pump();
    }

    await enter(0, '2600');
    await enter(4, '35');
    await enter(5, '5');
    expect(find.text('15.00'), findsOneWidget);
    await enter(5, '150');
    expect(find.text('15.00'), findsNothing);
    await tester.pageBack();
    await h.settle();
    await h.tap(find.byKey(const Key('settings.jobComparison')));
    expect(find.byKey(const Key('jobs.compare')), findsNothing);
    await h.close();
  });
}
