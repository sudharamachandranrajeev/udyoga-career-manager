/// Pre-save approval inbox for watched job sites (`site_watch.dart`) and
/// employer pages read while browsing (`learn_browsing.dart`).
///
/// With [reviewBeforeSaveKey] on (the default), nothing from a watched site
/// or an open employer page is saved automatically. Each candidate lands in
/// synced `prefs` (`udyoga.inbox.<id>`) with its source URL and date and waits
/// for explicit Approve or Reject. Rejected items stay marked deleted so the
/// same item is not queued again.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart';

import '../db/database.dart';
import 'book.dart';
import 'employer_notes.dart';
import 'feeds.dart';
import 'json.dart';
import 'profile.dart';

/// Local setting key: `'off'` lets watched sites and browsing notes save
/// directly; any other value (default) queues them for approval first.
const reviewBeforeSaveKey = 'udyoga.inbox.reviewBeforeSave';

/// Whether pre-save review is enabled for [value]. Default ON.
bool reviewBeforeSaveOn(String? value) => value != 'off';

/// Synced pref prefix holding pending and rejected approval items.
const approvalInboxPrefix = 'udyoga.inbox.';

/// Kind of pending approval item.
abstract final class ApprovalKind {
  static const siteWatch = 'site_watch';
  static const employerNote = 'employer_note';
}

/// One queued item waiting for explicit Approve or Reject.
class PendingApproval {
  const PendingApproval({
    required this.id,
    required this.kind,
    required this.title,
    this.detail = '',
    this.sourceUrl = '',
    this.sourceDate = '',
    this.created = '',
    this.payload = const {},
  });

  final String id;
  final String kind;
  final String title;
  final String detail;
  final String sourceUrl;
  final String sourceDate;
  final String created;
  final Json payload;

  factory PendingApproval.fromJson(Json j) => PendingApproval(
    id: str(j['id']),
    kind: str(j['kind']),
    title: str(j['title']),
    detail: str(j['detail']),
    sourceUrl: str(j['sourceUrl']),
    sourceDate: str(j['sourceDate']),
    created: str(j['created']),
    payload: j['payload'] is Map ? Map<String, Object?>.from(j['payload']! as Map) : const {},
  );

  Json toJson() => {
    'id': id,
    'kind': kind,
    'title': title,
    'detail': detail,
    'sourceUrl': sourceUrl,
    'sourceDate': sourceDate,
    'created': created,
    'payload': payload,
  };
}

String _stableId(String kind, String uniqueKey) {
  final digest = crypto.sha256.convert(utf8.encode('$kind|$uniqueKey')).toString().substring(0, 16);
  return '${kind == ApprovalKind.siteWatch ? 'sw' : 'en'}-$digest';
}

Json _postingToJson(Posting p) => {
  'source': p.source,
  'sourceId': p.sourceId,
  'title': p.title,
  'company': p.company,
  'location': p.location,
  'country': p.country,
  'remote': p.remote,
  'salaryMin': p.salaryMin,
  'salaryMax': p.salaryMax,
  'currency': p.currency,
  'salaryText': p.salaryText,
  'url': p.url,
  'description': p.description,
  'posted': p.posted,
  'closing': p.closing,
};

Posting _postingFromJson(Json j) => Posting(
  source: str(j['source']),
  sourceId: str(j['sourceId']),
  title: str(j['title']),
  company: str(j['company']),
  location: str(j['location']),
  country: str(j['country']),
  remote: j['remote'] == true,
  salaryMin: intOf(j['salaryMin']),
  salaryMax: intOf(j['salaryMax']),
  currency: str(j['currency']),
  salaryText: str(j['salaryText']),
  url: str(j['url']),
  description: str(j['description']),
  posted: str(j['posted']).isEmpty ? null : str(j['posted']),
  closing: str(j['closing']).isEmpty ? null : str(j['closing']),
);

extension ApprovalInboxBook on CareerBook {
  /// Pending items waiting for review, newest first.
  Future<List<PendingApproval>> pendingApprovals() async {
    final rows = await (db.select(
      db.prefs,
    )..where((p) => p.id.like('$approvalInboxPrefix%') & p.deleted.not())).get();
    final out = <PendingApproval>[
      for (final r in rows)
        if (PendingApproval.fromJson(decodeObject(r.value)) case final item
            when item.id.isNotEmpty && item.kind.isNotEmpty)
          item,
    ]..sort((a, b) => b.created.compareTo(a.created));
    return out;
  }

