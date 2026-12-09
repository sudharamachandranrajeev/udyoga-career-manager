/// UK postcodes to positions, for the employer finder's distances
/// (sponsorship plan S4). Lookups go to postcodes.io (Open Government
/// Licence data from the ONS and Ordnance Survey) through the polite
/// fetcher, many postcodes to a request, and each answer is kept in the
/// postcode_points table so a postcode is asked once. Only postcodes are
/// sent: of care services, and the one the person types for home.
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';

import '../db/database.dart';
import 'json.dart';
import 'polite.dart';

const postcodesApi = 'https://api.postcodes.io';

const postcodesCredit =
    'Postcode positions from postcodes.io: Contains OS data © Crown copyright and database right, '
    'Royal Mail data © Royal Mail copyright and database right, ONS data, Open Government Licence v3.0.';

/// [raw] as a UK postcode, upper case with one space before the inward
/// part ("zz11zz" gives "ZZ1 1ZZ"), or '' when it is not shaped like one.
String normalisePostcode(String raw) {
  final s = raw.toUpperCase().replaceAll(RegExp(r'[^A-Z0-9]'), '');
  if (!RegExp(r'^[A-Z]{1,2}[0-9][A-Z0-9]?[0-9][A-Z]{2}$').hasMatch(s)) return '';
  return '${s.substring(0, s.length - 3)} ${s.substring(s.length - 3)}';
}

/// The outward part ("ZZ1" of "ZZ1 1ZZ"), or ''.
String outcodeOf(String postcode) {
  final p = normalisePostcode(postcode);
  return p.isEmpty ? '' : p.split(' ').first;
}

/// Miles between two points on the earth (haversine).
double milesBetween(double lat1, double lon1, double lat2, double lon2) {
  const r = 3958.8;
  double rad(double d) => d * math.pi / 180;
  final dLat = rad(lat2 - lat1), dLon = rad(lon2 - lon1);
  final a =
      math.pow(math.sin(dLat / 2), 2) + math.cos(rad(lat1)) * math.cos(rad(lat2)) * math.pow(math.sin(dLon / 2), 2);
  return 2 * r * math.asin(math.min(1, math.sqrt(a)));
}

/// A position.
typedef LatLng = ({double lat, double lng});

/// postcodes.io, cached.
class Postcodes {
  Postcodes(this.db, this.fetcher, {this.base = postcodesApi, DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;
  final AppDatabase db;
  final PoliteFetcher fetcher;
  final String base;
  final DateTime Function() _clock;

  /// Requests a day at most (each asks up to [batch] postcodes).
  static const dailyCap = 60;
  static const batch = 100;
  static const use = 'postcodes';

  /// Nearby outcodes are asked again after this long.
  static const nearKeep = Duration(days: 30);

  String get _today => _clock().toIso8601String().substring(0, 10);

  /// The positions of [postcodes] that are known, from the table first and
  /// then from postcodes.io for the rest. A postcode the service does not
  /// know is remembered as unknown and left out.
  Future<Map<String, PostcodePoint>> lookup(Iterable<String> postcodes) async {
    final wanted = {
      for (final p in postcodes)
        if (normalisePostcode(p) case final n when n.isNotEmpty) n,
    };
    if (wanted.isEmpty) return const {};
    final out = <String, PostcodePoint>{};
    final list = wanted.toList();
    for (var i = 0; i < list.length; i += 500) {
      final part = list.sublist(i, math.min(i + 500, list.length));
      for (final r in await (db.select(db.postcodePoints)..where((p) => p.postcode.isIn(part))).get()) {
        out[r.postcode] = r;
      }
    }
    final missing = [
      for (final p in list)
        if (!out.containsKey(p)) p,
    ];
    for (var i = 0; i < missing.length; i += batch) {
      final part = missing.sublist(i, math.min(i + batch, missing.length));
      final text = await fetcher.postJson(
        Uri.parse('$base/postcodes'),
        {'postcodes': part},
        gap: const Duration(seconds: 1),
        use: use,
        dailyCap: dailyCap,
      );
      final got = <PostcodePoint>[];
      for (final item in objs(decodeObject(text)['result'])) {
        final q = normalisePostcode(str(item['query']));
        if (q.isEmpty) continue;
        final r = obj(item['result']);
        got.add(
          PostcodePoint(
            postcode: q,
            latitude: numOf(r['latitude']),
            longitude: numOf(r['longitude']),
            district: str(r['admin_district']),
            fetched: _today,
          ),
        );
      }
      await db.batch((b) => b.insertAll(db.postcodePoints, got, mode: InsertMode.insertOrReplace));
      for (final g in got) {
        out[g.postcode] = g;
      }
    }
    return {
      for (final e in out.entries)
        if (e.value.latitude != null && e.value.longitude != null) e.key: e.value,
    };
  }

  /// One postcode's position, or null when it is not known.
  Future<PostcodePoint?> one(String postcode) async => (await lookup([postcode]))[normalisePostcode(postcode)];

  /// The outcodes within about [metres] of [outcode] (postcodes.io allows
  /// up to 25 km), with their centres, kept for [nearKeep].
  Future<Map<String, LatLng>> nearOutcodes(String outcode, {int metres = 25000}) async {
    final key = 'udyoga.postcodes.near.$outcode.$metres';
    final cached = decodeObject(await db.localSetting(key) ?? '');
    final at = DateTime.tryParse(str(cached['at']));
    Iterable<Json> rows;
    if (at != null && _clock().difference(at) < nearKeep) {
      rows = objs(cached['rows']);
    } else {
      final text = await fetcher.get(
        Uri.parse('$base/outcodes/${Uri.encodeComponent(outcode)}/nearest?radius=$metres&limit=100'),
        accept: 'application/json',
        gap: const Duration(seconds: 1),
        use: use,
        dailyCap: dailyCap,
      );
      rows = [
        for (final r in objs(decodeObject(text)['result']))
          {'outcode': str(r['outcode']), 'lat': numOf(r['latitude']), 'lng': numOf(r['longitude'])},
      ];
      await db.setLocalSetting(key, jsonEncode({'at': _clock().toIso8601String(), 'rows': rows.toList()}));
    }
    return {
      for (final r in rows)
        if (numOf(r['lat']) case final lat?)
          if (numOf(r['lng']) case final lng?) str(r['outcode']).toUpperCase(): (lat: lat, lng: lng),
    };
  }
}
