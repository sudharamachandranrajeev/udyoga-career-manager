/// Commute settings, travel times and routes (OpenStreetMap community router:
/// routing.openstreetmap.de, run by FOSSGIS), workplace location lookup
/// (postcodes.io with Nominatim fallback), and commute filtering.
///
/// Automatic searches send workplace codes and route coordinates only.
/// Explicit place searches may also send the user's search text.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import '../db/database.dart';
import 'json.dart';
import 'polite.dart' show DailyCapReached;
import 'postcodes.dart';

/// Travel modes supported directly by routing.openstreetmap.de.
enum TravelMode {
  car('Car', 'routed-car', 'driving'),
  bike('Bike', 'routed-bike', 'cycling'),
  foot('Walk', 'routed-foot', 'walking');

  const TravelMode(this.label, this._server, this._profile);
  final String label, _server, _profile;

  static TravelMode of(String name) => values.where((m) => m.name == name).firstOrNull ?? car;
}

/// A geographic point (distinct name from `latlong2`'s `LatLng` class and
/// `postcodes.dart`'s `LatLng` typedef).
typedef GeoPoint = ({double lat, double lon});

/// The way by road or path from one point to another: its line on the map,
/// minutes and km.
typedef TravelRoute = ({List<GeoPoint> line, double minutes, double km});

/// A saved origin place (Home, Partner's work, etc.) kept on this device.
class SavedPlace {
  const SavedPlace({
    required this.id,
    required this.label,
    required this.lat,
    required this.lon,
    this.postcode = '',
  });

  factory SavedPlace.fromJson(Json j) => SavedPlace(
    id: str(j['id']),
    label: str(j['label']).trim(),
    lat: (numOf(j['lat']) ?? 0).toDouble(),
    lon: (numOf(j['lon']) ?? 0).toDouble(),
    postcode: normalisePostcode(str(j['postcode'])),
  );

  final String id;
  final String label;
  final double lat;
  final double lon;
  final String postcode;

  GeoPoint get point => (lat: lat, lon: lon);

  Json toJson() => {'id': id, 'label': label, 'lat': lat, 'lon': lon, 'postcode': postcode};

  SavedPlace copyWith({String? id, String? label, double? lat, double? lon, String? postcode}) => SavedPlace(
    id: id ?? this.id,
    label: label ?? this.label,
    lat: lat ?? this.lat,
    lon: lon ?? this.lon,
    postcode: postcode ?? this.postcode,
  );

  @override
  bool operator ==(Object other) =>
      other is SavedPlace &&
      other.id == id &&
      other.label == label &&
      other.lat == lat &&
      other.lon == lon &&
      other.postcode == postcode;

  @override
  int get hashCode => Object.hash(id, label, lat, lon, postcode);
}

/// Device-local commute preferences. Enabled by default.
class CommuteSettings {
  const CommuteSettings({
    this.on = true,
    this.places = const [],
    this.primaryPlaceId = '',
    this.defaultMode = TravelMode.car,
    this.daysPerWeek = 5,
    this.pencePerMile = 18.0,
  });

  factory CommuteSettings.fromJson(Json j) {
    final rawDays = intOf(j['daysPerWeek']) ?? 5;
    final rawPence = (numOf(j['pencePerMile']) ?? 18.0).toDouble();
    final places = [
      for (final o in objs(j['places']))
        if (str(o['id']).isNotEmpty && numOf(o['lat']) != null && numOf(o['lon']) != null)
          SavedPlace.fromJson(o),
    ];
    return CommuteSettings(
      on: j['on'] != false,
      places: places,
      primaryPlaceId: str(j['primaryPlaceId']),
      defaultMode: TravelMode.of(str(j['defaultMode'])),
      daysPerWeek: rawDays.clamp(1, 7),
      pencePerMile: rawPence.clamp(0.0, 200.0),
    );
  }

