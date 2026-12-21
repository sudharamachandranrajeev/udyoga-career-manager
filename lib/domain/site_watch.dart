/// The site watch: Udyoga reads a job portal on its own, keeps the posts
/// that pass one of the candidate's watch rules, and hands them to the
/// refresh, which saves them as jobs (scored by the local fit) and tells
/// the candidate. Each site is one built-in reader; HSC Jobs (Northern
/// Ireland) is the first. Every read goes through [PoliteFetcher].
library;

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import '../db/database.dart';
import 'book.dart';
import 'feeds.dart';
import 'json.dart';
import 'polite.dart';

/// One post as a watched site lists it.
class SiteListing {
  const SiteListing({
    required this.site,
    required this.id,
    required this.title,
    required this.url,
    this.employer = '',
    this.band = '',
    this.category = '',
    this.contract = '',
    this.location = '',
    this.area = '',
    this.reference = '',
    this.salaryText = '',
    this.salaryMin,
    this.salaryMax,
    this.closing,
    this.posted,
    this.details = '',
  });

  /// The [WatchSite.id] it came from.
  final String site;
  final String id, title, url, employer;

  /// As the site writes it: "Band 3", "Band 8a", "Other".
  final String band;
  final String category, contract, location, area, reference, salaryText;
  final int? salaryMin, salaryMax;

  /// yyyy-MM-dd, or null when the site gives none.
  final String? closing, posted;

  /// The advert's own text, when the list gives it.
  final String details;

  /// The band's own number or code, lower case: "3", "8a"; '' for none.
  String get bandCode => bandCodeOf(band);

  Posting toPosting({List<String> rules = const []}) => Posting(
    source: site,
    sourceId: id,
    title: title,
    company: employer,
    location: location.isNotEmpty ? location : area,
    country: 'GB',
    salaryMin: salaryMin,
    salaryMax: salaryMax,
    currency: salaryMin == null ? '' : 'GBP',
    salaryText: salaryText,
    url: url,
    description: [
      if (salaryText.isNotEmpty) 'Pay: $salaryText',
      if (contract.isNotEmpty) 'Contract: $contract',
      if (category.isNotEmpty) 'Job area: $category',
      if (area.isNotEmpty && area != location) 'Area: $area',
      if (reference.isNotEmpty) 'Reference: $reference',
      if (rules.isNotEmpty) 'Found by your site watch: ${rules.join(', ')}',
      if (details.isNotEmpty) '\n$details',
    ].join('\n'),
    posted: posted,
    closing: closing,
  );
}

/// "Band 3" or "Band-8a" as "3" or "8a"; "3" stays "3"; anything else ''.
String bandCodeOf(String band) {
  final m = RegExp(r'^(?:band[\s-]*)?(\d[a-d]?)$', caseSensitive: false).firstMatch(band.trim());
  return m == null ? '' : m[1]!.toLowerCase();
}

/// True when [text] holds [phrase], ignoring case, spaces and dashes, so
/// "Admin & Clerical" finds "Administration-&-Clerical" only when written
/// out, but "waiting list" finds "To create a waiting list".
bool holdsPhrase(String text, String phrase) {
  String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'[\s\-_/]+'), ' ').trim();
  final p = norm(phrase);
  return p.isNotEmpty && norm(text).contains(p);
}

/// What the candidate wants from one site. An empty list means "any".
class SiteWatchRule {
  const SiteWatchRule({
    required this.id,
    required this.name,
    required this.site,
    this.on = true,
    this.bands = const [],
    this.contracts = const [],
    this.categories = const [],
    this.places = const [],
    this.words = const [],
    this.notWords = const [],
    this.seed = '',
  });

  final String id, name, site;
  final bool on;

  /// Band codes, "3", "4", "8a" (written "Band 3" is fine too).
  final List<String> bands;

  /// Contract types; a listing passes when its contract holds one of them
  /// ("permanent", "waiting list").
  final List<String> contracts;

