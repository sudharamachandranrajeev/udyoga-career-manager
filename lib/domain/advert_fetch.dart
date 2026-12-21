/// Direct job-advert fetcher for links added manually in Udyoga.
///
/// Fetches public job pages safely (no denied job boards, no private/local
/// hosts, manual redirect re-validation, DNS lookup + IP pinning to prevent
/// DNS rebinding, bounded size and overall timeout), resolves Trac
/// `EmbeddedJobsBoard.js` hashbang routes (`#!/job/...`) through the site's
/// declared public feed, and extracts schema.org `JobPosting` markup or
/// structured advert text.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'ats.dart';
import 'feeds.dart';
import 'json.dart';
import 'page_reader.dart';
import 'recipes.dart' show isFetchDenied;

const _maxBodyBytes = 2 * 1024 * 1024;
const _maxTextChars = 40000;
const _maxRedirects = 5;
const _fetchTimeout = Duration(seconds: 15);
const _headers = {
  'accept': 'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8',
  'user-agent': 'Udyoga/1.0 (+https://github.com/sudharamachandranrajeev/udyoga-career-manager)',
};

typedef HostLookup = Future<List<InternetAddress>> Function(String host);

/// A job advert fetched directly from its public URL.
class FetchedAdvert {
  const FetchedAdvert({
    required this.url,
    required this.title,
    required this.text,
    this.posting,
    this.details = const [],
  });

  final String url;
  final String title;
  final String text;

  /// Populated when schema.org `JobPosting` or structured Trac markup was found.
  final Posting? posting;
  final List<String> details;

  /// Keep advert facts and document references when an advisor
  /// returns a shorter summary. No document is downloaded.
  String withDetails(String description) {
    final base = description.trim().isEmpty ? text : description;
    final existing = const LineSplitter().convert(base).map((line) => line.trim()).toSet();
    final extra = details.where((line) => !existing.contains(line));
    return [base, ...extra].join('\n');
  }
}

List<String> _details(dom.Element? section, String url) {
  if (section == null) return const [];
  final fields = _dlFields(section);
  final lines = <String>[];
  for (final label in [
    'Grade',
    'Band',
    'Pay band',
    'Salary',
    'Contract',
    'Contract type',
    'Hours',
    'Working pattern',
  ]) {
    final value = fields[label.toLowerCase()];
    if (value != null && value.length <= 300) lines.add('$label: $value');
  }
  final page = Uri.tryParse(url);
  if (page == null || page.scheme != 'https' || page.userInfo.isNotEmpty) return lines;
  final documents = <String>{};
  for (final a in section.querySelectorAll('a[href]').take(200)) {
    var skip = false;
    for (dom.Element? e = a; e != null; e = e.parent) {
      if (const {'form', 'nav', 'footer'}.contains(e.localName) || e.attributes.containsKey('hidden')) {
        skip = true;
        break;
      }
    }
    if (skip) continue;
    final raw = a.attributes['href']!.trim();
    // Relative links may refer to another origin on an embedded board.
    if (raw.length > 500 || !raw.startsWith('https://')) continue;
    final link = Uri.tryParse(raw);
    if (link == null ||
        link.userInfo.isNotEmpty ||
        link.host != page.host ||
        link.hasPort ||
        link.hasQuery ||
        link.hasFragment ||
        !RegExp(r'^/[\w./-]+\.(pdf|docx?)$', caseSensitive: false).hasMatch(link.path)) {
      continue;
    }
    documents.add(link.toString());
    if (documents.length == 10) break;
  }
  return [...lines, for (final link in documents) 'Document: $link'];
}

