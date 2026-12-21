import 'package:brahma_core/brahma_core.dart' hide Release, UpdateException, checksumsName, updaterProvider;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';

import '../app/providers.dart';
import '../db/database.dart';
import '../domain/postcodes.dart' show jobWorkplacePostcode, normalisePostcode;
import '../domain/travel.dart';
import 'common.dart';
import 'current_location.dart';
import 'nearby.dart';
import 'shift_travel.dart';

/// Whether pages show OpenStreetMap tiles inline. Widget tests override this
/// to false so they never attempt live tile requests.
final inlineMapsProvider = Provider<bool>((ref) => true);

IconData travelModeIcon(TravelMode m) => switch (m) {
  TravelMode.car => Icons.directions_car_outlined,
  TravelMode.bike => Icons.directions_bike_outlined,
  TravelMode.foot => Icons.directions_walk_outlined,
};

Future<void> _saveJobPostcode(WidgetRef ref, String jobId, String postcode) async {
  await ref.read(sessionProvider).book.saveWorkplacePostcode(jobId, postcode);
  if (ref.context.mounted) ref.invalidate(areaPostcodesProvider);
}

/// Interactive OpenStreetMap picker returning the tapped [GeoPoint], or null.
Future<GeoPoint?> pickPointOnMap(BuildContext context, {GeoPoint? initial}) =>
    Navigator.of(context).push(MaterialPageRoute<GeoPoint>(builder: (_) => _MapPickerPage(initial: initial)));

class _MapPickerPage extends StatefulWidget {
  const _MapPickerPage({this.initial});
  final GeoPoint? initial;

  @override
  State<_MapPickerPage> createState() => _MapPickerPageState();
}

class _MapPickerPageState extends State<_MapPickerPage> {
  late GeoPoint? _picked = widget.initial;