  /// Job areas, held the same way ("administration", "digital").
  final List<String> categories;

  /// Towns or areas; one must be in the location or area.
  final List<String> places;

  /// Title words: the title must hold every word of one of them.
  final List<String> words;

  /// Title words that drop a listing ("nursing", "senior").
  final List<String> notWords;

  /// The career file's fingerprint of this rule, when it came from there.
  final String seed;

  /// Whether [l] is a post this rule wants.
  /// Every list that has values must match (any one entry of it); a
  /// [notWords] hit drops the post whatever else matches.
  bool accepts(SiteListing l) {
    if (l.site != site) return false;
    if (notWords.isNotEmpty && holdsWords(l.title, notWords)) return false;
    if (bands.isNotEmpty && !bands.contains(l.bandCode)) return false;
    if (contracts.isNotEmpty && !contracts.any((c) => holdsPhrase(l.contract, c))) return false;
    if (categories.isNotEmpty && !categories.any((c) => holdsPhrase(l.category, c))) return false;
    if (places.isNotEmpty && !places.any((p) => holdsPhrase('${l.location} ${l.area}', p))) return false;
    if (words.isNotEmpty && !holdsWords(l.title, words)) return false;
    return true;
  }

  factory SiteWatchRule.fromJson(Json j) => SiteWatchRule(
    id: str(j['id']),
    name: str(j['name']),
    site: str(j['site']),
    on: j['on'] != false,
    bands: strs(j['bands']).map(bandCodeOf).where((b) => b.isNotEmpty).toList(),
    contracts: strs(j['contracts']),
    categories: strs(j['categories']),
    places: strs(j['places']),
    words: strs(j['words']),
    notWords: strs(j['notWords']),
    seed: str(j['seed']),
  );

  Json toJson() => {
    'id': id,
    'name': name,
    'site': site,
    'on': on,
    'bands': bands,
    'contracts': contracts,
    'categories': categories,
    'places': places,
    'words': words,
    'notWords': notWords,
    if (seed.isNotEmpty) 'seed': seed,
  };

  /// The rule as the career file wrote it, to tell a changed file apart.
  String get fingerprint => jsonEncode(toJson()..remove('seed'));

  SiteWatchRule copyWith({
    String? name,
    bool? on,
    List<String>? bands,
    List<String>? contracts,
    List<String>? categories,
    List<String>? places,
    List<String>? words,
    List<String>? notWords,
    String? seed,
  }) => SiteWatchRule(
    id: id,
    name: name ?? this.name,
    site: site,
    on: on ?? this.on,
    bands: bands ?? this.bands,
    contracts: contracts ?? this.contracts,
    categories: categories ?? this.categories,
    places: places ?? this.places,
    words: words ?? this.words,
    notWords: notWords ?? this.notWords,
    seed: seed ?? this.seed,
  );

  /// A short line for lists: "Band 3, 4 · Permanent, waiting list".
  String get summary => [
    if (bands.isNotEmpty) 'Band ${bands.join(', ')}',
    if (contracts.isNotEmpty) contracts.join(', '),
    if (categories.isNotEmpty) categories.join(', '),
    if (places.isNotEmpty) 'in ${places.join(', ')}',
    if (words.isNotEmpty) 'titles: ${words.join(', ')}',
    if (notWords.isNotEmpty) 'not: ${notWords.join(', ')}',
  ].join(' · ');
}

/// A job portal Udyoga can read by itself.
abstract class WatchSite {
  const WatchSite();
  String get id;
  String get name;

  /// The page that lists the site's posts.
  Uri get listUrl;

  /// The fewest seconds between two reads of the site.
  Duration get gap => const Duration(seconds: 10);

  /// The most reads a day, across manual checks and the refresh.
  int get dailyCap => 12;

  /// The posts on the list page.
  List<SiteListing> parse(String page);

