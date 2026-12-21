import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:udyoga/ui/commute_map.dart';
import 'package:udyoga/ui/current_location.dart';

import 'app_harness.dart';

const _channel = MethodChannel('dev.brahma.udyoga/commute_location');
const _mockFix = {'lat': 54.6, 'lon': -5.9, 'accuracy': 140.1, 'approximate': true};

void main() {
  test('invalid platform fixes cannot become saved coordinates', () {
    for (final bad in [
      null,
      {'lat': 0},
      {'lat': double.nan, 'lon': 2},
      {'lat': 100, 'lon': 0},
      {'lat': 0, 'lon': -181},
    ]) {
      expect(() => parseLocationFix(bad), throwsFormatException);
    }
    expect(parseLocationFix(_mockFix).point, (lat: 54.6, lon: -5.9));
  });

  Future<AppHarness> open(WidgetTester tester, Future<Object?> Function(MethodCall) handler) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_channel, handler);
    addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
    final h = AppHarness(tester);
    await h.open();
    await h.run(
      home: const Scaffold(body: SingleChildScrollView(child: CommuteSettingsCard())),
    );
    return h;
  }

  testWidgets('Android location requires a tap, preview and explicit save', (tester) async {
    final calls = <String>[];
    final h = await open(tester, (call) async {
      calls.add(call.method);
      return _mockFix;
    });
    await h.tapText('Add a place');
    expect(calls, isEmpty);
    await h.tapText('Use current location');
    expect(calls, ['current']);
    expect(find.textContaining('Approximate location'), findsOneWidget);
    await h.tapText('Add');
    expect(find.textContaining('Finish the location lookup'), findsOneWidget);
    await h.tapText('Use this pin');
    expect((await h.book.commuteSettings()).places, isEmpty);
    await h.tapText('Add');
    expect((await h.book.commuteSettings()).places.single.point, (lat: 54.6, lon: -5.9));
    expect(calls, ['current']);
    await h.close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('denial and timeout leave manual entry available, setting hides lookup', (tester) async {
    var count = 0;
    final h = await open(tester, (call) async {
      throw PlatformException(code: ++count == 1 ? 'denied' : 'timeout');
    });
    await h.tapText('Add a place');
    await h.tapText('Use current location');
    expect(find.textContaining('Location access denied'), findsOneWidget);
    await h.tapText('Retry location');
    expect(find.textContaining('No location fix'), findsOneWidget);
    expect(find.text('Postcode or town'), findsOneWidget);
    await h.tapText('Cancel');
    await h.tap(find.byKey(const Key('settings.showCurrentLocation')));
    await h.tapText('Add a place');
    expect(find.text('Use current location'), findsNothing);
    expect(count, 2);
    await h.tapText('Cancel');
    expect((await h.book.commuteSettings()).places, isEmpty);
    await h.close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('closing the dialog cancels an unfinished location request', (tester) async {
    final fix = Completer<Object?>();
    final calls = <String>[];
    final h = await open(tester, (call) async {
      calls.add(call.method);
      if (call.method == 'current') return fix.future;
      fix.complete(_mockFix);
      return null;
    });
    await h.tapText('Add a place');
    await h.tapText('Use current location');
    await h.tapText('Cancel');
    expect(calls, ['current', 'cancel']);
    expect((await h.book.commuteSettings()).places, isEmpty);
    await h.close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('non-Android has no phone location control', (tester) async {
    final h = await open(tester, (call) async => fail('No native calls expected'));
    expect(find.byKey(const Key('settings.showCurrentLocation')), findsNothing);
    await h.tapText('Add a place');
    expect(find.text('Use current location'), findsNothing);
    await h.tapText('Cancel');
    await h.close();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
}
