import 'form_fill.dart' show pageJson;
import 'job_alert_import.dart';

/// One explicit read. Never scroll, navigate, read form fields or contact the board.
const boardLinksScript = r'''(function () {
  const links = [];
  const anchors = document.querySelectorAll('a[href]');
  const limit = Math.min(anchors.length, 1200);
  for (let i = 0; i < limit; i++) {
    const a = anchors[i];
    if (!a.getClientRects().length || getComputedStyle(a).visibility !== 'visible' ||
        a.closest('form,[hidden],[aria-hidden="true"],[contenteditable]')) continue;
    if (typeof a.href !== 'string' || a.href.length > 2048 || !a.href.startsWith('https://')) continue;
    links.push({href:a.href,text:(a.innerText || '').trim().split('\n')[0].slice(0,120)});
  }
  return JSON.stringify({url:location.href,links:links,limited:anchors.length>limit});
})()''';

const _boards = {
  'linkedin.com',
  'www.linkedin.com',
  'uk.linkedin.com',
  'uk.indeed.com',
  'www.indeed.com',
  'indeed.com',
  'www.glassdoor.com',
  'www.glassdoor.co.uk',
  'www.nijobs.com',
  'www.totaljobs.com',
  'www.cv-library.co.uk',
  'www.jobs.ac.uk',
  'www.reed.co.uk',
  'jobs.hscni.net',
  'www.jobs.nhs.uk',
  'jobs.nhs.uk',
  'irecruit-ext.hrconnect.nigov.net',
  'www.civilservicejobs.service.gov.uk',
  'www.jobs.service.gov.uk',
  'apps.trac.jobs',
};

bool supportedBoard(String? url) {
  final uri = Uri.tryParse(url ?? '');
  return uri != null &&
      uri.scheme == 'https' &&
      !uri.hasPort &&
      uri.userInfo.isEmpty &&
      _boards.contains(uri.host) &&
      !RegExp(
        r'/(login|signin|sign-in|auth|account|messaging|inbox|profile|apply|application)(/|$)',
        caseSensitive: false,
      ).hasMatch(uri.path);
}

typedef BoardPreview = ({List<AlertVacancy> jobs, bool limited});
BoardPreview boardPreview(String nativeUrl, Object? raw) {
  final page = pageJson(raw);
  if (!supportedBoard(nativeUrl) || page is! Map || page['url'] != nativeUrl || page['links'] is! List) {
    throw const FormatException('Page changed or unavailable. Open the search results and try again.');
  }
  final host = Uri.parse(nativeUrl).host;
  final links = page['links'] as List;
  var limited = page['limited'] == true || links.length > 1200;
  final jobs = <String, AlertVacancy>{};
  for (final link in links.take(1200)) {
    if (link is! Map || link['href'] is! String) continue;
    final href = link['href'] as String;
    if (href.length > 2048 || Uri.tryParse(href)?.host != host) continue;
    final url = directAlertUrl(href);
    if (url == null) continue;
    if (!jobs.containsKey(url) && jobs.length == maxAlertJobs) {
      limited = true;
      break;
    }
    final t = link['text'];
    final title = t is String && t.length <= 120 ? suggestedJobTitle(t) : '';
    if ((jobs[url]?.title ?? '').isEmpty) jobs[url] = (title: title, url: url);
  }
  return (jobs: jobs.values.toList(), limited: limited);
}