  Future<String> _get(PoliteFetcher fetcher, Uri uri) =>
      fetcher.get(uri, gap: gap, use: 'sitewatch.$id', dailyCap: dailyCap);

  Future<List<SiteListing>> read(PoliteFetcher fetcher, SiteWatchResult result) async =>
      parse(await _get(fetcher, listUrl));

  /// Choices the site offers, for the rule editor.
  List<String> get bandChoices => const [];
  List<String> get contractChoices => const [];
  List<String> get categoryChoices => const [];
}

/// HSC Jobs, the Northern Ireland health and social care portal. One page
/// lists every live post (the site filters in the browser), so one read
/// covers the site. It has no feed and no robots.txt.
class HscJobsSite extends WatchSite {
  const HscJobsSite();

  @override
  String get id => 'hscni';
  @override
  String get name => 'HSC Jobs (Northern Ireland)';
  @override
  Uri get listUrl => Uri.https('jobs.hscni.net', '/Search', {'SearchCatID': '0', 'keywords': ''});

  @override
  List<String> get bandChoices => const ['2', '3', '4', '5', '6', '7', '8a', '8b', '8c', '8d'];
  @override
  List<String> get contractChoices => const [
    'Permanent',
    'To create a waiting list',
    'Temporary',
    'Fixed Term',
    'Bank',
  ];
  @override
  List<String> get categoryChoices => const [
    'Administration & Clerical',
    'Digital / IT',
    'Nursing & Midwifery',
    'Scientific / Technical / AHP',
    'Social Services',
    'Support Services',
    'Estates',
    'Medical & Dental',
  ];

  @override
  List<SiteListing> parse(String page) {
    final doc = html.parse(page);
    final out = <SiteListing>[];
    for (final a in doc.querySelectorAll('article.job-result')) {
      final id = (a.attributes['data-id'] ?? '').trim();
      final link = a.querySelector('h2 a[href]') ?? a.querySelector('a[href*="/Job/"]');
      final title = _text(link);
      if (id.isEmpty || title.isEmpty) continue;
      // "Trust-Name Band-3 Category-Name  Contract words Area-Name": the first
      // three are single dashed words, the area is the last.
      final tags = (a.attributes['data-category'] ?? '').split(' ').where((t) => t.isNotEmpty).toList();
      String tag(int i) => i < tags.length ? _undash(tags[i]) : '';
      final facts = <String, String>{};
      final salary = <String>[];
      for (final li in a.querySelectorAll('ul.job-overview li')) {
        final label = _text(li.querySelector('strong')).replaceAll(':', '').trim().toLowerCase();
        final value = _text(li).replaceFirst(RegExp(r'^[^:]*:\s*'), '').trim();
        if (label.isEmpty) continue;
        facts[label] = value;
        if (label == 'salary') salary.addAll(RegExp(r'£\s?([\d,]+)').allMatches(value).map((m) => m[1]!));
      }
      final band =
          RegExp(r'Band\s+\w+', caseSensitive: false).firstMatch(facts['salary'] ?? '')?[0] ?? tag(1);
      int? pounds(String s) => int.tryParse(s.replaceAll(',', ''));
      final min = salary.isEmpty ? null : pounds(salary.first);
      // Only links on the site itself: a changed or tampered page must not
      // send the candidate somewhere else.
      final resolved = listUrl.resolve(link?.attributes['href'] ?? '/Job/$id');
      final href = resolved.scheme == 'https' && resolved.host == listUrl.host
          ? resolved.toString()
          : '/Job/$id';
      out.add(
        SiteListing(
          site: this.id,
          id: id,
          title: title,
          url: listUrl.resolve(href).toString(),
          employer: tag(0),
          band: band.replaceAll('-', ' '),
          category: tag(2),
          contract: facts['contract type'] ?? '',
          location: facts['location'] ?? '',
          area: tags.length > 3 ? _undash(tags.last) : '',
          reference: _text(a.querySelector('.job-ref')).replaceFirst(RegExp(r'^Ref:\s*'), ''),
          salaryText: facts['salary'] ?? '',
          salaryMin: min,
          salaryMax: salary.length > 1 ? pounds(salary[1]) : min,
          closing: hscClosingDay(_text(a.querySelector('.job-closing'))),
        ),
      );
    }
    return out;
  }