  @override
  Widget build(BuildContext context) {
    final centre = _picked ?? widget.initial ?? (lat: 54.0, lon: -2.5);
    return Scaffold(
      appBar: AppBar(
        title: const Text('Pick a spot on the map'),
        actions: [
          TextButton(
            onPressed: _picked == null ? null : () => Navigator.of(context).pop(_picked),
            child: const Text('Use this spot'),
          ),
        ],
      ),
      body: Stack(
        children: [
          FlutterMap(
            options: MapOptions(
              initialCenter: LatLng(centre.lat, centre.lon),
              initialZoom: _picked == null ? 6 : 14,
              onTap: (_, at) => setState(() => _picked = (lat: at.latitude, lon: at.longitude)),
            ),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'dev.brahma.udyoga',
              ),
              if (_picked case final p?)
                MarkerLayer(
                  markers: [
                    Marker(
                      point: LatLng(p.lat, p.lon),
                      width: 40,
                      height: 40,
                      alignment: Alignment.topCenter,
                      child: Icon(Icons.location_pin, color: Theme.of(context).colorScheme.primary, size: 40),
                    ),
                  ],
                ),
            ],
          ),
          Positioned(
            left: 12,
            right: 12,
            bottom: 16,
            child: Card(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Text(
                  _picked == null
                      ? 'Tap the map to place a pin.'
                      : 'Pin: ${_picked!.lat.toStringAsFixed(5)}, ${_picked!.lon.toStringAsFixed(5)}. '
                            'Tap again to move it.',
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Dialog to add or edit a saved commute place by postcode, town or map pin.
Future<SavedPlace?> askSavedPlace(BuildContext context, WidgetRef ref, {SavedPlace? editing}) async {
  final name = TextEditingController(text: editing?.label ?? '');
  final where = TextEditingController(text: editing?.postcode ?? '');
  GeoPoint? pinned = editing?.point;
  var pendingLocation = false;
  final showMap = ref.read(inlineMapsProvider);
  SavedPlace? saved;

  await showFormDialog(
    context,
    title: editing == null ? 'Add a place' : 'Edit ${editing.label}',
    action: editing == null ? 'Add' : 'Save',
    fields: (setState) => [
      const Text(
        'Saving a place enables automatic routes when opening UK jobs. Workplace postcodes go to postcodes.io, both locations go to routing.openstreetmap.de, and OpenStreetMap supplies map tiles. Turn this off in Commute map settings.',
      ),
      Field(name, 'Name', hint: "Home, Partner's work…", autofocus: editing == null),
      Field(
        where,
        'Postcode or town',
        hint: 'SW1A 1AA or Belfast',
        helper: pinned != null && where.text.trim().isEmpty
            ? 'Pinned at ${pinned!.lat.toStringAsFixed(4)}, ${pinned!.lon.toStringAsFixed(4)}'
            : 'Only what you type is sent to postcodes.io (or OpenStreetMap) to find its position.',
      ),
      CurrentLocationButton(
        onPending: (pending) => pendingLocation = pending,
        onUse: (point) => setState(() {
          pinned = point;
          where.clear();
        }),
      ),
      if (showMap)
        Builder(
          builder: (ctx) => Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () async {
                final picked = await pickPointOnMap(ctx, initial: pinned);
                if (picked != null && ctx.mounted) {
                  setState(() {
                    pinned = picked;
                    where.clear();
                  });
                }
              },
              icon: const Icon(Icons.pin_drop_outlined, size: 18),
              label: const Text('Pick on map'),
            ),
          ),
        ),
    ],
    onSave: () async {
      if (pendingLocation) return 'Finish the location lookup and use or discard the new pin first.';
      final q = where.text.trim();
      GeoPoint? point = pinned;
      var postcode = '';
      var fallbackLabel = '';
      if (q.isNotEmpty) {
        final found = await ref.read(placeLookupProvider).whereIs(q);
        if (found == null) return 'Could not find "$q". Try a full UK postcode or pick on the map.';
        point = (lat: found.lat, lon: found.lon);
        postcode = found.postcode;
        fallbackLabel = found.label;
      }
      if (point == null) return 'Enter a postcode or town, or pick a spot on the map.';
      if (!ref.context.mounted) return 'Close and reopen this form to save your place.';
      final label = name.text.trim().isNotEmpty
          ? name.text.trim()
          : (fallbackLabel.isNotEmpty ? fallbackLabel : 'Home');
      final place = SavedPlace(
        id: editing?.id ?? newId(),
        label: label,
        lat: point.lat,
        lon: point.lon,
        postcode: postcode,
      );
      await ref.mutate(
        (s) => s.book.updateCommuteSettings((current) {
          final nextPlaces = [
            for (final p in current.places)
              if (p.id == place.id) place else p,
            if (!current.places.any((p) => p.id == place.id)) place,
          ];
          final primaryId = current.primaryPlaceId.isNotEmpty ? current.primaryPlaceId : place.id;
          return current.copyWith(places: nextPlaces, primaryPlaceId: primaryId);
        }),
      );
      saved = place;
      return null;
    },
  );
  return saved;
}

/// Interactive route map showing [from] -> [to] with [route] line and an
/// Expand button for full-screen viewing.
class CommuteRouteMap extends StatelessWidget {
  const CommuteRouteMap({
    super.key,
    required this.from,
    required this.to,
    required this.jobTitle,
    required this.mode,
    this.route,
    this.approx = false,
    this.onExpand,
    this.nearbyMarkers = const [],
  });

  final SavedPlace from;
  final GeoPoint to;
  final String jobTitle;
  final TravelMode mode;
  final TravelRoute? route;
  final bool approx;
  final VoidCallback? onExpand;
  final List<Marker> nearbyMarkers;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fromPt = LatLng(from.lat, from.lon);
    final toPt = LatLng(to.lat, to.lon);
    final linePoints = route != null && route!.line.length >= 2
        ? [for (final p in route!.line) LatLng(p.lat, p.lon)]
        : <LatLng>[];
    final fitPoints = [fromPt, toPt, ...linePoints];
    return Stack(
      children: [
        FlutterMap(
          options: MapOptions(
            initialCameraFit: CameraFit.coordinates(
              coordinates: fitPoints,
              padding: const EdgeInsets.all(42),
              maxZoom: 15,
            ),
          ),
          children: [
            TileLayer(
              urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
              userAgentPackageName: 'dev.brahma.udyoga',
            ),
            if (linePoints.isNotEmpty)
              PolylineLayer(
                polylines: [
                  Polyline(
                    points: linePoints,
                    color: scheme.primary,
                    strokeWidth: 5,
                    borderColor: scheme.surface,
                    borderStrokeWidth: 2,
                  ),
                ],
              )
            else
              PolylineLayer(
                polylines: [
                  Polyline(
                    points: [fromPt, toPt],
                    color: scheme.secondary,
                    strokeWidth: 3,
                    pattern: StrokePattern.dashed(segments: const [8, 6]),
                  ),
                ],
              ),
            MarkerLayer(
              markers: [
                ...nearbyMarkers,
                Marker(
                  point: fromPt,
                  width: 36,
                  height: 36,
                  alignment: Alignment.topCenter,
                  child: Tooltip(
                    message: from.label,
                    child: Icon(Icons.home_rounded, color: scheme.secondary, size: 30),
                  ),
                ),
                Marker(
                  point: toPt,
                  width: 36,
                  height: 36,
                  alignment: Alignment.topCenter,
                  child: Tooltip(
                    message: approx ? '$jobTitle (approx)' : jobTitle,
                    child: Icon(Icons.work_rounded, color: scheme.primary, size: 30),
                  ),
                ),
              ],
            ),
          ],
        ),
        Positioned(
          left: 8,
          bottom: 8,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.surface.withValues(alpha: 0.85),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text('© OpenStreetMap', style: Theme.of(context).textTheme.labelSmall),
            ),
          ),
        ),
        if (onExpand != null)
          Positioned(
            top: 8,
            right: 8,
            child: IconButton.filledTonal(
              tooltip: 'Expand map',
              icon: const Icon(Icons.open_in_full, size: 18),
              onPressed: onExpand,
            ),
          ),
      ],
    );
  }
}

class _FullCommuteMapPage extends ConsumerStatefulWidget {
  const _FullCommuteMapPage({
    required this.from,
    required this.to,
    required this.jobTitle,
    required this.initialMode,
    required this.approx,
    required this.daysPerWeek,
    required this.pencePerMile,
    this.initialRoute,
  });

