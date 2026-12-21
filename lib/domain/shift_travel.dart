import 'dart:convert';

import 'package:http/http.dart' as http;

import 'json.dart';
import 'travel.dart';

Uri? timetableEndpoint(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment) {
    return null;
  }
  return uri;
}

typedef ShiftJourney = ({DateTime start, DateTime end, String steps, int? farePence});

/// A return fare is the cost for both directions on a single workday.
int? monthlyTravelPence(String returnFare, int daysPerWeek) {
  final text = returnFare.trim();
  if (daysPerWeek < 1 || daysPerWeek > 7 || !RegExp(r'^\d{1,6}(?:\.\d{1,2})?$').hasMatch(text)) return null;
  final parts = text.split('.');
  final pence =
      int.parse(parts.first) * 100 + (parts.length == 1 ? 0 : int.parse(parts.last.padRight(2, '0')));
  return (pence * daysPerWeek * 52 / 12).round();
}

/// A shared ticket applies to multiple legs under the same FareProductUse
/// id. Do not guess which fare applies to alternative or restricted tickets.
int? _ticketPrice(List<Json> legs) {
  final tickets = <String, int>{};
  for (final leg in legs) {
    final uses = leg['fareProducts'];
    if (uses is! List || uses.length != 1) return null;
    final use = obj(uses.single);
    final id = str(use['id']);
    final product = obj(use['product']);
    if (id.isEmpty ||
        product['__typename'] != 'DefaultFareProduct' ||
        product['riderCategory'] != null ||
        product['medium'] != null) {
      return null;
    }
    final price = obj(product['price']);
    final amount = price['amount'];
    if (obj(price['currency'])['code'] != 'GBP' ||
        amount is! num ||
        !amount.isFinite ||
        amount < 0 ||
        amount > 999999) {
      return null;
    }
    final pence = (amount * 100).round();
    if ((amount * 100 - pence).abs() > 0.00001 || (tickets.containsKey(id) && tickets[id] != pence)) {
      return null;
    }
    tickets[id] = pence;
  }
  return tickets.isEmpty ? null : tickets.values.reduce((a, b) => a + b);
}

const maxReturnWindow = Duration(hours: 12);

bool validReturnWindow(DateTime shiftEnd, DateTime homeBy) =>
    homeBy.isAfter(shiftEnd) && homeBy.difference(shiftEnd) <= maxReturnWindow;

DateTime? _instant(Object? raw) {
  final text = str(raw);
  if (!RegExp(r'(Z|[+-]\d\d:\d\d)$').hasMatch(text)) return null;
  return DateTime.tryParse(text)?.toLocal();
}

Future<List<ShiftJourney>> shiftJourneys(
  http.Client client, {
  required Uri endpoint,
  required GeoPoint from,
  required GeoPoint to,
  required DateTime time,
  required bool arriveBy,
  DateTime? shiftEnd,
}) async {
  if (timetableEndpoint(endpoint.toString()) == null) throw const FormatException();
  if (shiftEnd != null && (!arriveBy || !validReturnWindow(shiftEnd, time))) {
    throw const FormatException('Choose a home deadline within 12 hours of the end of the shift.');
  }
  const ticketFields = r'''
    fareProducts { id product {
      __typename
      ... on DefaultFareProduct {
        riderCategory { __typename } medium { __typename }
        price { amount currency { code } }
      }
    } }
  ''';
  const query = r'''
    query Shift($origin: PlanLabeledLocationInput!, $destination: PlanLabeledLocationInput!, $when: PlanDateTimeInput!, $window: Duration) {
      planConnection(origin: $origin, destination: $destination, dateTime: $when, searchWindow: $window, first: 10) {
        routingErrors { code }
        edges { node { start end legs { mode route { shortName longName } from { name } to { name } TICKETS } } }
      }
    }
  ''';
  Map<String, Object> point(GeoPoint p) => {
    'location': {
      'coordinate': {'latitude': p.lat, 'longitude': p.lon},
    },
  };
  Future<Json> requestTrips({required bool fares}) async {
    final request = http.Request('POST', endpoint)
      ..followRedirects = false
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        'query': query.replaceFirst('TICKETS', fares ? ticketFields : ''),
        'variables': {
          if (shiftEnd != null) 'window': 'PT${time.difference(shiftEnd).inSeconds}S',
          'origin': point(from),
          'destination': point(to),
          'when': {arriveBy ? 'latestArrival' : 'earliestDeparture': time.toUtc().toIso8601String()},
        },
      });
    final response = await client.send(request).timeout(const Duration(seconds: 20));
    final bytes = <int>[];
    final elapsed = Stopwatch()..start();
    await for (final chunk in response.stream.timeout(const Duration(seconds: 5))) {
      if (response.statusCode != 200 ||
          bytes.length + chunk.length > 512000 ||
          elapsed.elapsed > const Duration(seconds: 10)) {
        throw const FormatException();
      }
      bytes.addAll(chunk);
    }
    if (response.statusCode != 200) throw const FormatException();
    return decodeObject(utf8.decode(bytes));
  }

  var body = await requestTrips(fares: true);
  // A server with an older fare schema may still support timetable data.
  if (objs(
    body['errors'],
  ).any((e) => RegExp('fareProducts|DefaultFareProduct|riderCategory|medium').hasMatch(str(e['message'])))) {
    body = await requestTrips(fares: false);
  }
  final connection = obj(obj(body['data'])['planConnection']);
  final edges = connection['edges'];
  if (edges is! List || objs(body['errors']).isNotEmpty || objs(connection['routingErrors']).isNotEmpty) {
    throw const FormatException();
  }
  final results = <ShiftJourney>[];
  for (final edge in objs(edges)) {
    final node = obj(edge['node']);
    final start = _instant(node['start']);
    final end = _instant(node['end']);
    if (start == null || end == null || !end.isAfter(start)) continue;
    if (arriveBy ? end.isAfter(time) : start.isBefore(time)) continue;
    if (shiftEnd != null && start.isBefore(shiftEnd)) continue;
    if ((arriveBy ? time.difference(start) : end.difference(time)) > const Duration(days: 1)) continue;
    final steps = <String>[];
    final legs = <Json>[];
    var supported = true;
    for (final leg in objs(node['legs'])) {
      final mode = str(leg['mode']);
      if (!const {'BUS', 'RAIL', 'TRAM', 'SUBWAY', 'FERRY', 'COACH', 'TROLLEYBUS', 'METRO'}.contains(mode)) {
        if (mode != 'WALK') supported = false;
        continue;
      }
      legs.add(leg);
      final route = obj(leg['route']);
      final line = str(route['shortName']).isEmpty ? str(route['longName']) : str(route['shortName']);
      final a = str(obj(leg['from'])['name']), b = str(obj(leg['to'])['name']);
      steps.add('$mode $line · $a → $b');
    }
    if (steps.isNotEmpty && supported) {
      results.add((start: start, end: end, steps: steps.join('\n'), farePence: _ticketPrice(legs)));
    }
  }
  results.sort((a, b) => arriveBy ? b.start.compareTo(a.start) : a.start.compareTo(b.start));
  return results;
}