  static String _text(dom.Element? e) => e == null ? '' : e.text.replaceAll(RegExp(r'\s+'), ' ').trim();

  /// "Belfast-Health-&amp;-Social-Care-Trust" as "Belfast Health & Social Care Trust".
  static String _undash(String s) =>
      htmlToText(s).replaceAll('-', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
}

const _months = ['jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'];
const _monthWords = {
  'january', 'february', 'march', 'april', 'may', 'june', 'july', //
  'august', 'september', 'sept', 'october', 'november', 'december',
};

/// The first "30 November 2026" or "13 Dec 2026" in [s] as "2026-11-30";
/// null when there is none.
String? dayIn(String s) {
  for (final m in RegExp(r'(\d{1,2})\s+([A-Za-z]{3,9})\s+(\d{4})').allMatches(s)) {
    final word = m[2]!.toLowerCase();
    final i = _months.indexOf(word.substring(0, 3));
    // "Sept" and "June" are fine; "Decade" is not a month.
    final known = word.length == 3 || _monthWords.contains(word);
    if (i < 0 || !known) continue;
    final day = '${m[3]}-${(i + 1).toString().padLeft(2, '0')}-${m[1]!.padLeft(2, '0')}';
    if (isDay(day)) return day;
  }
  return null;
}

/// "Closing: Mon, 30 November 2026 12:00 PM" as "2026-11-30"; null otherwise.
String? hscClosingDay(String s) => dayIn(s);

/// Jobs at the University of Leeds, from its RSS feed: every live post
/// with its staff group, pay and closing day in the advert text. The feed
/// gives no band and no contract field; the contract is read from the
/// advert's words (fixed term, permanent) when it says.
class LeedsUniSite extends WatchSite {
  const LeedsUniSite();

  @override
  String get id => 'leeds-uni';
  @override
  String get name => 'University of Leeds jobs';
  @override
  Uri get listUrl => Uri.https('jobs.leeds.ac.uk', '/rss/rss.aspx');

  @override
  List<String> get contractChoices => const ['Permanent', 'Fixed term'];
  @override
  List<String> get categoryChoices => const [
    'Administrative and Clerical Support',
    'Professional & Managerial',
    'Technical Support',
    'Operational Support',
    'Research',
    'Academic',
    'Teaching',
  ];

