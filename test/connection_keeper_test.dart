import 'dart:async';
import 'dart:collection';

import 'package:flutter_test/flutter_test.dart';
import 'package:imu_monitor/connection_keeper.dart';

/// Stands in for Bluetooth so a test can decide when the ESP32 is in range,
/// whether connecting works, and when the connection drops.
class _FakeBluetooth {
  final statuses = <String>[];
  final connectedTo = <String>[];
  final disconnected = <String>[];

  /// What each connection attempt returns, in order: null for success, or
  /// the problem. Attempts beyond the list succeed.
  final connectResults = Queue<String?>();

  int scans = 0;
  bool _advertising = false;
  Completer<String?>? _scan;
  Completer<void>? _link;

  bool get scanning => _scan != null && !_scan!.isCompleted;
  bool get connected => _link != null && !_link!.isCompleted;

  /// The ESP32 starts advertising: a running scan finds it, and so does any
  /// scan started while it keeps advertising.
  void deviceAppears() {
    _advertising = true;
    if (scanning) _scan!.complete('ESP32');
  }

  /// The system notices the connection has dropped. The ESP32 is gone until
  /// [deviceAppears] is called again.
  void dropConnection() => _link!.complete();

  Future<String?> scan() {
    scans++;
    final scan = _scan = Completer<String?>();
    if (_advertising) scan.complete('ESP32');
    return scan.future;
  }

  void cancelScan() {
    if (scanning) _scan!.complete(null);
  }

  Future<String?> connect(String device) async {
    connectedTo.add(device);
    final problem = connectResults.isEmpty
        ? null
        : connectResults.removeFirst();
    if (problem == null) {
      _advertising = false; // a connected ESP32 stops advertising
      _link = Completer<void>();
    }
    return problem;
  }

  Future<void> untilDisconnected(String device) => _link!.future;

  Future<void> disconnect(String device) async => disconnected.add(device);
}