/// Fetches a job advert from [rawUrl], resolving Trac embedded hashbang boards
/// when present. Returns null when the URL is unsafe, blocked by a challenge,
/// or does not look like a job advert.
///
/// Supplying [client] is intended for tests/custom transports and bypasses
/// DNS lookup and IP pinning. Production callers should omit [client].
Future<FetchedAdvert?> fetchAdvert(String rawUrl, {http.Client? client, HostLookup? lookup}) async {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || !_isSafePublicHttpUrl(uri)) return null;
  final effectiveLookup = lookup ?? (client == null ? InternetAddress.lookup : null);
  try {
    final pageBody = await _getBody(uri.removeFragment(), client: client, lookup: effectiveLookup);
    if (pageBody == null || _looksLikeChallenge(pageBody)) return null;

    if (uri.fragment.startsWith('!/')) {
      final embedUri = tracEmbedRequest(uri.toString(), pageBody);
      if (embedUri != null && _isSafePublicHttpUrl(embedUri)) {
        final feedBody = await _getBody(embedUri, client: client, lookup: effectiveLookup);
        if (feedBody != null && !_looksLikeChallenge(feedBody)) {
          final content = str(decodeObject(feedBody)['content']);
          if (content.isNotEmpty) {
            final fallbackEmployer = _fallbackEmployer(uri, pageBody);
            final extracted = extractAdvertFromHtml(
              content,
              url: uri.toString(),
              fallbackEmployer: fallbackEmployer,
            );
            if (extracted != null) return extracted;
          }
        }
      }
    }

    return extractAdvertFromHtml(
      pageBody,
      url: uri.toString(),
      fallbackEmployer: _fallbackEmployer(uri, pageBody),
    );
  } on Object {
    return null;
  }
}