  /// Queues a site-watch [posting] unless it already exists as a saved job,
  /// is already pending, or was previously rejected.
  Future<bool> queueSiteWatchPosting(
    Posting posting, {
    required String today,
    List<String> rules = const [],
  }) async {
    final id = _stableId(ApprovalKind.siteWatch, '${posting.source}:${posting.sourceId}');
    final key = '$approvalInboxPrefix$id';
    final knownPref = await (db.select(db.prefs)..where((p) => p.id.equals(key))).getSingleOrNull();
    if (knownPref != null) return false;
    final existingJob = await (db.select(
      db.jobListings,
    )..where((j) => j.source.equals(posting.source) & j.sourceId.equals(posting.sourceId))).getSingleOrNull();
    if (existingJob != null) return false;

    final detailParts = [
      if (posting.company.isNotEmpty) posting.company,
      if (posting.location.isNotEmpty) posting.location,
      if (rules.isNotEmpty) 'Matched: ${rules.join(', ')}',
    ];
    final item = PendingApproval(
      id: id,
      kind: ApprovalKind.siteWatch,
      title: posting.title,
      detail: detailParts.join(' · '),
      sourceUrl: posting.url,
      sourceDate: posting.posted ?? today,
      created: DateTime.now().toIso8601String(),
      payload: {'posting': _postingToJson(posting), 'rules': rules},
    );
    await save(
      db.prefs,
      PrefsCompanion.insert(id: key, value: jsonEncode(item.toJson()), deleted: const Value(false)),
      key,
    );
    return true;
  }

  /// Queues extracted employer-page [items] unless already pending/rejected
  /// or already saved in `career_employer_notes`.
  Future<int> queueEmployerNotes({
    required String employer,
    required List<NoteDraft> items,
    required String url,
    required String today,
    String title = '',
    String sourceDate = '',
    String? jobId,
    String? applicationId,
  }) async {
    if (items.isEmpty) return 0;
    final existing = {
      for (final n in await (db.select(
        db.careerEmployerNotes,
      )..where((n) => n.deleted.not() & n.employerKey.equals(employerKeyOf(employer)))).get())
        '${n.kind}|${n.body.trim().toLowerCase()}',
    };
    var queued = 0;
    final now = DateTime.now().toIso8601String();
    final date = sourceDate.trim().isNotEmpty ? sourceDate.trim() : today;
    for (final draft in items) {
      if (existing.contains('${draft.kind.name}|${draft.body.trim().toLowerCase()}')) continue;
      final id = _stableId(
        ApprovalKind.employerNote,
        '${employerKeyOf(employer)}|${draft.kind.name}|${draft.body.trim().toLowerCase()}',
      );
      final key = '$approvalInboxPrefix$id';
      final knownPref = await (db.select(db.prefs)..where((p) => p.id.equals(key))).getSingleOrNull();
      if (knownPref != null) continue;
      final item = PendingApproval(
        id: id,
        kind: ApprovalKind.employerNote,
        title: '$employer — ${draft.kind.label}',
        detail: draft.body.trim(),
        sourceUrl: url,
        sourceDate: date,
        created: now,
        payload: {
          'employer': employer,
          'noteKind': draft.kind.name,
          'body': draft.body.trim(),
          'url': url,
          'title': title,
          'sourceDate': date,
          'jobId': jobId,
          'applicationId': applicationId,
        },
      );
      await save(
        db.prefs,
        PrefsCompanion.insert(id: key, value: jsonEncode(item.toJson()), deleted: const Value(false)),
        key,
      );
      queued++;
    }
    return queued;
  }

  /// Approves [id]: imports the watched job or keeps the employer note, then
  /// marks the inbox row deleted so it disappears on every device.
  Future<bool> approvePending(String id, {required CandidateProfile profile, required String today}) =>
      db.transaction(() async {
        final key = '$approvalInboxPrefix$id';
        final row = await (db.select(
          db.prefs,
        )..where((p) => p.id.equals(key) & p.deleted.not())).getSingleOrNull();
        if (row == null) return false;
        final item = PendingApproval.fromJson(decodeObject(row.value));
        if (item.kind == ApprovalKind.siteWatch) {
          final raw = item.payload['posting'];
          if (raw is! Map) return false;
          final posting = _postingFromJson(Map<String, Object?>.from(raw));
          final saved = await importPostings([posting], profile, today: today, insertOnly: true);
          if (saved.isEmpty) return false;
        } else if (item.kind == ApprovalKind.employerNote) {
          final employer = str(item.payload['employer']);
          final body = str(item.payload['body']);
          if (employer.isEmpty || body.isEmpty) return false;
          await keepEmployerNotes(
            employer: employer,
            items: [NoteDraft(NoteKind.of(str(item.payload['noteKind'])), body)],
            url: str(item.payload['url']),
            title: str(item.payload['title']),
            sourceDate: str(item.payload['sourceDate']),
            jobId: str(item.payload['jobId']).isEmpty ? null : str(item.payload['jobId']),
            applicationId: str(item.payload['applicationId']).isEmpty
                ? null
                : str(item.payload['applicationId']),
          );
        } else {
          return false;
        }
        await remove(db.prefs, key);
        return true;
      });

  /// Rejects [id] by soft-deleting the synced pref so it never re-queues.
  Future<void> rejectPending(String id) => remove(db.prefs, '$approvalInboxPrefix$id');
}
