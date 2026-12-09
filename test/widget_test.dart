import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:imu_monitor/main.dart';
import 'package:imu_monitor/sensor_service.dart';
import 'package:imu_monitor/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Lets a test push readings into the dashboard without Bluetooth or USB.
class _FakeSensorService implements SensorService {
  final readings = StreamController<IMUData>.broadcast(sync: true);

  @override
  Stream<IMUData> get stream => readings.stream;

  @override
  Stream<String> get statusStream => const Stream.empty();

  @override
  String get status => 'Fake sensor';

  int starts = 0;
  int stops = 0;

  @override
  void start() => starts++;

  @override
  void stop() => stops++;
}

IMUData _reading({required double highGZ}) => IMUData(
  ax: 0,
  ay: 0,
  az: 9.81,
  gx: 0,
  gy: 0,
  gz: 0,
  hax: 0,
  hay: 0,
  haz: highGZ,
);

void main() {
  const warning = 'Possible concussion detected!';

  late _FakeSensorService service;
  late AppSettings settings;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    service = _FakeSensorService();
    settings = AppSettings();
  });

  tearDown(() => service.readings.close());

  Future<void> pumpDashboard(WidgetTester tester) => tester.pumpWidget(
    MaterialApp(
      home: DashboardScreen(sensorService: service, settings: settings),
    ),
  );

  /// Records the vibration requests the app sends to the device.
  List<Object?> recordHaptics(WidgetTester tester) {
    final calls = <Object?>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') calls.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    return calls;
  }

  testWidgets('Search again drops the connection and starts a new search', (
    tester,
  ) async {
    await pumpDashboard(tester);
    expect((service.starts, service.stops), (1, 0));

    // Readings on screen stay there while the app searches again.
    service.readings.add(_reading(highGZ: 1));
    await tester.pump();

    await tester.tap(find.byTooltip('Search again'));
    await tester.pump();

    expect((service.starts, service.stops), (2, 1));
    expect(find.textContaining('Samples received: 1'), findsOneWidget);

    // Readings from the new connection are shown.
    service.readings.add(_reading(highGZ: 1));
    await tester.pump();
    expect(find.textContaining('Samples received: 2'), findsOneWidget);
  });

  testWidgets(
    'choosing the current connection type again also searches again',
    (tester) async {
      await pumpDashboard(tester);

      await tester.tap(find.byTooltip('Connection type'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bluetooth LE').last);
      await tester.pumpAndSettle();

      expect((service.starts, service.stops), (2, 1));
    },
  );

  testWidgets(
    'warns above 50 g of High-G and keeps the warning until dismissed',
    (tester) async {
      await pumpDashboard(tester);

      // Exactly 50 g is not "greater than 50 g".
      service.readings.add(_reading(highGZ: 50));
      await tester.pump();
      expect(find.text(warning), findsNothing);

      service.readings.add(_reading(highGZ: 62.5));
      await tester.pump();
      expect(find.text(warning), findsOneWidget);
      expect(find.textContaining('62.5 g'), findsOneWidget);

      // The impact is over, but the warning stays on screen.
      service.readings.add(_reading(highGZ: 1));
      await tester.pump();
      expect(find.text(warning), findsOneWidget);

      await tester.tap(find.byTooltip('Dismiss'));
      await tester.pump();
      expect(find.text(warning), findsNothing);
    },
  );

  testWidgets('has a live sensor output tab and a settings tab', (
    tester,
  ) async {
    await pumpDashboard(tester);

    expect(find.widgetWithText(Tab, 'Live sensor output'), findsOneWidget);
    expect(find.widgetWithText(Tab, 'Settings'), findsOneWidget);
    // The live tab is shown first.
    expect(find.textContaining('No readings received yet'), findsOneWidget);
    expect(find.text('Sensitivity'), findsNothing);

    await tester.tap(find.widgetWithText(Tab, 'Settings'));
    await tester.pumpAndSettle();

    expect(find.text('Sensitivity'), findsOneWidget);
    expect(find.text('Strength'), findsOneWidget);
    expect(find.textContaining('No readings received yet'), findsNothing);
  });

  testWidgets('high sensitivity from the settings tab warns at 25 g', (
    tester,
  ) async {
    await pumpDashboard(tester);

    // 30 g is under the default (medium, 50 g) warning level.
    service.readings.add(_reading(highGZ: 30));
    await tester.pump();
    expect(find.text(warning), findsNothing);

    await tester.tap(find.widgetWithText(Tab, 'Settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('High'));
    await tester.pump();
    expect(settings.sensitivity, ConcussionSensitivity.high);
    expect(find.textContaining('above 25 g'), findsOneWidget);

    service.readings.add(_reading(highGZ: 30));
    await tester.pump();
    // The warning sits above the tabs' content, so it shows on Settings too.
    expect(find.text(warning), findsOneWidget);
    expect(find.textContaining('warning level: 25 g'), findsOneWidget);
  });

  testWidgets('the settings tab switches haptic feedback off', (tester) async {
    await pumpDashboard(tester);
    await tester.tap(find.widgetWithText(Tab, 'Settings'));
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch));
    await tester.pump();
    expect(settings.hapticsEnabled, isFalse);

    // Strength cannot be changed while haptic feedback is off.
    await tester.tap(find.text('Strong'));
    await tester.pump();
    expect(settings.hapticStrength, HapticStrength.medium);
  });

  testWidgets('vibrates once for an impact at the chosen strength', (
    tester,
  ) async {
    final haptics = recordHaptics(tester);
    settings.setHapticStrength(HapticStrength.strong);
    await pumpDashboard(tester);

    // One impact spans several readings; it should vibrate only once.
    service.readings.add(_reading(highGZ: 80));
    service.readings.add(_reading(highGZ: 95));
    await tester.pump();

    expect(haptics, ['HapticFeedbackType.heavyImpact']);
  });

  testWidgets('does not vibrate for an impact when haptics are off', (
    tester,
  ) async {
    final haptics = recordHaptics(tester);
    settings.setHapticsEnabled(false);
    await pumpDashboard(tester);

    service.readings.add(_reading(highGZ: 80));
    await tester.pump();

    expect(find.text(warning), findsOneWidget);
    expect(haptics, isEmpty);
  });
}