/// Resolves the public Trac `EmbeddedJobsBoard.js` JSON feed URI for a
/// hashbang job URL (such as `https://trust.nhs.uk/vacancies/#!/job/UK/...`),
/// or null if [pageHtml] does not embed a Trac board or the origin is unsafe.
Uri? tracEmbedRequest(String pageUrl, String pageHtml) {
  final uri = Uri.tryParse(pageUrl.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return null;
  if (!uri.fragment.startsWith('!/')) return null;

  final doc = html_parser.parse(pageHtml);
  dom.Element? script;
  for (final s in doc.querySelectorAll('script')) {
    final id = s.id;
    final src = (s.attributes['src'] ?? '').toLowerCase();
    if (id == 'TracFeed' || src.contains('embeddedjobsboard.js')) {
      script = s;
      break;
    }
  }
  if (script == null) return null;

  final rawSrc = (script.attributes['src'] ?? '').trim();
  final boardId = (script.attributes['data-jobsboardid'] ?? '').trim();
  if (rawSrc.isEmpty || boardId.isEmpty) return null;

  final scriptUri = uri.removeFragment().resolve(rawSrc);
  if (scriptUri.scheme != 'https' || scriptUri.host.isEmpty) return null;

  final feedHost = _bareHost(scriptUri.host);
  final pageHost = _bareHost(uri.host);
  final allowedHost =
      feedHost == pageHost ||
      feedHost == 'trac.jobs' ||
      feedHost.endsWith('.trac.jobs') ||
      feedHost == 'healthjobsuk.com' ||
      feedHost.endsWith('.healthjobsuk.com');
  if (!allowedHost || !_isSafePublicHttpUrl(scriptUri)) return null;

  final origin = Uri(scheme: 'https', host: scriptUri.host, port: scriptUri.hasPort ? scriptUri.port : null);
  final route = uri.fragment.substring(1).split('#').first;
  if (!route.startsWith('/') || route.startsWith('//')) return null;
  final resolved = origin.resolve(route);
  if (resolved.scheme != 'https' || _bareHost(resolved.host) != feedHost || resolved.port != scriptUri.port) {
    return null;
  }
  final mergedQuery = <String, String>{
    ...resolved.queryParameters,
    'feedid': boardId,
    'SelfServiceRequest': 'true',
  };
  return resolved.replace(queryParameters: mergedQuery, fragment: '');
}

/// Extracts a [FetchedAdvert] from HTML, preferring schema.org `JobPosting`
/// markup and Trac `#hj-job` summaries before falling back to main page text.
/// Returns null when the HTML neither carries a structured job posting nor
/// reads like a job advert.
FetchedAdvert? extractAdvertFromHtml(String html, {required String url, String fallbackEmployer = ''}) {
  if (html.trim().isEmpty || _looksLikeChallenge(html)) return null;

  final ldPosting = jobPostingsIn(html, pageUrl: url).firstOrNull;
  final postingFromLd = ldPosting != null && ldPosting.title.trim().isNotEmpty
      ? (ldPosting.company.trim().isEmpty && fallbackEmployer.isNotEmpty
            ? Posting(
                source: ldPosting.source,
                sourceId: ldPosting.sourceId,
                title: ldPosting.title,
                company: fallbackEmployer,
                location: ldPosting.location,
                country: ldPosting.country,
                remote: ldPosting.remote,
                salaryMin: ldPosting.salaryMin,
                salaryMax: ldPosting.salaryMax,
                currency: ldPosting.currency,
                salaryText: ldPosting.salaryText,
                url: ldPosting.url,
                description: ldPosting.description,
                posted: ldPosting.posted,
                closing: ldPosting.closing,
              )
            : ldPosting)
      : null;

  final doc = html_parser.parse(html);
  for (final tag in ['script', 'style', 'noscript', 'svg', 'template']) {
    for (final el in doc.querySelectorAll(tag)) {
      el.remove();
    }
  }

  final tracSection = doc.querySelector('#hj-job');
  if (tracSection != null) {
    final text = _capText(_renderElement(tracSection));
    final heading =
        (tracSection.querySelector('.hj-job-title h2')?.text ??
                doc.querySelector('.hj-job-title h2')?.text ??
                '')
            .trim();
    final fields = _dlFields(tracSection);
    final tracPosting = _tracPosting(
      url: url,
      title: heading,
      fields: fields,
      fallbackEmployer: fallbackEmployer,
      description: text,
    );
    final posting = postingFromLd ?? tracPosting;
    if (posting != null || looksLikeAdvert(text)) {
      return FetchedAdvert(
        url: url,
        title: posting?.title ?? heading,
        text: text,
        posting: posting,
        details: _details(tracSection, url),
      );
    }
  }

  final main = doc.querySelector('main') ?? doc.querySelector('article');
  final mainText = main == null ? '' : _renderElement(main);
  final rawText = _wordCount(mainText) >= 80
      ? mainText
      : (doc.body == null ? _renderElement(doc.documentElement ?? doc) : _renderElement(doc.body!));
  final text = _capText(rawText);

  if (postingFromLd == null && !looksLikeAdvert(text)) return null;
  final title =
      postingFromLd?.title ??
      (doc.querySelector('h1')?.text ?? doc.querySelector('title')?.text ?? '').trim();
  return FetchedAdvert(
    url: url,
    title: title,
    text: text,
    posting: postingFromLd,
    details: _details(main, url),
  );
}

Future<String?> _getBody(Uri startUri, {http.Client? client, HostLookup? lookup}) async {
  var current = startUri;
  for (var hop = 0; hop <= _maxRedirects; hop++) {
    if (!_isSafePublicHttpUrl(current)) return null;
    InternetAddress? pinnedIp;
    if (lookup != null) {
      final host = _bareHost(current.host);
      final literal = InternetAddress.tryParse(host);
      final addrs = literal != null ? [literal] : await lookup(host).timeout(_fetchTimeout);
      if (addrs.isEmpty || addrs.any(_isPrivateAddress)) return null;
      pinnedIp = addrs.first;
    }

    final hopClient = client ?? _pinnedClient(pinnedIp);
    final ownsHop = client == null;
    try {
      final req = http.Request('GET', current)
        ..followRedirects = false
        ..headers.addAll(_headers);
      final streamed = await hopClient.send(req).timeout(_fetchTimeout);
      final status = streamed.statusCode;
      if (status == 301 || status == 302 || status == 303 || status == 307 || status == 308) {
        await streamed.stream.drain<void>().catchError((_) {});
        final location = streamed.headers['location']?.trim() ?? '';
        if (location.isEmpty || hop >= _maxRedirects) return null;
        current = current.resolve(location).removeFragment();
        continue;
      }
      if (status != 200) {
        await streamed.stream.drain<void>().catchError((_) {});
        return null;
      }
      final bytes = await _readCapped(streamed.stream).timeout(_fetchTimeout);
      final contentType = (streamed.headers['content-type'] ?? '').toLowerCase();
      if (contentType.contains('latin1') || contentType.contains('iso-8859-1')) {
        return latin1.decode(bytes);
      }
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      if (ownsHop) hopClient.close();
    }
  }
  return null;
}

http.Client _pinnedClient(InternetAddress? pinnedIp) {
  final io = HttpClient()
    ..connectionTimeout = _fetchTimeout
    ..autoUncompress = true;
  if (pinnedIp != null) {
    io.connectionFactory = (Uri uri, String? proxyHost, int? proxyPort) async {
      final task = await Socket.startConnect(pinnedIp, uri.port);
      if (uri.scheme == 'https') {
        final host = _bareHost(uri.host);
        return ConnectionTask.fromSocket(
          task.socket.then((s) => SecureSocket.secure(s, host: host)),
          task.cancel,
        );
      }
      return task;
    };
  }
  return IOClient(io);
}

Future<Uint8List> _readCapped(Stream<List<int>> stream) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    final remaining = _maxBodyBytes - builder.length;
    if (remaining <= 0) break;
    if (chunk.length <= remaining) {
      builder.add(chunk);
    } else {
      builder.add(chunk.sublist(0, remaining));
      break;
    }
  }
  return builder.takeBytes();
}

