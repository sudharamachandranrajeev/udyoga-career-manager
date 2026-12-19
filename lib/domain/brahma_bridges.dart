/// Shared Brahma bridges for Udyoga (schema 28):
/// - writes Udyoga's compact daily [TodaySummary] (`id = 'udyoga'`) into
///   `bridge_today_summary` (skipping unchanged writes)
/// - reads daily summaries from Vidya and Sachiva
/// - publishes approved interview answers or shared job notes into
///   `bridge_learning_notes` so Vidya's learning vault can import them.
library;

import 'dart:convert';

import 'package:brahma_core/brahma_core.dart';
import 'package:drift/drift.dart';

import '../db/database.dart';
import 'approval_inbox.dart';
import 'book.dart';
import 'pipeline.dart';

/// Another Brahma app's daily summary card from `bridge_today_summary`.
typedef OtherAppToday = ({String source, String day, TodaySummary summary, String updated});

extension BrahmaBridgesBook on CareerBook {
  /// Publishes Udyoga's daily summary (`id = 'udyoga'`) into
  /// `bridge_today_summary`, skipping the write when unchanged.
  Future<void> publishTodaySummary({required String today, required String now}) async {
    final apps = await (db.select(db.jobApplications)..where((a) => a.deleted.not())).get();
    final jobs = await (db.select(db.jobListings)..where((j) => j.deleted.not())).get();
    final dueFollowUps = apps
        .where((a) => a.followUp != null && a.followUp!.compareTo(today) <= 0 && Stage.of(a.stage).open)
        .length;
    final openApps = apps.where((a) => Stage.of(a.stage).open).length;
    final freshJobs = jobs.where((j) => j.status == 'new' && j.expired == null).length;
    final pendingReview = (await pendingApprovals()).length;
    final items = <TodayItem>[
      if (dueFollowUps > 0)
        (
          label: '$dueFollowUps follow-up${dueFollowUps == 1 ? '' : 's'} due',
          detail: 'Check open applications on Today',
          urgent: true,
        ),
      if (pendingReview > 0)
        (
          label: '$pendingReview item${pendingReview == 1 ? '' : 's'} waiting for review',
          detail: 'Approve or reject watched jobs and employer notes',
          urgent: false,
        ),
      if (freshJobs > 0)
        (
          label: '$freshJobs new matching job${freshJobs == 1 ? '' : 's'}',
          detail: 'Review in Jobs',
          urgent: false,
        ),
    ];
    final headline = openApps == 0
        ? 'No open applications'
        : '$openApps open application${openApps == 1 ? '' : 's'}';
    final encoded = TodaySummary(headline: headline, items: items).encode();
    final old = await (db.select(
      db.bridgeTodaySummary,
    )..where((r) => r.id.equals('udyoga'))).getSingleOrNull();
    if (old != null && !old.deleted && old.day == today && old.summary == encoded) return;
    await save(
      db.bridgeTodaySummary,
      BridgeTodaySummaryCompanion.insert(
        id: 'udyoga',
        source: 'udyoga',
        day: today,
        summary: Value(encoded),
        updated: now,
      ),
      'udyoga',
    );
  }

  /// Daily summary cards written by other Brahma apps (`vidya`, `sachiva`).
  Future<List<OtherAppToday>> otherAppsToday() async {
    final rows = await (db.select(
      db.bridgeTodaySummary,
    )..where((r) => r.deleted.not() & r.source.equals('udyoga').not())).get();
    final out = <OtherAppToday>[
      for (final r in rows)
        (source: r.source, day: r.day, summary: TodaySummary.parse(r.summary), updated: r.updated),
    ];
    return out..sort((a, b) => a.source.compareTo(b.source));
  }

  /// Writes one [SharedLearningNote] into `bridge_learning_notes`.
  Future<void> publishSharedNote(SharedLearningNote note) => save(
    db.bridgeLearningNotes,
    BridgeLearningNotesCompanion.insert(
      id: note.id,
      source: note.source,
      day: note.day,
      title: note.title,
      body: Value(note.body),
      tags: Value(jsonEncode(note.tags)),
      url: Value(note.url),
      updated: note.updated,
    ),
    note.id,
  );

  /// Publishes answered, non-deleted profile interview answers into
  /// `bridge_learning_notes` so Vidya's learning vault can import them.
  /// Skips rows already published with the same text.
  Future<int> publishApprovedInterviewAnswers({required String today, required String now}) async {
    final answers = await (db.select(
      db.careerInterviewAnswers,
    )..where((a) => a.deleted.not() & a.status.equals('answered'))).get();
    var written = 0;
    for (final a in answers) {
      final text = a.answer.trim();
      if (text.isEmpty || a.tag == 'suggested') continue;
      final id = 'udyoga.interview.${a.id}';
      final title = a.subjectLabel.trim().isNotEmpty
          ? 'Interview answer: ${a.subjectLabel.trim()}'
          : 'Interview answer (${a.questionId})';
      final day = a.created.length >= 10 ? a.created.substring(0, 10) : today;
      final old = await (db.select(db.bridgeLearningNotes)..where((r) => r.id.equals(id))).getSingleOrNull();
      if (old != null && !old.deleted && old.title == title && old.body == text) continue;
      await publishSharedNote(
        SharedLearningNote(
          id: id,
          source: 'udyoga',
          day: day,
          title: title,
          body: text,
          tags: const ['interview', 'learned'],
          updated: now,
        ),
      );
      written++;
    }
    return written;
  }
}
