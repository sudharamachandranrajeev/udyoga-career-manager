import 'dart:convert';

import 'book.dart';
import 'feeds.dart';
import 'json.dart';

const searchCoverageKey = 'udyoga.search.coverage';

/// Last check of a feed for a single plan on this device. Save counts and
/// safe status messages only, never the request URL, credentials or terms.
class FeedCoverage {
  FeedCoverage(this.name, this.checked);
  final String name;
  final DateTime checked;
  int found = 0;
  int? total = 0;
  int unchanged = 0;
  String problem = '';

  void add(FeedRead read) {
    found += read.jobs.length;
    unchanged += read.unchanged;
    total = total == null || read.total == null ? null : total! + read.total!;
    if (read.problem.isNotEmpty) problem = read.problem;
  }

  void failed(Object error) {
    total = null;
    // Do not persist arbitrary exception text. Some clients include URLs.
    problem = error is Exception ? feedProblem(error) : 'search failed';
    if (problem.startsWith('failed (')) problem = 'search failed';
  }

  String get counts {
    if (unchanged > 0 && found == 0 && problem.isEmpty) return 'No changed results returned';
    if (total == null) return '$found returned · site total unknown';
    if (total == 0 || found > total!) return '$found returned · site reported $total';
    return '$found of $total returned · ${(found * 100 / total!).floor()}%';
  }

  Json toJson() => {
    'name': name,
    'checked': checked.toUtc().toIso8601String(),
    'found': found,
    'total': total,
    'unchanged': unchanged,
    'problem': problem,
  };

  static FeedCoverage? fromJson(Json data) {
    final checked = DateTime.tryParse(str(data['checked']));
    final name = str(data['name']);
    if (checked == null || name.isEmpty) return null;
    return FeedCoverage(name, checked)
      ..found = intOf(data['found']) ?? 0
      ..total = intOf(data['total'])
      ..unchanged = intOf(data['unchanged']) ?? 0
      ..problem = str(data['problem']);
  }
}

extension SearchCoverageBook on CareerBook {
  Future<bool> coverageEnabled() async => await db.localSetting(searchCoverageKey) != 'off';

  Future<Map<String, FeedCoverage>> coverageFor(String planId) async {
    final data = decodeObject(await db.localSetting('$searchCoverageKey.$planId') ?? '');
    return {for (final e in data.entries) e.key: ?FeedCoverage.fromJson(obj(e.value))};
  }

  /// Refresh only feeds that ran. Retain a rate-limited feed's last check
  /// with its original time and remove feeds that no longer apply.
  Future<void> recordCoverage(String planId, Map<String, FeedCoverage> updates, Set<String> active) async {
    if (!await coverageEnabled()) return;
    final previous = await coverageFor(planId);
    final rows = {...previous, ...updates};
    await db.setLocalSetting(
      '$searchCoverageKey.$planId',
      jsonEncode({for (final id in active) id: ?rows[id]?.toJson()}),
    );
  }
}