bool _looksLikeChallenge(String body) {
  final sample = body.length > 250000 ? body.substring(0, 250000) : body;
  return sample.contains('_cf_chl_opt') ||
      sample.contains('/cdn-cgi/challenge-platform') ||
      RegExp(r'<title>\s*Just a moment\.{0,3}\s*</title>', caseSensitive: false).hasMatch(sample);
}

String _bareHost(String rawHost) {
  final lower = rawHost.toLowerCase().trim();
  final stripped = lower.startsWith('[') && lower.endsWith(']')
      ? lower.substring(1, lower.length - 1)
      : lower;
  return stripped.replaceFirst(RegExp(r'\.+$'), '');
}

bool _isSafePublicHttpUrl(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return false;
  if (uri.userInfo.isNotEmpty) return false;
  final rawHost = uri.host.toLowerCase().trim();
  if (rawHost.isEmpty || rawHost.contains('%')) return false;
  final bare = _bareHost(rawHost);
  if (bare.isEmpty) return false;
  if (isFetchDenied(bare)) return false;
  if (bare == 'localhost' || bare.endsWith('.localhost') || bare.endsWith('.local')) return false;

  // Reject bare integer, hex integer, or non-canonical numeric dotted forms
  // (e.g. 0177.0.0.1, 127.1, 0x7f.0.0.1).
  if (RegExp(r'^\d+$').hasMatch(bare) || RegExp(r'^0x[0-9a-f]+$').hasMatch(bare)) return false;
  if (RegExp(r'^[0-9a-fx.]+$').hasMatch(bare) && bare.contains('.')) {
    final parts = bare.split('.');
    if (parts.length != 4) return false;
    for (final p in parts) {
      if (!RegExp(r'^(0|[1-9]\d{0,2})$').hasMatch(p)) return false;
      final n = int.tryParse(p);
      if (n == null || n > 255) return false;
    }
  }

  final ip = InternetAddress.tryParse(bare);
  if (ip != null) return !_isPrivateAddress(ip);
  return true;
}