  final SavedPlace from;
  final GeoPoint to;
  final String jobTitle;
  final TravelMode initialMode;
  final bool approx;
  final int daysPerWeek;
  final double pencePerMile;
  final TravelRoute? initialRoute;

  @override
  ConsumerState<_FullCommuteMapPage> createState() => _FullCommuteMapPageState();
}

class _FullCommuteMapPageState extends ConsumerState<_FullCommuteMapPage> {
  late TravelMode _mode = widget.initialMode;
  late TravelRoute? _route = widget.initialRoute;
  String _note = '';
  bool _loading = false;

  Future<void> _fetch(TravelMode mode) async {
    setState(() {
      _mode = mode;
      _route = null;
      _loading = true;
      _note = '';
    });
    try {
      final got = await ref.read(travelTimesProvider).route(mode, widget.from.point, widget.to);
      if (!mounted || _mode != mode) return;
      setState(() {
        _route = got;
        _note = got == null ? 'No route found by ${mode.label.toLowerCase()}.' : '';
      });
    } on TravelUnavailable catch (e) {
      if (mounted && _mode == mode) setState(() => _note = e.message);
    } finally {
      if (mounted && _mode == mode) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final route = _route;
    return Scaffold(
      appBar: AppBar(title: Text('${widget.jobTitle} from ${widget.from.label}')),
      body: Column(
        children: [
          Expanded(
            child: CommuteRouteMap(
              key: ValueKey('${_mode.name}-${route?.line.length ?? 0}'),
              from: widget.from,
              to: widget.to,
              jobTitle: widget.jobTitle,
              mode: _mode,
              route: route,
              approx: widget.approx,
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      for (final m in TravelMode.values)
                        ChoiceChip(
                          avatar: Icon(travelModeIcon(m), size: 18),
                          label: Text(m.label),
                          selected: _mode == m,
                          onSelected: (_) => _fetch(m),
                        ),
                      OutlinedButton.icon(
                        onPressed: () => openUri(context, transitDirectionsUrl(widget.from.point, widget.to)),
                        icon: const Icon(Icons.directions_transit_outlined, size: 18),
                        label: const Text('Bus & train directions'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  if (_loading)
                    const LinearProgressIndicator()
                  else if (route != null)
                    _MetricsSummary(
                      metrics: estimateCommute(
                        mode: _mode,
                        oneWayMinutes: route.minutes,
                        oneWayKm: route.km,
                        daysPerWeek: widget.daysPerWeek,
                        pencePerMile: widget.pencePerMile,
                      ),
                      mode: _mode,
                      daysPerWeek: widget.daysPerWeek,
                      pencePerMile: widget.pencePerMile,
                    )
                  else if (_note.isNotEmpty)
                    Text(_note),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MetricsSummary extends StatelessWidget {
  const _MetricsSummary({
    required this.metrics,
    required this.mode,
    required this.daysPerWeek,
    required this.pencePerMile,
  });

  final CommuteMetrics metrics;
  final TravelMode mode;
  final int daysPerWeek;
  final double pencePerMile;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final rush = metrics.rushHourRange;
    final fuel = metrics.monthlyFuelGbp;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${minutesText(metrics.oneWayMinutes)} · ${milesText(metrics.oneWayKm)} '
          '(${kmText(metrics.oneWayKm)}) by ${mode.label.toLowerCase()}',
          style: t.titleSmall,
        ),
        const SizedBox(height: 2),
        if (rush != null)
          Text(
            'Peak / rush-hour estimate: ${minutesText(rush.low)}–${minutesText(rush.high)}',
            style: t.bodySmall?.copyWith(color: muted),
          ),
        Text(
          'Weekly commute ($daysPerWeek ${daysPerWeek == 1 ? 'day' : 'days'}): '
          '${metrics.weeklyHours.toStringAsFixed(1)} hrs/wk',
          style: t.bodySmall?.copyWith(color: muted),
        ),
        if (fuel != null)
          Text(
            'Estimated fuel: £${fuel.round()}/month (at ${pencePerMile.round()}p/mi)',
            style: t.bodySmall?.copyWith(color: muted),
          ),
      ],
    );
  }
}

/// On a job page: shows commute time, distance, route map (when inline maps
/// are on), rush-hour estimate, weekly hours, monthly fuel cost and a
/// bus/train directions link.
class CommuteCard extends ConsumerStatefulWidget {
  const CommuteCard(this.job, {super.key});
  final Job job;

  @override
  ConsumerState<CommuteCard> createState() => _CommuteCardState();
}

class _CommuteCardState extends ConsumerState<CommuteCard> {
  String _placeKey = '';
  ResolvedPlace? _resolved;
  bool _resolving = false;
  bool _resolveFailed = false;

  String? _selectedOriginId;
  TravelMode? _selectedMode;
  String _routeKey = '';
  TravelRoute? _route;
  bool _routing = false;
  String _routeError = '';

  String _workplaceKey(String typed) {
    final j = widget.job;
    return '${j.id}|${j.location}|${j.country}|${j.description}|$typed';
  }

  Future<void> _ensureResolved(String typedPostcode) async {
    final j = widget.job;
    final key = _workplaceKey(typedPostcode);
    if (key == _placeKey) return;
    _placeKey = key;
    setState(() {
      _resolved = null;
      _resolving = true;
      _resolveFailed = false;
      _routeKey = '';
      _route = null;
      _routeError = '';
    });
    try {
      final found = await ref
          .read(placeLookupProvider)
          .forJob(
            location: j.location,
            description: j.description,
            country: j.country,
            typedPostcode: typedPostcode,
          );
      if (!mounted || key != _placeKey) return;
      setState(() => _resolved = found);
    } on Object {
      if (!mounted || key != _placeKey) return;
      setState(() => _resolveFailed = true);
    } finally {
      if (mounted && key == _placeKey) setState(() => _resolving = false);
    }
  }

  Future<void> _ensureRoute(SavedPlace origin, ResolvedPlace dest, TravelMode mode) async {
    final key = '${origin.id}|${origin.lat},${origin.lon}|${dest.lat},${dest.lon}|${mode.name}';
    if (key == _routeKey) return;
    _routeKey = key;
    setState(() {
      _route = null;
      _routing = true;
      _routeError = '';
    });
    try {
      final got = await ref.read(travelTimesProvider).route(mode, origin.point, (
        lat: dest.lat,
        lon: dest.lon,
      ));
      if (!mounted || key != _routeKey) return;
      setState(() {
        _route = got;
        _routeError = got == null ? 'No route found by ${mode.label.toLowerCase()}.' : '';
      });
    } on TravelUnavailable catch (e) {
      if (!mounted || key != _routeKey) return;
      setState(() => _routeError = e.message);
    } finally {
      if (mounted && key == _routeKey) setState(() => _routing = false);
    }
  }

  Future<void> _editPostcode(String current) async {
    final text = TextEditingController(text: current);
    await showFormDialog(
      context,
      title: 'Workplace postcode',
      fields: (_) => [
        Field(
          text,
          'Postcode',
          hint: 'SW1A 1AA',
          helper: 'Used for Commute and Area profile. Only the postcode is sent to postcodes.io.',
          autofocus: true,
        ),
      ],
      onSave: () async {
        final raw = text.text.trim();
        final p = normalisePostcode(raw);
        if (raw.isNotEmpty && p.isEmpty) return 'Type a full UK postcode, such as SW1A 1AA.';
        await _saveJobPostcode(ref, widget.job.id, p);
        if (mounted) setState(() => _placeKey = '');
        return null;
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(commuteSettingsProvider).value;
    if (settings == null ||
        !settings.on ||
        (widget.job.country.isNotEmpty && widget.job.country.toUpperCase() != 'GB')) {
      return const SizedBox.shrink();
    }

    final overrides = ref.watch(areaPostcodesProvider);
    if (overrides.hasError) {
      return TextButton(
        onPressed: () => ref.invalidate(areaPostcodesProvider),
        child: const Text('Retry workplace postcode'),
      );
    }
    final typedMap = overrides.value;
    if (typedMap == null || overrides.isLoading) return const SizedBox.shrink();
    final typed = typedMap[widget.job.id] ?? '';
    final advertPc = jobWorkplacePostcode(
      location: widget.job.location,
      description: widget.job.description,
      country: widget.job.country,
    );
    final effectivePostcode = typed.isNotEmpty ? typed : advertPc;

    final origin =
        settings.places.where((p) => p.id == _selectedOriginId).firstOrNull ?? settings.primaryPlace;
    final mode = _selectedMode ?? settings.defaultMode;
    if (origin != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(commuteSettingsProvider).value?.on == true) _ensureResolved(typed);
      });
    }
    final dest = _placeKey == _workplaceKey(typed) ? _resolved : null;

    if (origin != null && dest != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final current = ref.read(commuteSettingsProvider).value;
        if (current != null &&
            current.on &&
            current.places.contains(origin) &&
            ref.read(areaPostcodesProvider).value?[widget.job.id] == typedMap[widget.job.id]) {
          _ensureRoute(origin, dest, mode);
        }
      });
    }

    final t = Theme.of(context).textTheme;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final route =
        origin != null &&
            dest != null &&
            _routeKey == '${origin.id}|${origin.lat},${origin.lon}|${dest.lat},${dest.lon}|${mode.name}'
        ? _route
        : null;
    final showInlineMap = ref.watch(inlineMapsProvider);

    return SectionCard(
      key: const ValueKey('commute-card'),
      title: 'Commute',
      trailing: TextButton(
        onPressed: () => _editPostcode(effectivePostcode),
        child: Text(effectivePostcode.isEmpty ? 'Set postcode' : 'Change postcode'),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (origin == null) ...[
            const Text('Add your home location to see commute times, distance and route for this job.'),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: () => askSavedPlace(context, ref),
                icon: const Icon(Icons.add_location_alt_outlined, size: 18),
                label: const Text('Add home location'),
              ),
            ),
          ] else if (_resolving) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 6),
            Text('Finding workplace location…', style: t.bodySmall?.copyWith(color: muted)),
          ] else if (dest == null) ...[
            Text(
              _resolveFailed
                  ? 'Could not look up the workplace location right now.'
                  : 'Set a UK workplace postcode above to measure the commute.',
            ),
            if (_resolveFailed)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _placeKey = ''),
                  child: const Text('Retry'),
                ),
              ),
          ] else ...[
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  'From ${origin.label} to ${dest.label}',
                  style: t.bodyMedium?.copyWith(fontWeight: FontWeight.w500),
                ),
                if (dest.approx)
                  const Chip(
                    label: Text('approx'),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
              ],
            ),
            if (settings.places.length > 1) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final p in settings.places)
                    ChoiceChip(
                      label: Text(p.label),
                      selected: p.id == origin.id,
                      onSelected: (_) => setState(() {
                        _selectedOriginId = p.id;
                        _routeKey = '';
                      }),
                    ),
                  ActionChip(
                    avatar: const Icon(Icons.add, size: 16),
                    label: const Text('Add a place'),
                    onPressed: () => askSavedPlace(context, ref),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 10),
            NearbyPanel(
              workplace: (lat: dest.lat, lon: dest.lon),
              route: route,
              mapBuilder: (markers) => showInlineMap
                  ? SizedBox(
                      height: 240,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: CommuteRouteMap(
                          key: ValueKey((origin.point, dest.lat, dest.lon, mode, route)),
                          nearbyMarkers: markers,
                          from: origin,
                          to: (lat: dest.lat, lon: dest.lon),
                          jobTitle: widget.job.title,
                          mode: mode,
                          route: route,
                          approx: dest.approx,
                          onExpand: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) => _FullCommuteMapPage(
                                from: origin,
                                to: (lat: dest.lat, lon: dest.lon),
                                jobTitle: widget.job.title,
                                initialMode: mode,
                                approx: dest.approx,
                                daysPerWeek: settings.daysPerWeek,
                                pencePerMile: settings.pencePerMile,
                                initialRoute: route,
                              ),
                            ),
                          ),
                        ),
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final m in TravelMode.values)
                  ChoiceChip(
                    avatar: Icon(travelModeIcon(m), size: 18),
                    label: Text(m.label),
                    selected: mode == m,
                    onSelected: (_) => setState(() {
                      _selectedMode = m;
                      _routeKey = '';
                    }),
                  ),
                OutlinedButton.icon(
                  onPressed: () =>
                      openUri(context, transitDirectionsUrl(origin.point, (lat: dest.lat, lon: dest.lon))),
                  icon: const Icon(Icons.directions_transit_outlined, size: 18),
                  label: const Text('Bus & train directions'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_routing)
              const Padding(padding: EdgeInsets.symmetric(vertical: 6), child: LinearProgressIndicator())
            else if (route != null)
              _MetricsSummary(
                metrics: estimateCommute(
                  mode: mode,
                  oneWayMinutes: route.minutes,
                  oneWayKm: route.km,
                  daysPerWeek: settings.daysPerWeek,
                  pencePerMile: settings.pencePerMile,
                ),
                mode: mode,
                daysPerWeek: settings.daysPerWeek,
                pencePerMile: settings.pencePerMile,
              )
            else if (_routeError.isNotEmpty) ...[
              Text(
                '$_routeError (Straight line: '
                '${milesText(straightLineKm(origin.point, (lat: dest.lat, lon: dest.lon)))})',
                style: t.bodySmall,
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => setState(() => _routeKey = ''),
                  child: const Text('Retry'),
                ),
              ),
            ],
            const SizedBox(height: 6),
            Text(
              'Routes from routing.openstreetmap.de (OpenStreetMap). Only map coordinates are sent; '
              'Bus & train directions opens Google Maps with both locations.',
              style: t.bodySmall?.copyWith(color: muted),
            ),
            ShiftPanel(origin.point, (lat: dest.lat, lon: dest.lon)),
          ],
        ],
      ),
    );
  }
}