void main() {
  late _FakeBluetooth bluetooth;
  late ConnectionKeeper<String> keeper;
  late bool finished;

  // testWidgets supplies a fake clock, so five minutes pass instantly.
  void start() {
    bluetooth = _FakeBluetooth();
    keeper = ConnectionKeeper<String>(
      scan: bluetooth.scan,
      cancelScan: bluetooth.cancelScan,
      connect: bluetooth.connect,
      untilDisconnected: bluetooth.untilDisconnected,
      disconnect: bluetooth.disconnect,
      onStatus: bluetooth.statuses.add,
    );
    finished = false;
    unawaited(keeper.run().then((_) => finished = true));
  }

  Future<void> stop(WidgetTester tester) async {
    keeper.stop();
    await tester.pump();
  }

  /// Lets time pass while the ESP32 keeps sending readings.
  Future<void> receiveReadingsFor(WidgetTester tester, Duration time) async {
    for (var elapsed = Duration.zero; elapsed < time;) {
      keeper.noteActivity();
      const step = Duration(seconds: 1);
      await tester.pump(step);
      elapsed += step;
    }
  }

  testWidgets('searches for five minutes, then stops', (tester) async {
    start();
    await tester.pump();
    expect(bluetooth.statuses.last, contains('Searching for the ESP32'));
    expect(bluetooth.statuses.last, contains('5 minutes'));

    await tester.pump(const Duration(minutes: 4, seconds: 59));
    expect(finished, isFalse);

    await tester.pump(const Duration(seconds: 2));
    expect(bluetooth.scanning, isFalse);
    expect(finished, isTrue);
    expect(bluetooth.statuses.last, contains('No ESP32 found after 5 minutes'));
    expect(bluetooth.statuses.last, contains('Search again'));
  });

  testWidgets('starts a fresh scan every 15 seconds while searching', (
    tester,
  ) async {
    start();
    await tester.pump();
    expect(bluetooth.scans, 1);

    await tester.pump(const Duration(seconds: 14));
    expect(bluetooth.scans, 1);
    expect(bluetooth.scanning, isTrue);

    // The scan ends, and after a one-second gap a new one starts.
    await tester.pump(const Duration(seconds: 1));
    expect(bluetooth.scanning, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(bluetooth.scans, 2);
    expect(bluetooth.scanning, isTrue);

    await tester.pump(const Duration(seconds: 16));
    expect(bluetooth.scans, 3);
    // Restarting the scan is not shown as a problem.
    expect(bluetooth.statuses, hasLength(1));

    await stop(tester);
  });

  testWidgets('a device that appears between scans is found by the next one', (
    tester,
  ) async {
    start();
    await tester.pump(const Duration(seconds: 15, milliseconds: 500));
    expect(bluetooth.scanning, isFalse);

    bluetooth.deviceAppears();
    await tester.pump(const Duration(seconds: 1));

    expect(bluetooth.connectedTo, ['ESP32']);
    await stop(tester);
  });

  testWidgets('connects when the ESP32 appears and then stops searching', (
    tester,
  ) async {
    start();
    await tester.pump(const Duration(minutes: 2));
    bluetooth.deviceAppears();
    await tester.pump();

    expect(bluetooth.connectedTo, ['ESP32']);
    expect(bluetooth.connected, isTrue);
    final scansSoFar = bluetooth.scans;

    // The search window no longer applies once connected.
    await receiveReadingsFor(tester, const Duration(minutes: 30));
    expect(bluetooth.scans, scansSoFar);
    expect(finished, isFalse);
    expect(bluetooth.statuses.any((s) => s.contains('No ESP32')), isFalse);

    await stop(tester);
    expect(finished, isTrue);
  });

  testWidgets('keeps searching after a failed connection attempt', (
    tester,
  ) async {
    start();
    bluetooth.connectResults.add('Could not connect to ESP32 (timed out).');

    await tester.pump(const Duration(minutes: 1));
    bluetooth.deviceAppears();
    await tester.pump();
    expect(
      bluetooth.statuses.last,
      'Could not connect to ESP32 (timed out). Still searching...',
    );
    expect(bluetooth.scanning, isFalse, reason: 'pauses before scanning again');

    // Android blocks apps that start scans too often, so the pause is long.
    await tester.pump(const Duration(seconds: 7));
    expect(bluetooth.connectedTo, ['ESP32']);
    await tester.pump(const Duration(seconds: 1));
    expect(bluetooth.connectedTo, ['ESP32', 'ESP32']);
    expect(bluetooth.connected, isTrue);

    await stop(tester);
  });

  testWidgets('a failed attempt does not extend the five minutes', (
    tester,
  ) async {
    start();
    bluetooth.connectResults.addAll(
      List.filled(20, 'Could not connect to ESP32 (timed out).'),
    );

    await tester.pump(const Duration(minutes: 4));
    bluetooth.deviceAppears();
    await tester.pump();

    await tester.pump(const Duration(seconds: 59));
    expect(finished, isFalse);

    await tester.pump(const Duration(seconds: 2));
    expect(finished, isTrue);
    expect(
      bluetooth.statuses.last,
      'Stopped searching after 5 minutes. Could not connect to ESP32 '
      '(timed out). Use Search again to keep looking.',
    );
  });

  testWidgets('searches for another five minutes when the connection is lost', (
    tester,
  ) async {
    start();
    await tester.pump(const Duration(minutes: 3));
    bluetooth.deviceAppears();
    await tester.pump();
    await receiveReadingsFor(tester, const Duration(minutes: 20));

    bluetooth.dropConnection();
    await tester.pump();
    expect(bluetooth.disconnected, ['ESP32'], reason: 'releases the old link');

    // A short gap lets the ESP32 start advertising again.
    await tester.pump(const Duration(seconds: 1));
    expect(
      bluetooth.statuses.last,
      contains('connection to the ESP32 was lost'),
    );
    expect(bluetooth.scanning, isTrue);

    // A full new window, not what was left of the first one.
    await tester.pump(const Duration(minutes: 4, seconds: 59));
    expect(finished, isFalse);

    await tester.pump(const Duration(seconds: 2));
    expect(finished, isTrue);
    expect(bluetooth.statuses.last, contains('No ESP32 found after 5 minutes'));
  });

  testWidgets('reconnects when the ESP32 comes back after a lost connection', (
    tester,
  ) async {
    start();
    await tester.pump();
    bluetooth.deviceAppears();
    await tester.pump();
    bluetooth.dropConnection();
    await tester.pump(const Duration(minutes: 2));

    bluetooth.deviceAppears();
    await tester.pump();

    expect(bluetooth.connectedTo, ['ESP32', 'ESP32']);
    expect(bluetooth.connected, isTrue);

    await stop(tester);
  });

  testWidgets(
    'searches again when readings stop, even if no disconnection is reported',
    (tester) async {
      start();
      await tester.pump();
      bluetooth.deviceAppears();
      await tester.pump();
      await receiveReadingsFor(tester, const Duration(minutes: 1));
      final scansSoFar = bluetooth.scans;

      // The ESP32 sends one last reading and goes quiet, but the system
      // still shows it as connected.
      keeper.noteActivity();
      await tester.pump(const Duration(seconds: 6, milliseconds: 900));
      expect(bluetooth.scans, scansSoFar);
      expect(bluetooth.disconnected, isEmpty);

      // Six seconds of silence plus a one-second allowance.
      await tester.pump(const Duration(milliseconds: 100));
      expect(bluetooth.disconnected, ['ESP32']);

      await tester.pump(const Duration(seconds: 1));
      expect(bluetooth.statuses.last, contains('stopped sending readings'));
      expect(bluetooth.scanning, isTrue);

      // It comes back and is picked up without pressing anything.
      bluetooth.deviceAppears();
      await tester.pump();
      expect(bluetooth.connectedTo, ['ESP32', 'ESP32']);

      await stop(tester);
    },
  );

  testWidgets(
    'readings that arrive just after the silence limit keep the connection',
    (tester) async {
      start();
      await tester.pump();
      bluetooth.deviceAppears();
      await tester.pump();

      // A phone paused the app in the background. On return, the silence
      // limit has passed, but the waiting readings arrive a moment later.
      keeper.noteActivity();
      await tester.pump(const Duration(seconds: 6, milliseconds: 500));
      keeper.noteActivity();
      await tester.pump(const Duration(seconds: 3));
      keeper.noteActivity();
      await tester.pump(const Duration(seconds: 3));

      expect(bluetooth.connected, isTrue);
      expect(bluetooth.disconnected, isEmpty);
      expect(bluetooth.statuses.any((s) => s.contains('stopped')), isFalse);

      await stop(tester);
    },
  );

  testWidgets('stop ends the search without a "not found" message', (
    tester,
  ) async {
    start();
    await tester.pump(const Duration(minutes: 1));

    await stop(tester);
    expect(finished, isTrue);
    expect(bluetooth.scanning, isFalse);

    final statusCount = bluetooth.statuses.length;
    final scanCount = bluetooth.scans;
    await tester.pump(const Duration(minutes: 10));
    expect(bluetooth.statuses, hasLength(statusCount));
    expect(bluetooth.scans, scanCount);
  });

  testWidgets('stop during the pause after a failed attempt ends the search', (
    tester,
  ) async {
    start();
    bluetooth.connectResults.add('Could not connect to ESP32 (timed out).');
    await tester.pump();
    bluetooth.deviceAppears();
    await tester.pump();
    final scanCount = bluetooth.scans;

    await stop(tester);

    expect(finished, isTrue);
    await tester.pump(const Duration(minutes: 1));
    expect(bluetooth.scans, scanCount);
  });
}