  final bool on;
  final List<SavedPlace> places;
  final String primaryPlaceId;
  final TravelMode defaultMode;
  final int daysPerWeek;
  final double pencePerMile;

  SavedPlace? get primaryPlace =>
      places.where((p) => p.id == primaryPlaceId).firstOrNull ?? places.firstOrNull;

  CommuteSettings copyWith({
    bool? on,
    List<SavedPlace>? places,
    String? primaryPlaceId,
    TravelMode? defaultMode,
    int? daysPerWeek,
    double? pencePerMile,
  }) => CommuteSettings(
    on: on ?? this.on,
    places: places ?? this.places,
    primaryPlaceId: primaryPlaceId ?? this.primaryPlaceId,
    defaultMode: defaultMode ?? this.defaultMode,
    daysPerWeek: (daysPerWeek ?? this.daysPerWeek).clamp(1, 7),
    pencePerMile: (pencePerMile ?? this.pencePerMile).clamp(0.0, 200.0),
  );

  Json toJson() => {
    'on': on,
    'places': [for (final p in places) p.toJson()],
    'primaryPlaceId': primaryPlaceId,
    'defaultMode': defaultMode.name,
    'daysPerWeek': daysPerWeek,
    'pencePerMile': pencePerMile,
  };
}

/// The router's fair-use policy asks for an identifying client; nothing personal.
const routerUserAgent = 'Udyoga/0.12 (career and job search app)';

/// Most points in one table request (the router's limit is 100).
const _batch = 80;

/// Travel times and routes from routing.openstreetmap.de, adapted from
/// Graha Anveshana.
class TravelTimes {
  TravelTimes(this._http, {this.spacing = const Duration(seconds: 1)});
  final http.Client _http;

  /// The pause between two requests to the router.
  final Duration spacing;
  final _cache = <String, double?>{};
  final _routes = <String, TravelRoute>{};
  DateTime _last = DateTime.fromMillisecondsSinceEpoch(0);

  static String _p(GeoPoint p) => '${p.lon.toStringAsFixed(5)},${p.lat.toStringAsFixed(5)}';
  static String _key(TravelMode m, GeoPoint from, GeoPoint to) => '${m.name}|${_p(from)}|${_p(to)}';

  static Object? _decode(String body) {
    try {
      return jsonDecode(body);
    } on FormatException {
      return null;
    }
  }

  /// The cached time from [from] to [to], if asked before.
  double? known(TravelMode m, GeoPoint from, GeoPoint to) => _cache[_key(m, from, to)];

  Future<void> _pace() async {
    final wait = spacing - DateTime.now().difference(_last);
    if (wait > Duration.zero) await Future<void>.delayed(wait);
    _last = DateTime.now();
  }

  /// Minutes from each of [from] to [to] by [mode], in order; null where the
  /// router found no route. Throws [TravelUnavailable] when unreachable.
  Future<List<double?>> minutes(TravelMode mode, List<GeoPoint> from, GeoPoint to) async {
    final missing = <GeoPoint>{
      for (final p in from)
        if (!_cache.containsKey(_key(mode, p, to))) p,
    }.toList();
    for (var i = 0; i < missing.length; i += _batch) {
      final part = missing.sublist(i, i + _batch > missing.length ? missing.length : i + _batch);
      await _pace();
      final coords = [to, ...part].map(_p).join(';');
      final url = Uri.parse(
        'https://routing.openstreetmap.de/${mode._server}/table/v1/${mode._profile}/$coords'
        '?destinations=0&sources=${[for (var k = 1; k <= part.length; k++) k].join(';')}&annotations=duration',
      );
      final http.Response r;
      try {
        r = await _http
            .get(url, headers: {'user-agent': routerUserAgent})
            .timeout(const Duration(seconds: 30));
      } on Exception {
        throw const TravelUnavailable('The travel time service did not answer.');
      }
      if (r.statusCode != 200) throw TravelUnavailable('The travel time service said ${r.statusCode}.');
      final rows = switch (_decode(r.body)) {
        {'code': 'Ok', 'durations': final List d} => d,
        _ => null,
      };
      if (rows is! List || rows.length != part.length) {
        throw const TravelUnavailable('The travel time service gave no times.');
      }
      for (final (k, p) in part.indexed) {
        final s = switch (rows[k]) {
          [final s, ...] => s,
          _ => null,
        };
        _cache[_key(mode, p, to)] = s is num ? s / 60 : null;
      }
    }
    return [for (final p in from) _cache[_key(mode, p, to)]];
  }

