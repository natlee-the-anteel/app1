import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:imu_monitor/main.dart';
import 'package:imu_monitor/sensor_service.dart';

/// Lets a test push readings into the dashboard without Bluetooth or USB.
class _FakeSensorService implements SensorService {
  final readings = StreamController<IMUData>.broadcast(sync: true);

  @override
  Stream<IMUData> get stream => readings.stream;

  @override
  Stream<String> get statusStream => const Stream.empty();

  @override
  String get status => 'Fake sensor';

  @override
  void start() {}

  @override
  void stop() {}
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

  testWidgets(
    'warns above 50 g of High-G and keeps the warning until dismissed',
    (tester) async {
      final service = _FakeSensorService();
      addTearDown(service.readings.close);
      await tester.pumpWidget(
        MaterialApp(home: DashboardScreen(sensorService: service)),
      );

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
}