bool _isPrivateAddress(InternetAddress ip) {
  final bytes = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv4 && bytes.length == 4) {
    final a = bytes[0], b = bytes[1], c = bytes[2];
    if (a == 0 || a == 10 || a == 127) return true;
    if (a == 100 && b >= 64 && b <= 127) return true; // CGNAT 100.64.0.0/10
    if (a == 169 && b == 254) return true; // link-local
    if (a == 172 && b >= 16 && b <= 31) return true; // RFC 1918
    if (a == 192 && b == 0 && (c == 0 || c == 2)) return true; // IETF / TEST-NET-1
    if (a == 192 && b == 168) return true; // RFC 1918
    if (a == 198 && (b == 18 || b == 19)) return true; // benchmarking 198.18.0.0/15
    if (a == 198 && b == 51 && c == 100) return true; // TEST-NET-2
    if (a == 203 && b == 0 && c == 113) return true; // TEST-NET-3
    if (a >= 224) return true; // multicast, reserved, broadcast
    return false;
  }
  if (ip.type == InternetAddressType.IPv6 && bytes.length == 16) {
    final isLoopback = bytes.take(15).every((x) => x == 0) && bytes[15] == 1;
    final isUnspecified = bytes.every((x) => x == 0);
    if (isLoopback || isUnspecified) return true;
    // fc00::/7 (ULA), fe80::/10 (link-local), ff00::/8 (multicast)
    if ((bytes[0] & 0xfe) == 0xfc) return true;
    if (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80) return true;
    if (bytes[0] == 0xff) return true;
    // IPv4-mapped (::ffff:a.b.c.d) and IPv4-compatible (::a.b.c.d)
    final isV4Mapped = bytes.take(10).every((x) => x == 0) && bytes[10] == 0xff && bytes[11] == 0xff;
    final isV4Compat = bytes.take(12).every((x) => x == 0);
    if (isV4Mapped || isV4Compat) {
      return _isPrivateAddress(InternetAddress.fromRawAddress(bytes.sublist(12)));
    }
    // 64:ff9b::/96 and 64:ff9b:1::/48 (NAT64)
    if (bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b) return true;
    // 2002::/16 (6to4), 2001::/32 (Teredo), 2001:db8::/32 (documentation)
    if (bytes[0] == 0x20 && bytes[1] == 0x02) return true;
    if (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x00 && bytes[3] == 0x00) return true;
    if (bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8) return true;
    return false;
  }
  return true;
}

