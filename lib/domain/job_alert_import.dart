import 'dart:convert';

import 'book.dart';
import 'feeds.dart';

/// Local parsing only. Do not resolve tracking links, open adverts or retain
/// the message. Rebuild each URL using known hosts and vacancy fields only.
String? directAlertUrl(String raw) {
  if (raw.length > 2048 || raw.contains(RegExp(r'[\x00-\x20\\]'))) return null;
  final u = Uri.tryParse(raw);
  if (u == null || u.scheme != 'https' || u.userInfo.isNotEmpty || u.hasPort) return null;
  final host = u.host;
  final path = u.path.replaceFirst(RegExp(r'/$'), '');
  String? id(String pattern) => RegExp(pattern, caseSensitive: false).firstMatch(path)?.group(1);
  String? query(String field, String pattern) {
    try {
      final values = u.queryParametersAll[field];
      if (values == null || values.length != 1 || !RegExp(pattern).hasMatch(values.single)) return null;
      return values.single;
    } on FormatException {
      return null;
    }
  }

  switch (host) {
    case 'www.linkedin.com':
    case 'uk.linkedin.com':
    case 'linkedin.com':
      final n = id(r'^/jobs/view/(?:[\w-]+-)?(\d+)$');
      return n == null ? null : 'https://www.linkedin.com/jobs/view/$n/';
    case 'jobs.nhs.uk':
    case 'www.jobs.nhs.uk':
      final n = id(r'^/candidate/jobadvert/([a-z0-9-]+)$');
      return n == null ? null : 'https://www.jobs.nhs.uk/candidate/jobadvert/$n';
    case 'jobs.hscni.net':
      final n = id(r'^/job/(\d+)(?:/[\w-]+)?$');
      return n == null ? null : 'https://jobs.hscni.net/Job/$n';
    case 'www.jobs.service.gov.uk':
      final n = id(r'^/jobs/([a-f0-9]{24})$');
      return n == null ? null : 'https://$host/jobs/$n';
    case 'findajob.dwp.gov.uk':
      final n = id(r'^/details/(\d+)$');
      return n == null ? null : 'https://findajob.dwp.gov.uk/details/$n';
    case 'apps.trac.jobs':
      final n = id(r'^/job-advert/(\d+)$');
      return n == null ? null : 'https://apps.trac.jobs/job-advert/$n';
    case 'irecruit-ext.hrconnect.nigov.net':
      final n = query('ID', r'^[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$');
      return path.toLowerCase() != '/jobs/vacancies-details.aspx' || n == null
          ? null
          : 'https://$host/jobs/vacancies-details.aspx?ID=$n';
    case 'www.civilservicejobs.service.gov.uk':
      final n = query('jcode', r'^\d+$');
      return path != '/csr/index.cgi' || n == null ? null : 'https://$host/csr/index.cgi?jcode=$n';
    case 'uk.indeed.com':
    case 'www.indeed.com':
    case 'indeed.com':
      final n = query('jk', r'^[a-zA-Z0-9]+$');
      return path != '/viewjob' || n == null ? null : 'https://$host/viewjob?jk=$n';
    case 'www.glassdoor.co.uk':
    case 'www.glassdoor.com':
      final listing = query('jl', r'^\d{6,18}$') ?? query('jobListingId', r'^\d{6,18}$');
      if (listing == null || !(path.startsWith('/job-listing/') || path == '/partner/jobListing.htm')) {
        return null;
      }
      return 'https://$host/partner/jobListing.htm?jobListingId=$listing';
    case 'www.jobs.ac.uk':
      if (RegExp(r'^/job/[A-Za-z]{2,5}\d{2,5}/[\w-]+$').hasMatch(path)) return 'https://$host$path';
      return null;
    case 'www.nijobs.com':
    case 'www.totaljobs.com':
      if (RegExp(r'^/job/(?:[\w-]+/)?(?:[\w-]+-job)?\d+$').hasMatch(path)) return 'https://$host$path';
      return null;
    case 'www.cv-library.co.uk':
      if (RegExp(r'^/job/\d+(?:/[\w-]+)?$').hasMatch(path)) return 'https://$host$path';
      return null;
    case 'www.reed.co.uk':
      if (RegExp(r'^/jobs/(?:[\w-]+/)?\d+$').hasMatch(path)) return 'https://$host$path';
  }
  return null;
}

typedef AlertVacancy = ({String title, String url});

const maxAlertCharacters = 64000;
const maxAlertJobs = 50;

String suggestedJobTitle(String text) {
  if (text.length > 256) return '';
  final t = text.trim().replaceFirst(RegExp(r'[\s\-–—:|(<]+$'), '').trim();
  if (t.length > 120 || t.contains(RegExp(r'[@<>]|://|[\x00-\x1f\u202a-\u202e\u2066-\u2069]'))) return '';
  if (RegExp(
    r'^(from:|to:|subject:|date:|sent:|dear |hello |hi |unsubscribe|view job|apply now|manage alerts)',
    caseSensitive: false,
  ).hasMatch(t)) {
    return '';
  }
  return t;
}

/// One title beside or above each link. Unknown titles stay blank until the
/// user supplies one. A count of ignored links makes unsupported boards clear.
({List<AlertVacancy> jobs, int ignored}) previewJobAlert(String text) {
  if (text.length > maxAlertCharacters) throw const FormatException('Paste a shorter section of the alert.');
  final links = RegExp(r'''https?://[^\s<>"']+''', caseSensitive: false);
  final jobs = <String, AlertVacancy>{};
  var previous = '';
  var ignored = 0;
  for (final line in const LineSplitter().convert(text)) {
    var start = 0;
    for (final m in links.allMatches(line)) {
      final raw = m[0]!.replaceFirst(RegExp(r'[).,;\]]+$'), '').replaceAll('&amp;', '&');
      final url = directAlertUrl(raw);
      if (url == null || jobs.containsKey(url)) {
        ignored++;
      } else {
        if (jobs.length >= maxAlertJobs) {
          throw const FormatException('Paste up to 50 jobs at a time.');
        }
        final inline = suggestedJobTitle(line.substring(start, m.start));
        jobs[url] = (title: inline.isNotEmpty ? inline : previous, url: url);
      }
      previous = '';
      start = m.end;
    }
    if (start == 0) previous = suggestedJobTitle(line);
  }
  return (jobs: jobs.values.toList(), ignored: ignored);
}

extension JobAlertImport on CareerBook {
  /// Prevent an email's tentative title overwriting a richer listing, including
  /// dismissed or deleted jobs. Recheck inside the same transaction as import.
  Future<int> importJobAlert(List<AlertVacancy> selected, {required String day}) => db.transaction(() async {
    if (selected.length > maxAlertJobs) throw const FormatException('Too many jobs.');
    final t = db.jobListings;
    final rows = await (db.selectOnly(t)..addColumns([t.url, t.source, t.sourceId])).get();
    final seen = {
      for (final r in rows) ...[
        directAlertUrl(r.read(t.url) ?? ''),
        if (r.read(t.source) == 'job-alert') r.read(t.sourceId),
      ],
    };
    final posts = <Posting>[];
    for (final item in selected) {
      final url = directAlertUrl(item.url);
      final title = item.title.trim();
      if (url == null || title.isEmpty || title != suggestedJobTitle(title)) {
        throw const FormatException('Check the title and vacancy link for each selected job.');
      }
      if (seen.add(url)) posts.add(Posting(source: 'job-alert', sourceId: url, title: title, url: url));
    }
    if (posts.isEmpty) return 0;
    return (await importPostings(posts, await profile(), today: day, insertOnly: true)).length;
  });
}