  @override
  List<SiteListing> parse(String page) {
    final XmlDocument doc;
    try {
      doc = XmlDocument.parse(page);
    } on XmlException {
      throw FeedException('sent something that is not its job feed');
    }
    String text(XmlElement e, String name) => e.getElement(name)?.innerText.trim() ?? '';
    final out = <SiteListing>[];
    for (final item in doc.findAllElements('item')) {
      final raw = htmlToText(text(item, 'title'));
      final link = Uri.tryParse(text(item, 'link'));
      if (raw.isEmpty || link == null || link.scheme != 'https' || link.host != listUrl.host) continue;
      // "Project Support Officer (PSTOCO1040)": the code in brackets is the reference.
      final ref = RegExp(r'\(([A-Z]{3,}\d{3,})\)\s*$').firstMatch(raw);
      final title = ref == null ? raw : raw.substring(0, ref.start).trim();
      final reference = ref?[1] ?? link.queryParameters['ref'] ?? '';
      final advert = htmlToText(text(item, 'description'));
      final pay = RegExp(r'Salary:\s*([^\n]+)').firstMatch(advert)?[1]?.trim() ?? '';
      final pounds = RegExp(r'£\s?([\d,]+)')
          .allMatches(pay)
          .map((m) => int.tryParse(m[1]!.replaceAll(',', '')))
          .toList();
      final closing = RegExp(r'Closing Date:\s*([^\n]+)').firstMatch(advert)?[1] ?? '';
      final words = advert.toLowerCase();
      out.add(
        SiteListing(
          site: id,
          id: reference.isNotEmpty ? reference : link.toString(),
          title: title,
          url: link.toString(),
          employer: 'University of Leeds',
          category: htmlToText(text(item, 'category')),
          contract: RegExp(r'fixed[- ](term|period)').hasMatch(words)
              ? 'Fixed term'
              : words.contains('permanent')
              ? 'Permanent'
              : '',
          location: 'Leeds',
          reference: reference,
          salaryText: pay,
          salaryMin: pounds.firstOrNull,
          salaryMax: pounds.length > 1 ? pounds[1] : pounds.firstOrNull,
          closing: dayIn(closing),
          posted: dayIn(text(item, 'pubDate')),
          details: advert,
        ),
      );
    }
    return out;
  }
}

/// The public NICS recruitment list. The footer repeats each vacancy, so
/// only vacancy headings count. Accept the official details URL and ID only.
class NorthernIrelandCivilServiceSite extends WatchSite {
  const NorthernIrelandCivilServiceSite();
  static const _host = 'irecruit-ext.hrconnect.nigov.net';
  static const _details = '/jobs/vacancies-details.aspx';
  static final _heading = RegExp(r'^(IRC\d+)\s*[-–]\s*(.+)$', caseSensitive: false);
  static final _uuid = RegExp(r'^[a-f\d]{8}-(?:[a-f\d]{4}-){3}[a-f\d]{12}$', caseSensitive: false);
  static final _fields = RegExp(
    r'\bREF\s*:\s*(IRC\d+)\s+DEPARTMENT\s*:\s*(.*?)\s+SALARY\s*:\s*(.*?)\s+LOCATION\s*:\s*(.*?)\s+Closing Date\s*:\s*(.*)$',
    caseSensitive: false,
  );

  @override
  String get id => 'nics';
  @override
  String get name => 'NI Civil Service';
  @override
  Uri get listUrl => Uri.https(_host, '/jobs/vacancies.aspx');

  @override
  List<SiteListing> parse(String page) {
    final out = <String, SiteListing>{};
    final doc = html.parse(page);
    final body = StringBuffer();
    String? reference;
    var title = '', link = '';
    void finish() {
      final code = reference;
      if (code == null) return;
      reference = null;
      final row = _fields.firstMatch(body.toString().replaceAll(RegExp(r'\s+'), ' ').trim());
      body.clear();
      if (row == null || row[1]!.toUpperCase() != code) return;
      final salary = row[3]!.trim();
      final range = RegExp(r'^£\s*([\d,]+)\s*[-–]\s*£\s*([\d,]+)').firstMatch(salary);
      int? amount(int i) => int.tryParse(range?[i]?.replaceAll(',', '') ?? '');
      out[code] = SiteListing(
        site: id,
        id: code,
        title: title,
        url: link,
        reference: code,
        employer: row[2]!.trim(),
        location: row[4]!.trim(),
        salaryText: salary,
        salaryMin: amount(1),
        salaryMax: amount(2),
        closing: dayIn(row[5]!),
      );
    }

    void visit(dom.Node node) {
      if (node is dom.Text) {
        if (reference != null) body.write(' ${node.text}');
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName;
      if (const {'script', 'style', 'noscript', 'nav', 'footer'}.contains(tag)) return;
      if (tag == 'h2') {
        finish();
        final a = node.querySelector('a[href]') ?? (node.parent?.localName == 'a' ? node.parent : null);
        if (a == null) return;
        final heading = _heading.firstMatch(node.text.replaceAll(RegExp(r'\s+'), ' ').trim());
        final href = Uri.tryParse(a.attributes['href'] ?? '');
        if (heading == null || href == null) return;
        final url = listUrl.resolveUri(href);
        if (url.scheme != 'https' ||
            url.host != _host ||
            url.port != 443 ||
            url.userInfo.isNotEmpty ||
            url.path.toLowerCase() != _details) {
          return;
        }
        final ids = url.queryParametersAll['ID'];
        if (ids == null || ids.length != 1 || !_uuid.hasMatch(ids.single)) return;
        reference = heading[1]!.toUpperCase();
        title = heading[2]!;
        link = Uri.https(_host, _details, {'ID': ids.single}).toString();
        return;
      }
      for (final child in node.nodes) {
        visit(child);
      }
    }

    if (doc.body case final root?) visit(root);
    finish();
    return out.values.toList();
  }
}

/// GOV.UK's Find a job service lists vacancies through Work Hub. Always
/// refresh page one, then continue the public list from the previous check.
/// The user's rules never go into a request.
class DwpJobsSite extends WatchSite {
  const DwpJobsSite();