  /// Minutes from one origin [from] to each of [to] in batches; cached like
  /// [minutes].
  Future<List<double?>> minutesToEach(
    TravelMode mode,
    GeoPoint from,
    List<GeoPoint> to, {
    bool Function()? cancelled,
  }) async {
    final missing = <GeoPoint>{
      for (final p in to)
        if (!_cache.containsKey(_key(mode, from, p))) p,
    }.toList();
    for (var i = 0; i < missing.length; i += _batch) {
      final part = missing.sublist(i, i + _batch > missing.length ? missing.length : i + _batch);
      await _pace();
      if (cancelled?.call() ?? false) break;
      final coords = [from, ...part].map(_p).join(';');
      final url = Uri.parse(
        'https://routing.openstreetmap.de/${mode._server}/table/v1/${mode._profile}/$coords'
        '?sources=0&destinations=${[for (var k = 1; k <= part.length; k++) k].join(';')}&annotations=duration',
      );
      final http.Response r;
      try {
        r = await _http
            .get(url, headers: {'user-agent': routerUserAgent})
            .timeout(const Duration(seconds: 30));
      } on Exception {
        throw const TravelUnavailable('The travel time service did not answer.');
      }
      if (r.statusCode != 200) throw TravelUnavailable('The travel time service said ${r.statusCode}.');
      final row = switch (_decode(r.body)) {
        {'code': 'Ok', 'durations': [final first, ...]} => first,
        _ => null,
      };
      if (row is! List || row.length != part.length) {
        throw const TravelUnavailable('The travel time service gave no times.');
      }
      for (final (k, p) in part.indexed) {
        final s = row[k];
        _cache[_key(mode, from, p)] = s is num ? s / 60 : null;
      }
    }
    return [for (final p in to) _cache[_key(mode, from, p)]];
  }

  /// The route from [from] to [to] by [mode], cached; null where the router
  /// found none. Throws [TravelUnavailable] when unreachable.
  Future<TravelRoute?> route(TravelMode mode, GeoPoint from, GeoPoint to) async {
    final key = 'route|${_key(mode, from, to)}';
    if (_routes.containsKey(key)) return _routes[key];
    await _pace();
    final url = Uri.parse(
      'https://routing.openstreetmap.de/${mode._server}/route/v1/${mode._profile}/'
      '${_p(from)};${_p(to)}?overview=simplified&geometries=geojson',
    );
    final http.Response r;
    try {
      r = await _http.get(url, headers: {'user-agent': routerUserAgent}).timeout(const Duration(seconds: 30));
    } on Exception {
      throw const TravelUnavailable('The travel time service did not answer.');
    }
    if (r.statusCode != 200) throw TravelUnavailable('The travel time service said ${r.statusCode}.');
    final j = _decode(r.body);
    if (j == null) throw const TravelUnavailable('The travel time service gave no route.');
    TravelRoute? got;
    if (j case {'code': 'Ok', 'routes': [final Map best, ...]}) {
      final line = [
        if (best['geometry'] case {'coordinates': final List coords})
          for (final c in coords)
            if (c case [final num lon, final num lat]) (lat: lat.toDouble(), lon: lon.toDouble()),
      ];
      final s = best['duration'], m = best['distance'];
      if (line.length >= 2 && s is num && m is num) got = (line: line, minutes: s / 60, km: m / 1000);
    }
    if (got != null) {
      _routes[key] = got;
      _cache[_key(mode, from, to)] = got.minutes;
    }
    return got;
  }
}