/// Settings card for the commute map, saved places and cost assumptions.
class CommuteSettingsCard extends ConsumerWidget {
  const CommuteSettingsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(commuteSettingsProvider);
    if (settings.hasError) {
      return TextButton(
        onPressed: () => ref.invalidate(commuteSettingsProvider),
        child: const Text('Retry commute settings'),
      );
    }
    final s = settings.value;
    if (s == null || settings.isLoading) return const LinearProgressIndicator();
    Future<void> save(CommuteSettings Function(CommuteSettings) change) =>
        ref.mutate((x) => x.book.updateCommuteSettings(change));

    return SectionCard(
      title: 'Commute map',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SwitchListTile(
            key: const ValueKey('settings.commuteOn'),
            contentPadding: EdgeInsets.zero,
            title: const Text('Show commute map on jobs'),
            subtitle: const Text(
              'Shows route, travel time, rush-hour estimate, weekly hours and fuel cost from your saved places. '
              'Saved places stay on this device. Postcodes go to postcodes.io. Towns you enter may also go to OpenStreetMap Nominatim. '
              'With a saved place, opening jobs sends route coordinates to routing.openstreetmap.de. OpenStreetMap supplies map tiles.',
            ),
            value: s.on,
            onChanged: (v) => save((current) => current.copyWith(on: v)),
          ),
          if (supportsCurrentLocation) const CurrentLocationSetting(),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: Text('Saved places', style: Theme.of(context).textTheme.titleSmall)),
              TextButton.icon(
                key: const ValueKey('settings.commuteAddPlace'),
                onPressed: () => askSavedPlace(context, ref),
                icon: const Icon(Icons.add_location_alt_outlined, size: 18),
                label: const Text('Add a place'),
              ),
            ],
          ),
          if (s.places.isEmpty)
            const Padding(
              padding: EdgeInsets.only(bottom: 8),
              child: Text('No saved places yet. Add your home (or a partner\'s work) to measure commutes.'),
            )
          else
            for (final p in s.places)
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(p.id == s.primaryPlace?.id ? Icons.home : Icons.place_outlined),
                title: Text(p.label),
                subtitle: Text(
                  p.postcode.isNotEmpty
                      ? p.postcode
                      : '${p.lat.toStringAsFixed(4)}, ${p.lon.toStringAsFixed(4)}',
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Edit ${p.label}',
                      icon: const Icon(Icons.edit_outlined, size: 18),
                      onPressed: () => askSavedPlace(context, ref, editing: p),
                    ),
                    IconButton(
                      tooltip: 'Remove ${p.label}',
                      icon: const Icon(Icons.delete_outline, size: 18),
                      onPressed: () {
                        save((current) {
                          final next = current.places.where((x) => x.id != p.id).toList();
                          final primary = current.primaryPlaceId == p.id
                              ? (next.firstOrNull?.id ?? '')
                              : current.primaryPlaceId;
                          return current.copyWith(places: next, primaryPlaceId: primary);
                        });
                      },
                    ),
                  ],
                ),
                onTap: () => save((current) => current.copyWith(primaryPlaceId: p.id)),
              ),
          const SizedBox(height: 8),
          Choice<String>(
            label: 'Default mode',
            value: s.defaultMode.name,
            options: {for (final m in TravelMode.values) m.name: m.label},
            onChanged: (v) => save((current) => current.copyWith(defaultMode: TravelMode.of(v))),
          ),
          const SizedBox(height: 8),
          Choice<String>(
            label: 'Commute days per week',
            value: '${s.daysPerWeek}',
            options: {for (var d = 1; d <= 7; d++) '$d': '$d ${d == 1 ? 'day' : 'days'}'},
            onChanged: (v) => save((current) => current.copyWith(daysPerWeek: int.tryParse(v) ?? 5)),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(child: Text('Car fuel rate: ${s.pencePerMile.round()}p per mile')),
              TextButton(onPressed: () => _editFuelRate(context, ref, s), child: const Text('Change')),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _editFuelRate(BuildContext context, WidgetRef ref, CommuteSettings s) {
    final c = TextEditingController(text: s.pencePerMile.round().toString());
    return showFormDialog(
      context,
      title: 'Car fuel rate',
      fields: (_) => [
        Field(
          c,
          'Pence per mile',
          autofocus: true,
          helper: 'Used to estimate monthly fuel cost (round trips × 4.33 weeks). Default is 18p/mi.',
        ),
      ],
      onSave: () async {
        final v = double.tryParse(c.text.trim());
        if (v == null || !v.isFinite || v < 0 || v > 200) return 'Enter a number between 0 and 200.';
        await ref.mutate((x) => x.book.updateCommuteSettings((current) => current.copyWith(pencePerMile: v)));
        return null;
      },
    );
  }
}