  static const pages = 3;
  static const _host = 'www.jobs.service.gov.uk';
  static final _jobPath = RegExp(r'^/jobs/([a-f0-9]{24})/?$');
  static const _nextPage = 'udyoga.sitewatch.dwp.nextPage';
  static final _range = RegExp(r'Showing results ([\d,]+) to ([\d,]+) of ([\d,]+)', caseSensitive: false);
  static final _added = RegExp(r'Added on (\d{1,2} [a-zA-Z]+ \d{4})');
  static final _contract = RegExp(
    r'\b(Permanent|Temporary|Contract|Apprenticeship|Fixed term|Full time|Part time)\b',
    caseSensitive: false,
  );

  @override
  String get id => 'dwp';
  @override
  String get name => 'DWP Find a job';
  Uri _page(int n) => Uri.https(_host, '/jobs/search', {'pageNumber': '$n'});
  @override
  Uri get listUrl => _page(1);
  @override
  List<String> get contractChoices => const [
    'Permanent',
    'Temporary',
    'Contract',
    'Apprenticeship',
    'Full time',
    'Part time',
  ];

  @override
  Future<List<SiteListing>> read(PoliteFetcher fetcher, SiteWatchResult result) async {
    final unique = <String, SiteListing>{};
    final saved = int.tryParse(await fetcher.db.localSetting(_nextPage) ?? '') ?? 2;
    var next = saved >= 2 && saved <= 100000 ? saved : 2;
    int? total, pageSize;
    final checked = <int>[];
    for (var request = 0; request < pages; request++) {
      final number = request == 0 ? 1 : next;
      try {
        final doc = html.parse(await _get(fetcher, _page(number)));
        final text = (doc.body?.text ?? '').replaceAll(RegExp(r'\s+'), ' ');
        final range = _range.firstMatch(text);
        int? value(int i) => int.tryParse(range?[i]?.replaceAll(',', '') ?? '');
        final first = value(1), last = value(2);
        total = value(3) ?? total;
        if (number == 1 && first == 1 && last != null && last > 0) {
          pageSize = last;
          if (total != null && (next - 1) * pageSize >= total) next = 2;
        }
        if (pageSize != null && first != null && first != 1 + (number - 1) * pageSize) {
          throw FeedException('the site returned a different page');
        }
        final before = unique.length;
        for (final job in _listings(doc)) {
          unique[job.id] = job;
        }
        if (before == unique.length) throw FeedException('page $number had no new readable vacancies');
        checked.add(number);
        final end = total != null && last != null
            ? last >= total
            : !doc.querySelectorAll('a[href]').any((a) => a.text.trim().toLowerCase().contains('next page'));
        if (number > 1) next = number + 1;
        if (end) {
          next = 2;
          break;
        }
      } on Exception catch (e) {
        if (unique.isEmpty) rethrow;
        result.problems.add('$name: page $number could not be completed. ${feedProblem(e)}');
        break;
      }
    }
    await fetcher.db.setLocalSetting(_nextPage, '$next');
    if (unique.length != total) {
      result.coverage.add(
        'DWP Find a job: partial coverage. Read ${unique.length} ${total == null ? 'vacancies, total unknown' : 'of $total vacancies'} this check. Pages ${checked.join(', ')}.',
      );
    }
    return unique.values.toList();
  }

