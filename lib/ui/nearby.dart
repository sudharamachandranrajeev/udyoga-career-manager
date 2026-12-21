import 'package:brahma_core/brahma_core.dart' show SectionCard;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';

import '../app/providers.dart';
import '../domain/nearby.dart';
import '../domain/travel.dart';

const _switch = 'udyoga.nearby.on';
const _server = 'udyoga.nearby.endpoint';
final _settings = FutureProvider((ref) async {
  final db = ref.watch(sessionProvider).db;
  return (on: await db.localSetting(_switch) != 'off', url: await db.localSetting(_server) ?? '');
});

class NearbySettingsCard extends ConsumerWidget {
  const NearbySettingsCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(_settings);
    final settings = state.value;
    if (state.hasError) {
      return TextButton(
        onPressed: () => ref.invalidate(_settings),
        child: const Text('Retry nearby settings'),
      );
    }
    if (settings == null) return const LinearProgressIndicator();
    Future<void> save(String key, String value) async {
      try {
        await ref.read(sessionProvider).db.setLocalSetting(key, value);
        if (context.mounted) ref.invalidate(_settings);
      } catch (_) {
        if (context.mounted) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('Could not save. Try again.')));
        }
      }
    }

    return SectionCard(
      title: 'Nearby amenities',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: settings.on,
            title: const Text('Show nearby places on the commute map'),
            subtitle: const Text(
              'Search only when you choose. The server receives the categories and workplace or route coordinates.',
            ),
            onChanged: (v) => save(_switch, v ? 'on' : 'off'),
          ),
          if (settings.on) ...[
            Text(
              settings.url.isEmpty
                  ? 'Set your trusted Overpass server to search OpenStreetMap data.'
                  : settings.url,
            ),
            TextButton.icon(
              icon: const Icon(Icons.dns_outlined),
              label: const Text('Set Overpass server'),
              onPressed: () async {
                final form = GlobalKey<FormState>();
                var address = settings.url;
                final value = await showDialog<String>(
                  context: context,
                  builder: (dialog) => AlertDialog(
                    title: const Text('Overpass server'),
                    content: SingleChildScrollView(
                      child: Form(
                        key: form,
                        child: TextFormField(
                          initialValue: address,
                          autocorrect: false,
                          enableSuggestions: false,
                          decoration: const InputDecoration(
                            labelText: 'HTTPS endpoint',
                            hintText: 'https://maps.example.org/api/interpreter',
                            helperText: 'Use a trusted server without login details or query parameters. Clear to disconnect.',
                            helperMaxLines: 4,
                          ),
                          onChanged: (v) => address = v.trim(),
                          validator: (v) => address.isEmpty || nearbyEndpoint(address) != null
                              ? null
                              : 'Enter a valid HTTPS endpoint with a path.',
                        ),
                      ),
                    ),
                    actions: [
                      TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
                      FilledButton(
                        onPressed: () {
                          if (form.currentState!.validate()) Navigator.pop(dialog, address);
                        },
                        child: const Text('Save'),
                      ),
                    ],
                  ),
                );
                if (context.mounted && value != null) await save(_server, value);
              },
            ),
          ],
        ],
      ),
    );
  }
}

class NearbyPanel extends ConsumerWidget {
  const NearbyPanel({super.key, required this.workplace, required this.route, required this.mapBuilder});
  final GeoPoint workplace;
  final TravelRoute? route;
  final Widget Function(List<Marker> markers) mapBuilder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(_settings).value;
    if (settings == null || !settings.on) return mapBuilder(const []);
    return _NearbySearch(
      key: ValueKey((workplace, route, settings.url)),
      panel: this,
      endpoint: settings.url,
    );
  }
}

class _NearbySearch extends ConsumerStatefulWidget {
  const _NearbySearch({super.key, required this.panel, required this.endpoint});
  final NearbyPanel panel;
  final String endpoint;

  @override
  ConsumerState<_NearbySearch> createState() => _NearbySearchState();
}

class _NearbySearchState extends ConsumerState<_NearbySearch> {
  final _kinds = {NearbyKind.parking};
  bool _along = false;
  bool _busy = false;
  bool _failed = false;
  NearbyResults? _result;

  void _clear() {
    _failed = false;
    _result = null;
  }

  Future<void> _search() async {
    setState(() {
      _clear();
      _busy = true;
    });
    try {
      _result = await searchNearby(
        ref.read(httpClientProvider),
        endpoint: widget.endpoint,
        workplace: widget.panel.workplace,
        kinds: Set.of(_kinds),
        route: _along ? widget.panel.route?.line : null,
      );
    } catch (_) {
      _failed = true;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    final endpoint = nearbyEndpoint(widget.endpoint);
    final places = result?.places ?? const <NearbyPlace>[];
    final scheme = Theme.of(context).colorScheme;
    final markers = [
      for (final (i, p) in places.indexed)
        Marker(
          point: LatLng(p.point.lat, p.point.lon),
          width: 28,
          height: 28,
          child: Tooltip(
            message: p.name,
            child: CircleAvatar(
              backgroundColor: scheme.tertiary,
              foregroundColor: scheme.onTertiary,
              child: Text('${i + 1}', style: const TextStyle(fontSize: 12)),
            ),
          ),
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        widget.panel.mapBuilder(markers),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('Nearby amenities'),
          leading: const Icon(Icons.local_parking_outlined),
          childrenPadding: const EdgeInsets.only(bottom: 10),
          expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (endpoint == null)
              const Text('Set an Overpass server in Settings under Nearby amenities to search for places.')
            else ...[
              if ((widget.panel.route?.line.length ?? 0) >= 2)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Along the commute'),
                  value: _along,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() {
                          _along = v;
                          _clear();
                        }),
                ),
              Text(
                _along
                    ? 'Search within 250 m of the approximate route. This shares route coordinates including your starting point with ${endpoint.host}.'
                    : 'Search within 800 m of work. This shares workplace coordinates with ${endpoint.host}.',
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 4,
                children: [
                  for (final k in NearbyKind.values)
                    FilterChip(
                      label: Text(k.label),
                      selected: _kinds.contains(k),
                      onSelected: _busy
                          ? null
                          : (on) => setState(() {
                              _clear();
                              if (on) {
                                _kinds.add(k);
                              } else {
                                _kinds.remove(k);
                              }
                            }),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              if (_busy) ...[const LinearProgressIndicator(), const Text('Checking nearby places…')],
              if (_failed)
                const Text('Could not read the map data. Check your server or try fewer categories.'),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    icon: const Icon(Icons.search),
                    label: Text(_failed ? 'Retry' : 'Search places'),
                    onPressed: _busy || _kinds.isEmpty ? null : _search,
                  ),
                  if (result != null || _failed)
                    TextButton(onPressed: () => setState(_clear), child: const Text('Clear')),
                ],
              ),
              if (result != null) ...[
                Text(
                  places.isEmpty
                      ? 'No matching places found in this OpenStreetMap data.'
                      : '${result.limited ? "First 60 results. " : ""}Straight-line distance from work. © OpenStreetMap contributors.',
                ),
                for (final (i, p) in places.indexed)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Text('${i + 1}'),
                    title: Text(p.name),
                    subtitle: Text('${p.kind.label} · ${p.km.toStringAsFixed(2)} km'),
                  ),
              ],
            ],
          ],
        ),
      ],
    );
  }
}
