import '../db/database.dart';
import 'pipeline.dart';

const jobComparisonKey = 'udyoga.comparison.enabled';

/// The same currency and monthly cost basis apply to both jobs. There is no
/// salary conversion, tax model or exchange rate behind the comparison.
class JobValue {
  const JobValue._(this.left, this.weeklyHours);
  final double left;
  final double weeklyHours;
  double get hourly => left * 12 / (weeklyHours * 52);

  static JobValue? calculate({
    required double net,
    required double workHours,
    double commuteHours = 0,
    double travel = 0,
    double parking = 0,
    double childcare = 0,
  }) {
    final hours = workHours + commuteHours;
    if ([net, workHours, commuteHours, travel, parking, childcare].any((v) => !v.isFinite || v < 0) ||
        workHours <= 0 ||
        hours > 168) {
      return null;
    }
    final result = JobValue._(net - travel - parking - childcare, hours);
    return result.hourly.isFinite ? result : null;
  }
}

/// Milestones reached at any point, even if the latest stage is rejection.
/// Each submitted application counts at most once per milestone.
class ApplicationResult {
  ApplicationResult(this.label);
  final String label;
  int sent = 0;
  int interviews = 0;
  int offers = 0;
}

List<ApplicationResult> applicationResults(
  Iterable<JobApplication> applications,
  Iterable<JobEvent> events, {
  required bool byRole,
}) {
  final history = <String, Set<String>>{};
  for (final event in events) {
    if (!event.deleted) (history[event.applicationId] ??= {}).add(event.kind);
  }
  final groups = <String, ApplicationResult>{};
  for (final a in applications) {
    if (a.deleted) continue;
    final kinds = history[a.id] ?? const <String>{};
    if (kinds.any(notAppliedKinds.contains)) continue;
    final stage = Stage.of(a.stage);
    final interview =
        stage == Stage.interview ||
        stage == Stage.waitingList ||
        kinds.contains('interview') ||
        kinds.contains('waitlist');
    final offer =
        {Stage.offer, Stage.checks, Stage.accepted}.contains(stage) ||
        kinds.any(const {'offer', 'checks', 'accepted'}.contains);
    if (!interview &&
        !offer &&
        !kinds.contains('applied') &&
        (a.applied ?? '').isEmpty &&
        (stage == Stage.preparing || stage == Stage.withdrawn)) {
      continue;
    }
    final name = (byRole ? a.title : a.company).trim().replaceAll(RegExp(r'\s+'), ' ');
    final label = name.isNotEmpty ? name : (byRole ? 'Unknown role' : 'Unknown employer');
    final row = groups.putIfAbsent(label.toLowerCase(), () => ApplicationResult(label));
    row.sent++;
    if (interview) row.interviews++;
    if (offer) row.offers++;
  }
  return groups.values.toList()..sort((a, b) {
    final n = b.sent.compareTo(a.sent);
    return n == 0 ? a.label.compareTo(b.label) : n;
  });
}