  @override
  List<SiteListing> parse(String page) => _listings(html.parse(page));

  // Work Hub repeats the title URL on "Read more". Use only the canonical
  // vacancy path and stop before the following result or the page footer.
  List<SiteListing> _listings(dom.Document doc) {
    final out = <String, SiteListing>{};
    String? key;
    var title = '';
    final body = StringBuffer();

    void finish() {
      final jobId = key;
      if (jobId == null) return;
      key = null;
      final raw = body.toString().replaceAll(RegExp(r'[ \t]+'), ' ');
      body.clear();
      final added = _added.firstMatch(raw.replaceAll(RegExp(r'\s+'), ' '));
      final lines = raw.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
      final by = lines.firstOrNull ?? '';
      final parts = by.split(' - ');
      final pay = lines.skip(1).take(1).where((s) => s.contains('£') && s.length < 100).firstOrNull ?? '';
      final terms = _contract
          .allMatches(lines.skip(1).take(4).takeWhile((s) => s.length < 100).join(' '))
          .map((m) => m[0]!)
          .toSet();
      out[jobId] = SiteListing(
        site: id,
        id: jobId,
        title: title,
        url: Uri.https(_host, '/jobs/$jobId').toString(),
        employer: parts.first.trim(),
        location: parts.skip(1).join(' - ').trim(),
        salaryText: pay,
        contract: terms.join(' · '),
        posted: added == null ? null : dayIn(added[1]!),
        details: lines.skip(1).where((s) => s != pay && !s.startsWith('Added on')).join('\n'),
      );
    }

    void visit(dom.Node node) {
      if (node is dom.Text) {
        if (key != null) body.write(node.text.replaceAll(RegExp(r'\s+'), ' '));
        return;
      }
      if (node is! dom.Element) return;
      final tag = node.localName;
      if (const {'script', 'style', 'noscript', 'svg', 'button'}.contains(tag)) return;
      if (const {'hr', 'footer', 'nav'}.contains(tag)) {
        finish();
        return;
      }
      if (tag == 'a') {
        final label = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        if (label == 'Read more') return;
        final uri = Uri.tryParse(node.attributes['href'] ?? '');
        final url = uri == null ? null : listUrl.resolveUri(uri);
        final found = url == null ? null : _jobPath.firstMatch(url.path)?[1];
        if (label == 'Save to favourites' || found != null) finish();
        if (found != null &&
            label.isNotEmpty &&
            url != null &&
            url.scheme == 'https' &&
            url.host == _host &&
            url.port == 443 &&
            url.userInfo.isEmpty) {
          key = found;
          title = label;
        }
        return;
      }
      final block = const {'p', 'div', 'li', 'section', 'br', 'article'}.contains(tag);
      if (block && key != null) body.writeln();
      for (final child in node.nodes) {
        visit(child);
      }
      if (block && key != null) body.writeln();
    }

    final root = doc.body;
    if (root != null) visit(root);
    finish();
    return out.values.toList();
  }
}

/// The sites Udyoga can watch, by id.
const watchSites = <String, WatchSite>{
  'hscni': HscJobsSite(),
  'nics': NorthernIrelandCivilServiceSite(),
  'leeds-uni': LeedsUniSite(),
  'dwp': DwpJobsSite(),
};

/// What one site-watch run found.
class SiteWatchResult {
  /// Every post that passed a rule, once.
  final postings = <Posting>[];

