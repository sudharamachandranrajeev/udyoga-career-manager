import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/providers.dart';
import '../domain/travel.dart';

const _locationSetting = 'udyoga.commute.showLocation';
const _channel = MethodChannel('dev.brahma.udyoga/commute_location');

bool get supportsCurrentLocation => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

final _showLocation = FutureProvider<bool>(
  (ref) async => await ref.watch(sessionProvider).db.localSetting(_locationSetting) != 'off',
);

class CurrentLocationSetting extends ConsumerWidget {
  const CurrentLocationSetting({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!supportsCurrentLocation) return const SizedBox.shrink();
    final setting = ref.watch(_showLocation);
    if (setting.hasError) {
      return TextButton(
        onPressed: () => ref.invalidate(_showLocation),
        child: const Text('Retry location settings'),
      );
    }
    return SwitchListTile(
      key: const Key('settings.showCurrentLocation'),
      contentPadding: EdgeInsets.zero,
      title: const Text('Show Use current location'),
      subtitle: const Text('Android asks for location access only when you tap the button in Add a place.'),
      value: setting.value ?? false,
      onChanged: setting.isLoading
          ? null
          : (on) async {
              try {
                await ref.read(sessionProvider).db.setLocalSetting(_locationSetting, on ? 'on' : 'off');
                if (context.mounted) ref.invalidate(_showLocation);
              } on Object {
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Could not save location setting. Try again.')),
                  );
                }
              }
            },
    );
  }
}

typedef LocationFix = ({GeoPoint point, double? accuracy, bool approximate});

LocationFix parseLocationFix(Map<Object?, Object?>? raw) {
  final lat = raw?['lat'], lon = raw?['lon'], radius = raw?['accuracy'];
  if (lat is! num || lon is! num || !lat.isFinite || !lon.isFinite || lat.abs() > 90 || lon.abs() > 180) {
    throw const FormatException('Invalid coordinates');
  }
  return (
    point: (lat: lat.toDouble(), lon: lon.toDouble()),
    accuracy: radius is num && radius.isFinite && radius >= 0 ? radius.toDouble() : null,
    approximate: raw?['approximate'] != false,
  );
}

/// A separate preview is essential. The enclosing form's Add action is
/// the only action that writes anything to the saved places.
class CurrentLocationButton extends ConsumerStatefulWidget {
  const CurrentLocationButton({super.key, required this.onUse, required this.onPending});
  final ValueChanged<GeoPoint> onUse;
  final ValueChanged<bool> onPending;

  @override
  ConsumerState<CurrentLocationButton> createState() => _CurrentLocationButtonState();
}

class _CurrentLocationButtonState extends ConsumerState<CurrentLocationButton> {
  bool _busy = false;
  String? _problem;
  LocationFix? _preview;

  Future<void> _cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } on Exception {
      // Android also removes its listener on timeout, stop and engine detach.
    }
  }

  @override
  void dispose() {
    if (_busy) unawaited(_cancel());
    super.dispose();
  }

  Future<void> _find() async {
    if (_busy) return;
    FocusScope.of(context).unfocus();
    widget.onPending(true);
    setState(() {
      _preview = null;
      _problem = null;
      _busy = true;
    });
    try {
      final raw = await _channel
          .invokeMapMethod<Object?, Object?>('current')
          .timeout(const Duration(seconds: 90));
      if (mounted) _preview = parseLocationFix(raw);
    } on TimeoutException {
      if (mounted) await _cancel();
      _problem = 'Location timed out. Try again or enter a postcode.';
    } on PlatformException catch (e) {
      _problem = switch (e.code) {
        'denied' => 'Location access denied. Enter a postcode or allow location in Android settings.',
        'disabled' => 'Turn on Android location services or enter a postcode.',
        'timeout' => 'No location fix within 20 seconds. Try again or enter a postcode.',
        'cancelled' => 'Location request cancelled.',
        'busy' => 'A location request is already in progress.',
        _ => 'Location unavailable. Enter a postcode or pick on the map.',
      };
    } on Exception {
      _problem = 'Location unavailable. Enter a postcode or pick on the map.';
    } finally {
      if (mounted) {
        widget.onPending(_preview != null);
        setState(() => _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!supportsCurrentLocation || ref.watch(_showLocation).value != true) return const SizedBox.shrink();
    final fix = _preview;
    final point = fix?.point;
    final radius = fix?.accuracy?.ceil();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Read your phone’s location once. Check the pin before saving. No background tracking.'),
        if (_busy) ...[
          const LinearProgressIndicator(),
          const Text('Finding location… Allow up to 20 seconds after permission.'),
          TextButton(onPressed: _cancel, child: const Text('Cancel lookup')),
        ] else ...[
          if (_problem != null) Text(_problem!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (fix != null && point != null) ...[
            Text(
              '${fix.approximate ? "Approximate location" : "Location"} · ${point.lat.toStringAsFixed(5)}, ${point.lon.toStringAsFixed(5)}${radius == null ? "" : " · ±$radius m"}',
            ),
            FilledButton.tonal(
              onPressed: () {
                setState(() => _preview = null);
                widget.onPending(false);
                widget.onUse(point);
              },
              child: const Text('Use this pin'),
            ),
            TextButton(
              onPressed: () {
                widget.onPending(false);
                setState(() => _preview = null);
              },
              child: const Text('Discard pin'),
            ),
          ],
          TextButton.icon(
            onPressed: _find,
            icon: const Icon(Icons.my_location_outlined),
            label: Text(_problem == null && fix == null ? 'Use current location' : 'Retry location'),
          ),
        ],
      ],
    );
  }
}