class TravelUnavailable implements Exception {
  const TravelUnavailable(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Summary figures derived from a one-way commute.
class CommuteMetrics {
  const CommuteMetrics({
    required this.oneWayMinutes,
    required this.oneWayKm,
    required this.oneWayMiles,
    required this.weeklyHours,
    this.rushHourRange,
    this.monthlyFuelGbp,
  });

  final double oneWayMinutes;
  final double oneWayKm;
  final double oneWayMiles;
  final double weeklyHours;

  /// Driving peak range (1.25× to 1.45× free-flow time); null for bike/walk.
  final ({double low, double high})? rushHourRange;

  /// Estimated monthly fuel cost in GBP (driving only); null for bike/walk.
  final double? monthlyFuelGbp;
}

CommuteMetrics estimateCommute({
  required TravelMode mode,
  required double oneWayMinutes,
  required double oneWayKm,
  int daysPerWeek = 5,
  double pencePerMile = 18.0,
}) {
  final days = daysPerWeek.clamp(1, 7);
  final miles = oneWayKm * 0.621371;
  final isCar = mode == TravelMode.car;
  return CommuteMetrics(
    oneWayMinutes: oneWayMinutes,
    oneWayKm: oneWayKm,
    oneWayMiles: miles,
    weeklyHours: oneWayMinutes * 2 * days / 60,
    rushHourRange: isCar ? (low: oneWayMinutes * 1.25, high: oneWayMinutes * 1.45) : null,
    monthlyFuelGbp: isCar ? (miles * 2 * days * 4.33 * pencePerMile) / 100 : null,
  );
}

/// "25 min", "1 h 10 min".
String minutesText(double m) {
  final r = m.round();
  return r < 60 ? '$r min' : '${r ~/ 60} h${r % 60 == 0 ? '' : ' ${r % 60} min'}';
}

/// "11.4 mi".
String milesText(double km) => '${(km * 0.621371).toStringAsFixed(1)} mi';

/// "18.3 km".
String kmText(double km) => '${km.toStringAsFixed(1)} km';

/// Great-circle distance in km between [a] and [b].
double straightLineKm(GeoPoint a, GeoPoint b) => milesBetween(a.lat, a.lon, b.lat, b.lon) * 1.609344;

/// A Google Maps public-transport directions link from [from] to [to].
Uri transitDirectionsUrl(GeoPoint from, GeoPoint to) => Uri.https('www.google.com', '/maps/dir/', {
  'api': '1',
  'origin': '${from.lat},${from.lon}',
  'destination': '${to.lat},${to.lon}',
  'travelmode': 'transit',
});

/// A resolved workplace or saved-place position. [approx] is true when it
/// came from a postcode district (outcode) or town centre rather than a full
/// postcode or map pin.
typedef ResolvedPlace = ({double lat, double lon, String label, String postcode, bool approx});

typedef Workplace = ({String code, ResolvedPlace? cached});
typedef CommuteResult = ({Map<String, double?> minutes, String warning});

const _genericPlaces = {'uk', 'united kingdom', 'great britain', 'gb', 'remote', 'hybrid', 'home'};

/// Resolves UK postcodes (via cached [Postcodes]), outcodes, and town names
/// (via postcodes.io places with Nominatim fallback for Northern Ireland and
/// towns postcodes.io lacks).
class PlaceLookup {
  PlaceLookup(
    this._postcodes,
    this._http, {
    this.postcodesBase = postcodesApi,
    this.nominatimBase = 'https://nominatim.openstreetmap.org',
  });

  final Postcodes _postcodes;
  final http.Client _http;
  final String postcodesBase;
  final String nominatimBase;
  final _cache = <String, ResolvedPlace?>{};

  Future<ResolvedPlace?> whereIs(String query) async {
    final q = query.trim();
    if (q.isEmpty) return null;
    final key = q.toLowerCase();
    if (_cache.containsKey(key)) return _cache[key];

    ResolvedPlace? resolved;
    final pc = normalisePostcode(q);
    if (pc.isNotEmpty) {
      final row = await _postcodes.one(pc);
      if (row != null && row.latitude != null && row.longitude != null) {
        resolved = (
          lat: row.latitude!,
          lon: row.longitude!,
          label: row.district.isNotEmpty ? '$pc (${row.district})' : pc,
          postcode: pc,
          approx: false,
        );
      }
    } else if (RegExp(r'^[A-Za-z]{1,2}[0-9][A-Za-z0-9]?$').hasMatch(q)) {
      final outcode = q.toUpperCase();
      final body = await _getJson(Uri.parse('$postcodesBase/outcodes/${Uri.encodeComponent(outcode)}'));
      final r = obj(decodeObject(body)['result']);
      final lat = numOf(r['latitude']), lon = numOf(r['longitude']);
      if (lat != null && lon != null) {
        resolved = (lat: lat, lon: lon, label: outcode, postcode: '', approx: true);
      }
    } else {
      final body = await _getJson(Uri.parse('$postcodesBase/places?q=${Uri.encodeComponent(q)}&limit=1'));
      final first = objs(decodeObject(body)['result']).firstOrNull;
      if (first != null) {
        final lat = numOf(first['latitude']), lon = numOf(first['longitude']);
        if (lat != null && lon != null) {
          final name = str(first['name_1']).isNotEmpty ? str(first['name_1']) : q;
          resolved = (lat: lat, lon: lon, label: name, postcode: '', approx: true);
        }
      }
      resolved ??= await _fromNominatim(q);
    }

    if (resolved != null) _cache[key] = resolved;
    return resolved;
  }

  Future<ResolvedPlace?> _fromNominatim(String q) async {
    final uri = Uri.parse(
      '$nominatimBase/search?q=${Uri.encodeComponent(q)}&countrycodes=gb&format=json&limit=1',
    );
    final body = await _getJson(uri, userAgent: routerUserAgent);
    final list = decodeList(body);
    if (list.isEmpty || list.first is! Map) return null;
    final first = (list.first as Map).cast<String, Object?>();
    final lat = double.tryParse(str(first['lat']));
    final lon = double.tryParse(str(first['lon']));
    if (lat == null || lon == null) return null;
    final display = str(first['name']).isNotEmpty
        ? str(first['name'])
        : str(first['display_name']).split(',').first.trim();
    return (lat: lat, lon: lon, label: display.isNotEmpty ? display : q, postcode: '', approx: true);
  }

  Future<String> _getJson(Uri uri, {String? userAgent}) async {
    try {
      final r = await _http
          .get(uri, headers: {'accept': 'application/json', 'user-agent': ?userAgent})
          .timeout(const Duration(seconds: 20));
      if (r.statusCode != 200) return '';
      return utf8.decode(r.bodyBytes, allowMalformed: true);
    } on Exception {
      return '';
    }
  }

  /// The only parts of an advert we can send to a UK lookup service.
  /// A town is usable offline if the person previously searched for it.
  Workplace workplace({
    required String location,
    required String description,
    String country = '',
    String typedPostcode = '',
  }) {
    const unknown = (code: '', cached: null);
    final cc = country.trim().toUpperCase();
    if (cc.isNotEmpty && cc != 'GB') return unknown;
    final typed = normalisePostcode(typedPostcode);
    if (typed.isNotEmpty) return (code: typed, cached: null);
    final pc = jobWorkplacePostcode(location: location, description: description, country: cc);
    if (pc.isNotEmpty) return (code: pc, cached: null);
    final outcode = RegExp(r'\b[A-Z]{1,2}[0-9][A-Z0-9]?\b').firstMatch(location.toUpperCase())?.group(0);
    if (outcode != null) return (code: outcode, cached: null);
    return (code: '', cached: _cache[_cleanTown(location).toLowerCase()]);
  }

  Future<ResolvedPlace?> forJob({
    required String location,
    required String description,
    String country = '',
    String typedPostcode = '',
  }) async {
    final place = workplace(
      location: location,
      description: description,
      country: country,
      typedPostcode: typedPostcode,
    );
    if (place.code.isEmpty) return place.cached;
    return whereIs(place.code);
  }

  /// Resolve each distinct workplace once. Keep completed batches even if the
  /// next one hits the shared request allowance or a service is unavailable.
  Future<CommuteResult> commuteTimes({
    required Map<String, Workplace> workplaces,
    required GeoPoint origin,
    required TravelMode mode,
    required TravelTimes router,
    required bool Function() cancelled,
  }) async {
    const stopped = (minutes: <String, double?>{}, warning: '');
    final codes = {
      for (final w in workplaces.values)
        if (w.code.isNotEmpty) w.code,
    };
    final postcodes = codes.where((code) => normalisePostcode(code).isNotEmpty).toList();
    final points = <String, GeoPoint>{};
    var warning = '';
    for (var i = 0; i < postcodes.length; i += Postcodes.batch) {
      if (cancelled()) return stopped;
      try {
        final rows = await _postcodes.lookup(postcodes.skip(i).take(Postcodes.batch));
        for (final row in rows.values) {
          points[row.postcode] = (lat: row.latitude!, lon: row.longitude!);
        }
      } on DailyCapReached {
        warning = 'The daily postcode limit was reached. Try again tomorrow.';
        break;
      } on Exception {
        warning = 'Some workplace postcodes could not be checked.';
        break;
      }
    }
    for (final code in codes.where((code) => RegExp(r'^[A-Z]{1,2}[0-9][A-Z0-9]?$').hasMatch(code))) {
      if (cancelled()) return stopped;
      final found = await whereIs(code);
      if (found != null) {
        points[code] = (lat: found.lat, lon: found.lon);
      } else {
        warning = warning.isEmpty ? 'Some postcode districts could not be located.' : warning;
      }
    }
    if (cancelled()) return stopped;
    final byId = <String, GeoPoint>{};
    for (final entry in workplaces.entries) {
      final cached = entry.value.cached;
      final point = cached == null ? points[entry.value.code] : (lat: cached.lat, lon: cached.lon);
      if (point != null) byId[entry.key] = point;
    }
    try {
      await router.minutesToEach(mode, origin, byId.values.toList(), cancelled: cancelled);
    } on TravelUnavailable catch (e) {
      warning = e.message;
    }
    if (cancelled()) return stopped;
    return (
      minutes: {for (final e in byId.entries) e.key: router.known(mode, origin, e.value)},
      warning: warning,
    );
  }

  static String _cleanTown(String raw) {
    final parts = raw.split(RegExp(r'[,–\-/(]')).map((s) => s.trim()).where((s) => s.isNotEmpty);
    for (final p in parts) {
      final lower = p.toLowerCase();
      if (_genericPlaces.contains(lower)) continue;
      if (lower.startsWith('remote') || lower.startsWith('hybrid')) continue;
      return p;
    }
    return '';
  }
}

/// Filters [jobs] to those whose commute time is `<= maxMinutes`.
/// Jobs with no known commute time are excluded and counted in `unknown`.
({List<Job> matched, int unknown}) filterByMaxCommute(
  List<Job> jobs, {
  required Map<String, double?> minutesByJobId,
  required int? maxMinutes,
}) {
  if (maxMinutes == null) return (matched: jobs, unknown: 0);
  final matched = <Job>[];
  var unknown = 0;
  for (final j in jobs) {
    final m = minutesByJobId[j.id];
    if (m == null) {
      unknown++;
    } else if (m <= maxMinutes) {
      matched.add(j);
    }
  }
  return (matched: matched, unknown: unknown);
}
