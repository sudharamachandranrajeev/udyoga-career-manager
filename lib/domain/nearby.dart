import 'dart:convert';
import 'dart:math' as math;

import 'package:http/http.dart' as http;

import 'travel.dart';

/// Categories are fixed. No user or server text enters an Overpass query.
enum NearbyKind {
  food('Food', 'amenity', 'restaurant|fast_food|food_court'),
  groceries('Groceries', 'shop', 'supermarket|convenience|greengrocer|grocery|general'),
  indian('Indian groceries', 'shop', 'supermarket|convenience|grocery|general|spices|deli'),
  halal('Halal groceries', 'shop', 'supermarket|convenience|grocery|general|butcher|deli'),
  gym('Gym', 'leisure', 'fitness_centre|sports_centre'),
  gp('GP', 'amenity', 'doctors|clinic'),
  pharmacy('Pharmacy', 'amenity', 'pharmacy'),
  hospital('Hospital', 'amenity', 'hospital'),
  childcare('Childcare', 'amenity', 'childcare|kindergarten'),
  school('Schools', 'amenity', 'school'),
  worship('Places of worship', 'amenity', 'place_of_worship'),
  park('Parks', 'leisure', 'park'),
  cafe('Cafés', 'amenity', 'cafe'),
  parking('Parking', 'amenity', 'parking|parking_entrance'),
  charging('EV charging', 'amenity', 'charging_station'),
  bank('Banks', 'amenity', 'bank');

  const NearbyKind(this.label, this.key, this.tagPattern);
  final String label, key, tagPattern;

  String get filter {
    final extra = switch (this) {
      indian => '["cuisine"~"indian",i]',
      halal => '["diet:halal"~"^(yes|only)\$"]',
      _ => '',
    };
    return '["$key"~"^($tagPattern)\$"]$extra';
  }

  bool matches(Map tags) {
    if (!tagPattern.split('|').contains(tags[key])) return false;
    return switch (this) {
      indian => tags['cuisine'] is String && (tags['cuisine'] as String).toLowerCase().contains('indian'),
      halal => const ['yes', 'only'].contains(tags['diet:halal']),
      _ => true,
    };
  }
}

Uri? nearbyEndpoint(String raw) {
  final text = raw.trim();
  if (text.length > 350 || !RegExp(r'^https://[a-zA-Z0-9.-]+/[\w/-]+$').hasMatch(text)) return null;
  final u = Uri.tryParse(text);
  if (u == null || u.host.length > 253 || !u.host.contains('.')) return null;
  final labels = u.host.split('.');
  if (!RegExp(r'^[a-z]{2,63}$').hasMatch(labels.last) ||
      const ['local', 'localhost', 'internal', 'lan', 'home', 'arpa'].contains(labels.last) ||
      labels.any((l) => !RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$').hasMatch(l))) {
    return null;
  }
  return u;
}

bool _valid(GeoPoint p) => p.lat.abs() <= 90 && p.lon.abs() <= 180;

String nearbyQuery({required GeoPoint workplace, required Set<NearbyKind> kinds, List<GeoPoint>? route}) {
  if (kinds.isEmpty || !_valid(workplace)) {
    throw const FormatException('Select places and a valid workplace.');
  }
  if (route != null && (route.length < 2 || route.any((p) => !_valid(p)))) {
    throw const FormatException('Calculate a route first.');
  }
  final points = route ?? [workplace];
  final n = math.min(100, points.length);
  final sampled = [
    for (var i = 0; i < n; i++) points[(i * (points.length - 1) / math.max(1, n - 1)).round()],
  ];
  final coordinates = sampled.map((p) => '${p.lat.toStringAsFixed(4)},${p.lon.toStringAsFixed(4)}').join(',');
  final around = '(around:${route == null ? 800 : 250},$coordinates)';
  final parts = kinds.map((k) => 'nwr${k.filter}$around;').join();
  return '[out:json][timeout:15];($parts);out body center 61;';
}

typedef NearbyPlace = ({String name, NearbyKind kind, GeoPoint point, double km});
typedef NearbyResults = ({List<NearbyPlace> places, bool limited});

NearbyResults parseNearby(String text, GeoPoint workplace, Set<NearbyKind> kinds) {
  final doc = jsonDecode(text);
  if (doc is! Map || doc['elements'] is! List || doc['remark'] != null) {
    throw const FormatException('Incomplete map data.');
  }
  final rows = doc['elements'] as List;
  final seen = <String>{};
  final places = <NearbyPlace>[];
  for (final row in rows.take(60)) {
    if (row is! Map || row['tags'] is! Map || row['id'] is! int) continue;
    final tags = row['tags'] as Map;
    final kind = kinds.where((k) => k.matches(tags)).firstOrNull;
    final point = row['center'] ?? row;
    if (kind == null || point is! Map || point['lat'] is! num || point['lon'] is! num) continue;
    final p = (lat: (point['lat'] as num).toDouble(), lon: (point['lon'] as num).toDouble());
    if (!_valid(p) || !seen.add('${row['type']}:${row['id']}')) continue;
    final raw = tags['name'];
    final name = raw is String && raw.length <= 120
        ? raw.replaceAll(RegExp(r'[\x00-\x1f\u202a-\u202e\u2066-\u2069]'), '').trim()
        : '';
    places.add((
      name: name.isEmpty ? kind.label : name,
      kind: kind,
      point: p,
      km: straightLineKm(workplace, p),
    ));
  }
  places.sort((a, b) => a.km.compareTo(b.km));
  return (places: places, limited: rows.length > 60);
}

Future<NearbyResults> searchNearby(
  http.Client client, {
  required String endpoint,
  required GeoPoint workplace,
  required Set<NearbyKind> kinds,
  List<GeoPoint>? route,
}) async {
  final uri = nearbyEndpoint(endpoint);
  if (uri == null) throw const FormatException('Choose a valid HTTPS Overpass endpoint.');
  final request = http.Request('POST', uri)
    ..followRedirects = false
    ..bodyFields = {'data': nearbyQuery(workplace: workplace, kinds: kinds, route: route)};
  final response = await client.send(request).timeout(const Duration(seconds: 20));
  final bytes = <int>[];
  final watch = Stopwatch()..start();
  await for (final chunk in response.stream.timeout(const Duration(seconds: 5))) {
    if (response.statusCode != 200 ||
        bytes.length + chunk.length > 512000 ||
        watch.elapsed > const Duration(seconds: 10)) {
      throw const FormatException('The map service returned an invalid response.');
    }
    bytes.addAll(chunk);
  }
  if (response.statusCode != 200) throw const FormatException('The map service failed.');
  return parseNearby(utf8.decode(bytes), workplace, kinds);
}
