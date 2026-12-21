import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:udyoga/db/database.dart';
import 'package:udyoga/domain/approval_inbox.dart';
import 'package:udyoga/domain/book.dart';
import 'package:udyoga/domain/brahma_bridges.dart';
import 'package:udyoga/domain/employer_notes.dart';
import 'package:udyoga/domain/feeds.dart';
import 'package:udyoga/domain/profile.dart';
import 'package:udyoga/domain/search_plans.dart';

import 'support.dart';

const _day = '2026-12-19';
const _now = '2026-12-19T12:00:00Z';

void main() {
  late AppDatabase db;
  late CareerBook book;

  setUp(() async {
    db = memoryDatabase();
    book = CareerBook(await Store.open(db));
  });
  tearDown(() => db.close());

  test('a workplace postcode can be saved, updated and cleared from a fresh database', () async {
    await book.saveWorkplacePostcode('a', 'BT1 1AA');
    await book.saveWorkplacePostcode('b', 'HA6 2RN');
    await book.saveWorkplacePostcode('a', 'SW1A 1AA');
    expect(await db.localSetting(LocalKeys.areaPostcodes), contains('SW1A 1AA'));
    await book.saveWorkplacePostcode('a', '');
    expect(await db.localSetting(LocalKeys.areaPostcodes), '{"b":"HA6 2RN"}');
  });

  test('approval never overwrites a saved advert and distinguishes towns', () async {
    const p = CandidateProfile();
    Posting vacancy(String id, String town, String url) => Posting(
      source: 'dwp',
      sourceId: id,
      title: 'Nurse',
      company: 'Example Trust',
      location: town,
      url: url,
    );
    final first = vacancy('a', 'Leeds', 'https://example.org/1');
    await book.importPostings([first], p, today: _day);
    await book.queueSiteWatchPosting(vacancy('b', 'Belfast', first.url), today: _day);
    final item = (await book.pendingApprovals()).single;
    expect(await book.approvePending(item.id, profile: p, today: _day), isFalse);
    expect((await db.select(db.jobListings).get()).single.location, 'Leeds');
    expect(await book.pendingApprovals(), hasLength(1));
    await book.rejectPending(item.id);
    await book.queueSiteWatchPosting(vacancy('c', 'Belfast', 'https://example.org/2'), today: _day);
    expect(
      await book.approvePending((await book.pendingApprovals()).single.id, profile: p, today: _day),
      isTrue,
    );
    expect(await db.select(db.jobListings).get(), hasLength(2));
  });

  test('schema version is 28 and minSyncSchema is 27', () {
    expect(db.schemaVersion, 28);
    expect(db.minSyncSchema, 27);
    expect(db.syncedTables, contains('bridge_learning_notes'));
    expect(db.syncedTables, contains('bridge_today_summary'));
  });

  test('Nuremberg & Bavaria preset saves and loads cleanly', () async {
    final preset = nurembergBavariaPreset();
    expect(preset.countries, ['DE']);
    expect(preset.places.single.place, 'Nuremberg');
    expect(preset.places.single.commuteTowns, contains('Erlangen'));
    await book.savePlan(preset);
    final loaded = await book.searchPlans();
    expect(loaded.map((p) => p.id), contains(nurembergBavariaPlanId));
  });

  test('approval inbox queues, approves and rejects site-watch and employer notes', () async {
    const posting = Posting(
      source: 'hscjobs',
      sourceId: '101',
      title: 'Waiting List Coordinator',
      company: 'Example Trust',
      location: 'Belfast',
      country: 'GB',
      url: 'https://example.org/jobs/101',
      posted: _day,
    );
    expect(await book.queueSiteWatchPosting(posting, today: _day, rules: ['Band 4']), isTrue);
    expect(await book.queueSiteWatchPosting(posting, today: _day), isFalse, reason: 'already pending');
    expect(await db.select(db.jobListings).get(), isEmpty, reason: 'nothing saved before approval');

    final pending = await book.pendingApprovals();
    expect(pending, hasLength(1));
    expect(pending.single.sourceUrl, 'https://example.org/jobs/101');
    expect(pending.single.sourceDate, _day);

    expect(
      await book.approvePending(
        pending.single.id,
        profile: const CandidateProfile(targets: Targets(exclusions: ['coordinator'])),
        today: _day,
      ),
      isFalse,
    );
    expect(await book.pendingApprovals(), hasLength(1));
    expect(await db.select(db.jobListings).get(), isEmpty);
    expect(
      await book.approvePending(pending.single.id, profile: const CandidateProfile(), today: _day),
      isTrue,
    );
    expect(await db.select(db.jobListings).get(), hasLength(1));
    expect(await book.pendingApprovals(), isEmpty);

    const rejected = Posting(
      source: 'hscjobs',
      sourceId: '102',
      title: 'Temporary Clerk',
      url: 'https://example.org/jobs/102',
    );
    expect(await book.queueSiteWatchPosting(rejected, today: _day), isTrue);
    final rejItem = (await book.pendingApprovals()).single;
    await book.rejectPending(rejItem.id);
    expect(await book.queueSiteWatchPosting(rejected, today: _day), isFalse, reason: 'rejected stays out');

    expect(
      await book.queueEmployerNotes(
        employer: 'Example Trust',
        items: const [NoteDraft(NoteKind.value, 'Focuses on patient safety.')],
        url: 'https://example.org/values',
        today: _day,
      ),
      1,
    );
    final notePending = (await book.pendingApprovals()).single;
    expect(await book.approvePending(notePending.id, profile: const CandidateProfile(), today: _day), isTrue);
    final notes = await book.employerNotes(employer: 'Example Trust');
    expect(notes, hasLength(1));
    expect(notes.single.sourceUrl, 'https://example.org/values');
  });

  test('publishes TodaySummary with no-op skip and approved interview answers to bridge', () async {
    await book.publishTodaySummary(today: _day, now: _now);
    final first = await (db.select(db.bridgeTodaySummary)..where((r) => r.id.equals('udyoga'))).getSingle();
    await book.publishTodaySummary(today: _day, now: '2026-12-19T13:00:00Z');
    final second = await (db.select(db.bridgeTodaySummary)..where((r) => r.id.equals('udyoga'))).getSingle();
    expect(second.hlc, first.hlc, reason: 'unchanged summary skips write');

    await db
        .into(db.bridgeTodaySummary)
        .insert(
          BridgeTodaySummaryCompanion.insert(
            id: 'vidya',
            source: 'vidya',
            day: _day,
            summary: Value(const TodaySummary(headline: '2 quests left').encode()),
            updated: _now,
          ),
        );
    final others = await book.otherAppsToday();
    expect(others.map((o) => o.source), ['vidya']);

    await book.save(
      db.careerInterviewAnswers,
      CareerInterviewAnswersCompanion.insert(
        id: 'ans-1',
        layer: 'past',
        topic: 'wins',
        questionId: 'q1',
        subjectLabel: const Value('Ward Clerk'),
        answer: const Value('Cut booking errors by validating referrals before clinics.'),
        tag: const Value('said'),
        status: const Value('answered'),
        created: _now,
        changed: _now,
      ),
      'ans-1',
    );
    await book.save(
      db.careerInterviewAnswers,
      CareerInterviewAnswersCompanion.insert(
        id: 'ans-2',
        layer: 'past',
        topic: 'wins',
        questionId: 'q2',
        answer: const Value('Unconfirmed suggestion.'),
        tag: const Value('suggested'),
        status: const Value('answered'),
        created: _now,
        changed: _now,
      ),
      'ans-2',
    );
    expect(await book.publishApprovedInterviewAnswers(today: _day, now: _now), 1);
    expect(
      await book.publishApprovedInterviewAnswers(today: _day, now: _now),
      0,
      reason: 'skip unchanged',
    );
    final shared = await db.select(db.bridgeLearningNotes).get();
    expect(shared, hasLength(1));
    expect(shared.single.source, 'udyoga');
    expect(shared.single.title, contains('Ward Clerk'));
  });
}