  /// The rules each post passed, by "site:id".
  final rulesFor = <String, List<String>>{};
  final problems = <String>[];
  final coverage = <String>[];

  /// Sites asked, and how many failed.
  var asked = 0, failed = 0;

  /// Posts read from the sites, before the rules.
  var listed = 0;
}

/// Runs all active rules for a site against the same set of public pages.
class SiteWatch {
  SiteWatch(this.db, this.client, {this.clock, Map<String, WatchSite>? sites}) : sites = sites ?? watchSites;
  final AppDatabase db;
  final http.Client client;

  /// The time, for the politeness gap; tests pass a fake.
  final DateTime Function()? clock;
  final Map<String, WatchSite> sites;

  Future<SiteWatchResult> run(List<SiteWatchRule> rules) async {
    final out = SiteWatchResult();
    final fetcher = PoliteFetcher(db, client, clock: clock);
    final bySite = <String, List<SiteWatchRule>>{};
    for (final r in rules.where((r) => r.on)) {
      bySite.putIfAbsent(r.site, () => []).add(r);
    }
    for (final MapEntry(key: siteId, value: siteRules) in bySite.entries) {
      final site = sites[siteId];
      if (site == null) {
        out.problems.add('${siteRules.first.name}: Udyoga cannot read "$siteId" yet');
        continue;
      }
      out.asked++;
      try {
        final listed = await site.read(fetcher, out);
        out.listed += listed.length;
        if (listed.isEmpty) throw FeedException('listed no posts (the page may have changed)');
        for (final l in listed) {
          final names = [
            for (final r in siteRules)
              if (r.accepts(l)) r.name,
          ];
          if (names.isEmpty) continue;
          out.rulesFor['${l.site}:${l.id}'] = names;
          out.postings.add(l.toPosting(rules: names));
        }
      } on Object catch (e) {
        out.failed++;
        out.problems.add('${site.name}: ${feedProblem(e)}');
      }
    }
    return out;
  }
}

/// The watch rules, kept as one synced pref each (like watched employers),
/// so two devices editing different rules never clash.
extension SiteWatchBook on CareerBook {
  static const prefix = 'udyoga.sitewatch.';

  Future<List<SiteWatchRule>> siteWatchRules() async {
    final rows = await (db.select(db.prefs)..where((p) => p.id.like('$prefix%') & p.deleted.not())).get();
    return [
      for (final r in rows)
        if (SiteWatchRule.fromJson(decodeObject(r.value)) case final w
            when w.id.isNotEmpty && w.site.isNotEmpty)
          w,
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  }

  Future<void> saveSiteWatchRule(SiteWatchRule r) => setPref('$prefix${r.id}', r.toJson());

  Future<void> removeSiteWatchRule(String id) => remove(db.prefs, '$prefix$id');

  /// Brings in rules from the career file, by id, the way
  /// [WatchBook.importWatchedEmployers] does: a rule the user removed stays
  /// removed, and the user's own edits stand until the file's rule changes.
  Future<int> importSiteWatchRules(List<SiteWatchRule> seeds) => db.transaction(() async {
    var wrote = 0;
    for (final s in seeds) {
      if (s.id.isEmpty || s.site.isEmpty) continue;
      final key = '$prefix${s.id}';
      final known = await (db.select(db.prefs)..where((p) => p.id.equals(key))).getSingleOrNull();
      final mark = s.fingerprint;
      if (known != null &&
          (known.deleted || SiteWatchRule.fromJson(decodeObject(known.value)).seed == mark)) {
        continue;
      }
      await save(
        db.prefs,
        PrefsCompanion.insert(
          id: key,
          value: jsonEncode(s.copyWith(seed: mark).toJson()),
          deleted: const Value(false),
        ),
        key,
      );
      wrote++;
    }
    return wrote;
  });
}