String _fallbackEmployer(Uri uri, String wrapperHtml) {
  final route = uri.fragment.startsWith('!/') ? uri.fragment.substring(1).split('?').first : uri.path;
  final m = RegExp(r'^/job/UK/[^/]+/[^/]+/([^/]+)/', caseSensitive: false).firstMatch(route);
  if (m != null) {
    String raw;
    try {
      raw = Uri.decodeComponent(m.group(1)!);
    } on ArgumentError {
      raw = m.group(1)!;
    }
    final decoded = raw.replaceAll('_', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (decoded.isNotEmpty) return decoded;
  }
  final doc = html_parser.parse(wrapperHtml);
  final siteName = (doc.querySelector('meta[property="og:site_name"]')?.attributes['content'] ?? '').trim();
  if (siteName.isNotEmpty) return siteName;
  final title = (doc.querySelector('title')?.text ?? '').trim();
  if (title.isEmpty) return '';
  final parts = title.split(RegExp(r'\s[|–-]\s')).map((p) => p.trim()).where((p) => p.isNotEmpty).toList();
  return parts.length > 1 ? parts.last : '';
}

Map<String, String> _dlFields(dom.Element root) {
  final out = <String, String>{};
  for (final dl in root.querySelectorAll('dl')) {
    String? currentKey;
    for (final child in dl.children) {
      final tag = child.localName;
      if (tag == 'dt') {
        currentKey = _collapseInline(child.text).replaceFirst(RegExp(r':\s*$'), '').toLowerCase();
      } else if (tag == 'dd' && currentKey != null && currentKey.isNotEmpty) {
        final value = _collapseInline(child.text);
        if (value.isNotEmpty && !out.containsKey(currentKey)) {
          out[currentKey] = value;
        }
        currentKey = null;
      }
    }
  }
  return out;
}

Posting? _tracPosting({
  required String url,
  required String title,
  required Map<String, String> fields,
  required String fallbackEmployer,
  required String description,
}) {
  if (title.isEmpty) return null;
  final employer = _firstOf(fields, [
    'employer',
    'organisation',
    'organization',
    'company',
  ]).ifEmpty(fallbackEmployer);
  final site = _firstOf(fields, ['site', 'location', 'base']);
  final town = _firstOf(fields, ['town', 'city']);
  final location = [site, town].where((s) => s.isNotEmpty).toSet().join(', ');
  final salaryText = _firstOf(fields, ['salary', 'pay', 'pay band', 'wage']);
  final (low, high) = salaryIn(salaryText.isNotEmpty ? salaryText : description);
  final closingRaw = _firstOf(fields, ['closing', 'closing date', 'closes']);
  final closing = _parseUkDate(closingRaw) ?? closingIn(closingRaw) ?? closingIn(description);
  final postedRaw = _firstOf(fields, ['posted', 'date posted', 'advertised']);
  final posted = _parseUkDate(postedRaw);

  return Posting(
    source: 'manual',
    sourceId: url,
    title: title,
    company: employer,
    location: location,
    country: 'GB',
    salaryText: salaryText,
    salaryMin: low,
    salaryMax: high,
    currency: low == null ? '' : 'GBP',
    url: url,
    description: description,
    posted: posted,
    closing: closing,
  );
}

String _firstOf(Map<String, String> fields, List<String> keys) {
  for (final k in keys) {
    final v = fields[k];
    if (v != null && v.isNotEmpty) return v;
  }
  return '';
}

String? _parseUkDate(String raw) {
  if (raw.isEmpty) return null;
  final iso = RegExp(r'(\d{4})-(\d{2})-(\d{2})').firstMatch(raw);
  if (iso != null) {
    final d = iso.group(0)!;
    if (isDay(d)) return d;
  }
  final uk = RegExp(r'(\d{1,2})/(\d{1,2})/(\d{4})').firstMatch(raw);
  if (uk != null) {
    final day = uk.group(1)!.padLeft(2, '0');
    final month = uk.group(2)!.padLeft(2, '0');
    final year = uk.group(3)!;
    final candidate = '$year-$month-$day';
    if (isDay(candidate)) return candidate;
  }
  return null;
}

const _blockTags = {
  'address',
  'article',
  'aside',
  'blockquote',
  'dd',
  'div',
  'dl',
  'dt',
  'fieldset',
  'figcaption',
  'figure',
  'footer',
  'form',
  'h1',
  'h2',
  'h3',
  'h4',
  'h5',
  'h6',
  'header',
  'hr',
  'li',
  'main',
  'nav',
  'ol',
  'p',
  'pre',
  'section',
  'table',
  'tr',
  'ul',
};

String _renderElement(dom.Node root) {
  final out = StringBuffer();

  void newline() {
    if (out.isEmpty) return;
    final s = out.toString();
    if (!s.endsWith('\n')) out.write('\n');
  }

  void walk(dom.Node node) {
    if (node is dom.Text) {
      final t = node.text.replaceAll('\u00a0', ' ').replaceAll(RegExp(r'\s+'), ' ');
      if (t.trim().isEmpty) {
        if (out.isNotEmpty && !out.toString().endsWith('\n') && !out.toString().endsWith(' ')) {
          out.write(' ');
        }
      } else {
        out.write(t);
      }
      return;
    }
    if (node is! dom.Element) return;
    final tag = node.localName;
    if (tag == 'br') {
      newline();
      return;
    }
    if (tag == 'dl') {
      newline();
      String? key;
      for (final child in node.children) {
        if (child.localName == 'dt') {
          key = _collapseInline(child.text).replaceFirst(RegExp(r':\s*$'), '');
        } else if (child.localName == 'dd') {
          final value = _collapseInline(child.text);
          if ((key ?? '').isNotEmpty && value.isNotEmpty) {
            out.writeln('$key: $value');
          } else if (value.isNotEmpty) {
            out.writeln(value);
          }
          key = null;
        }
      }
      return;
    }
    final isBlock = _blockTags.contains(tag);
    if (isBlock) newline();
    for (final child in node.nodes) {
      walk(child);
    }
    if (isBlock) newline();
  }

  walk(root);

  final lines = out
      .toString()
      .split('\n')
      .map((l) => l.replaceAll(RegExp(r'[ \t]+'), ' ').trim())
      .where((l) => l.isNotEmpty);
  return lines.join('\n');
}

String _collapseInline(String s) => s.replaceAll('\u00a0', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

int _wordCount(String s) => s.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;

String _capText(String s) => s.length <= _maxTextChars ? s : s.substring(0, _maxTextChars);

extension on String {
  String ifEmpty(String fallback) => isEmpty ? fallback : this;
}
