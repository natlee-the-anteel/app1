import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'sensor_service.dart';
import 'settings.dart';
import 'settings_tab.dart';

void main() {
  runApp(const IMUApp());
}

class IMUApp extends StatelessWidget {
  const IMUApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: ThemeData.dark(useMaterial3: true),
      home: const DashboardScreen(),
    );
  }
}

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key, this.sensorService, this.settings});

  /// Replaces the Bluetooth/USB sensor connection. Used by tests.
  final SensorService? sensorService;

  /// Replaces the saved settings. Used by tests.
  final AppSettings? settings;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

enum _ConnectionMode { ble, usb }

class _DashboardScreenState extends State<DashboardScreen> {
  late SensorService sensorService;
  _ConnectionMode _connectionMode = _ConnectionMode.ble;
  final List<_TimedReading> _readings = [];
  StreamSubscription<IMUData>? _readingSubscription;
  int _sampleCount = 0;
  static const _historyDuration = Duration(seconds: 10);

  late final AppSettings _settings;

  // Strongest impact over the warning level since the warning was last
  // dismissed. An impact lasts milliseconds, so the warning stays until
  // dismissed.
  _Impact? _impact;

  // One impact spans several readings, so vibrate at most once a second.
  static const _hapticInterval = Duration(seconds: 1);
  DateTime? _lastHapticTime;

  @override
  void initState() {
    super.initState();
    _settings = widget.settings ?? (AppSettings()..load());
    sensorService = _createSensorService();
    _listenForReadings();
    sensorService.start();
  }

  SensorService _createSensorService() {
    return widget.sensorService ??
        switch (_connectionMode) {
          _ConnectionMode.ble => BleSensorService(),
          _ConnectionMode.usb => RealSensorService('', baudRate: 115200),
        };
  }

  void _listenForReadings() {
    _readingSubscription = sensorService.stream.listen((data) {
      final now = DateTime.now();
      if (!mounted) return;
      setState(() {
        final highG = data.highGMagnitude;
        final thresholdG = _settings.sensitivity.thresholdG;
        if (highG != null && highG > thresholdG) {
          if (highG > (_impact?.peakG ?? 0)) {
            _impact = _Impact(highG, now, thresholdG);
          }
          _vibrateForImpact(now);
        }
        _sampleCount++;
        _readings.add(_TimedReading(now, data));
        _readings.removeWhere(
          (reading) => now.difference(reading.time) > _historyDuration,
        );
      });
    });
  }

  void _vibrateForImpact(DateTime now) {
    final last = _lastHapticTime;
    if (last != null && now.difference(last) < _hapticInterval) return;
    _lastHapticTime = now;
    unawaited(_settings.playHaptic());
  }

  /// Drops the current connection and starts again: a fresh Bluetooth search,
  /// or reopening the USB port. With [mode], switches connection type first;
  /// choosing the current type again simply starts over.
  void _restartConnection({_ConnectionMode? mode}) {
    final changed = mode != null && mode != _connectionMode;
    _readingSubscription?.cancel();
    sensorService.stop();
    setState(() {
      if (changed) {
        _connectionMode = mode;
        _readings.clear();
        _sampleCount = 0;
      }
      sensorService = _createSensorService();
    });
    _listenForReadings();
    sensorService.start();
  }

  @override
  void dispose() {
    _readingSubscription?.cancel();
    sensorService.stop();
    if (widget.settings == null) _settings.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: _buildAppBar(),
        body: Column(
          children: [
            // Above the tabs' content so it shows on both tabs.
            if (_impact != null) _buildConcussionWarning(context),
            Expanded(
              child: TabBarView(
                children: [
                  _buildLiveTab(context),
                  SettingsTab(settings: _settings),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  PreferredSizeWidget _buildAppBar() {
    return AppBar(
      title: const Text('STEVAL-MKI251A + ESP32 SuperMini 6-DoF Monitor'),
      actions: [
        PopupMenuButton<_ConnectionMode>(
          tooltip: 'Connection type',
          initialValue: _connectionMode,
          onSelected: (mode) => _restartConnection(mode: mode),
          itemBuilder: (context) => const [
            PopupMenuItem(
              value: _ConnectionMode.ble,
              child: Text('Bluetooth LE'),
            ),
            PopupMenuItem(
              value: _ConnectionMode.usb,
              child: Text('USB serial'),
            ),
          ],
          icon: Icon(
            _connectionMode == _ConnectionMode.ble
                ? Icons.bluetooth
                : Icons.usb,
          ),
        ),
      ],
      bottom: const TabBar(
        tabs: [
          Tab(text: 'Live sensor output'),
          Tab(text: 'Settings'),
        ],
      ),
    );
  }

  Widget _buildLiveTab(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: StreamBuilder<String>(
            // A new connection gets a new builder, so its status shows from
            // the start instead of the previous connection's last message.
            key: ValueKey(sensorService),
            stream: sensorService.statusStream,
            initialData: sensorService.status,
            builder: (context, snapshot) => Card(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                child: Row(
                  children: [
                    const Icon(Icons.info_outline),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(snapshot.data ?? sensorService.status),
                    ),
                    IconButton(
                      tooltip: _connectionMode == _ConnectionMode.ble
                          ? 'Search again'
                          : 'Reconnect',
                      icon: const Icon(Icons.refresh),
                      onPressed: _restartConnection,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        Expanded(
          child: _readings.isEmpty
              ? const Center(
                  child: Padding(
                    padding: EdgeInsets.all(24),
                    child: Text(
                      'No readings received yet. Check that the ESP32 is connected '
                      'and sending sensor data.',
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Text(
                      'Samples received: $_sampleCount  •  '
                      'Last update: ${_formatTime(_readings.last.time)}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 8),
                    _buildCard(
                      'Current acceleration (m/s²)',
                      'X: ${_readings.last.data.ax.toStringAsFixed(2)}',
                      'Y: ${_readings.last.data.ay.toStringAsFixed(2)}',
                      'Z: ${_readings.last.data.az.toStringAsFixed(2)}',
                      Colors.blue,
                    ),
                    if (_readings.last.data.hasGyroscope)
                      _buildCard(
                        'Current rotation (rad/s)',
                        'X: ${_readings.last.data.gx.toStringAsFixed(2)}',
                        'Y: ${_readings.last.data.gy.toStringAsFixed(2)}',
                        'Z: ${_readings.last.data.gz.toStringAsFixed(2)}',
                        Colors.orange,
                      ),
                    const SizedBox(height: 12),
                    _buildChartCard('Accelerometer (m/s²)', acceleration: true),
                    const SizedBox(height: 12),
                    if (_readings.last.data.hasGyroscope) ...[
                      _buildChartCard('Gyroscope (rad/s)'),
                      const SizedBox(height: 12),
                    ],
                    _buildChartCard('High-G accelerometer (g)', highG: true),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _buildConcussionWarning(BuildContext context) {
    final impact = _impact!;
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
      child: Card(
        color: scheme.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Icon(Icons.warning_amber_rounded, color: scheme.onErrorContainer),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Possible concussion detected!',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: scheme.onErrorContainer,
                      ),
                    ),
                    Text(
                      'High-G impact of ${impact.peakG.toStringAsFixed(1)} g '
                      'at ${_formatTime(impact.time)} '
                      '(warning level: '
                      '${impact.thresholdG.toStringAsFixed(0)} g)',
                      style: TextStyle(color: scheme.onErrorContainer),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: 'Dismiss',
                icon: Icon(Icons.close, color: scheme.onErrorContainer),
                onPressed: () => setState(() => _impact = null),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChartCard(
    String title, {
    bool acceleration = false,
    bool highG = false,
  }) {
    final colors = [
      Colors.redAccent,
      Colors.greenAccent,
      Colors.lightBlueAccent,
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontSize: 18)),
            const SizedBox(height: 8),
            Wrap(
              spacing: 16,
              children: List.generate(3, (index) {
                final axis = ['X', 'Y', 'Z'][index];
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(width: 12, height: 3, color: colors[index]),
                    const SizedBox(width: 4),
                    Text(axis),
                  ],
                );
              }),
            ),
            const SizedBox(height: 8),
            if (highG &&
                !_readings.any((reading) => _highGValues(reading.data) != null))
              const Text(
                'Waiting for HighG [g] X/Y/Z values from the ESP32.',
                style: TextStyle(fontSize: 12),
              ),
            if (highG &&
                !_readings.any((reading) => _highGValues(reading.data) != null))
              const SizedBox(height: 8),
            SizedBox(
              height: 180,
              width: double.infinity,
              child: CustomPaint(
                painter: _SensorChartPainter(
                  readings: List.of(_readings),
                  acceleration: acceleration,
                  highG: highG,
                  colors: colors,
                  gridColor: Theme.of(context).colorScheme.outlineVariant,
                  labelColor: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const Align(
              alignment: Alignment.centerRight,
              child: Text(
                'Time before latest sample (seconds)',
                style: TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCard(String title, String x, String y, String z, Color color) {
    return Card(
      elevation: 4,
      child: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: color,
              ),
            ),
            const Divider(),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                Text(x, style: const TextStyle(fontSize: 16)),
                Text(y, style: const TextStyle(fontSize: 16)),
                Text(z, style: const TextStyle(fontSize: 16)),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _formatTime(DateTime time) {
    final localTime = time.toLocal();
    final hour = localTime.hour.toString().padLeft(2, '0');
    final minute = localTime.minute.toString().padLeft(2, '0');
    final second = localTime.second.toString().padLeft(2, '0');
    return '$hour:$minute:$second';
  }

  List<double>? _highGValues(IMUData data) {
    final x = data.hax;
    final y = data.hay;
    final z = data.haz;
    if (x == null || y == null || z == null) return null;
    return [x, y, z];
  }
}

class _TimedReading {
  final DateTime time;
  final IMUData data;

  const _TimedReading(this.time, this.data);
}

/// An impact that set off the concussion warning.
class _Impact {
  final double peakG;
  final DateTime time;

  /// The warning level in effect when the impact happened.
  final double thresholdG;

  const _Impact(this.peakG, this.time, this.thresholdG);
}

class _SensorChartPainter extends CustomPainter {
  final List<_TimedReading> readings;
  final bool acceleration;
  final bool highG;
  final List<Color> colors;
  final Color gridColor;
  final Color labelColor;

  const _SensorChartPainter({
    required this.readings,
    required this.acceleration,
    required this.highG,
    required this.colors,
    required this.gridColor,
    required this.labelColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    const leftInset = 52.0;
    const rightInset = 8.0;
    const topInset = 10.0;
    const bottomInset = 26.0;
    final chart = Rect.fromLTWH(
      leftInset,
      topInset,
      size.width - leftInset - rightInset,
      size.height - topInset - bottomInset,
    );
    if (chart.width <= 0 || chart.height <= 0) return;

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.6;
    final chartReadings = readings
        .where((reading) => _axisValues(reading) != null)
        .toList();
    var minValue = 0.0;
    var maxValue = 1.0;
    if (chartReadings.isNotEmpty) {
      final values = chartReadings
          .map((reading) => _axisValues(reading)!)
          .expand((value) => value)
          .toList();
      minValue = values.reduce(math.min);
      maxValue = values.reduce(math.max);
      final range = maxValue - minValue;
      final padding = range < 0.01 ? 0.5 : range * 0.1;
      minValue -= padding;
      maxValue += padding;
    }

    final valueRange = maxValue - minValue;
    final decimals = valueRange < 0.1 ? 3 : (valueRange < 10 ? 2 : 1);
    for (var i = 0; i <= 4; i++) {
      final y = chart.top + chart.height * i / 4;
      canvas.drawLine(Offset(chart.left, y), Offset(chart.right, y), gridPaint);
      final value = maxValue - valueRange * i / 4;
      _paintLabel(
        canvas,
        value.toStringAsFixed(decimals),
        Offset(chart.left - 6, y),
        textAlign: TextAlign.right,
        centerVertically: true,
      );
    }
    for (var i = 0; i <= 5; i++) {
      final x = chart.left + chart.width * i / 5;
      canvas.drawLine(Offset(x, chart.top), Offset(x, chart.bottom), gridPaint);
      final secondsAgo = 10 - i * 2;
      _paintLabel(
        canvas,
        i == 5 ? '0 s' : '-$secondsAgo',
        Offset(x, chart.bottom + 5),
        textAlign: TextAlign.center,
      );
    }
    if (chartReadings.isEmpty) return;

    final now = readings.last.time;
    final start = now.subtract(_DashboardScreenState._historyDuration);

    for (var axis = 0; axis < 3; axis++) {
      final path = Path();
      Offset? lastPoint;
      for (var i = 0; i < chartReadings.length; i++) {
        final reading = chartReadings[i];
        final values = _axisValues(reading)!;
        final elapsed = reading.time.difference(start).inMicroseconds;
        final x =
            chart.left +
            chart.width *
                (elapsed /
                        _DashboardScreenState._historyDuration.inMicroseconds)
                    .clamp(0.0, 1.0);
        final y =
            chart.bottom -
            chart.height * ((values[axis] - minValue) / (maxValue - minValue));
        if (i == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
        lastPoint = Offset(x, y);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = colors[axis]
          ..strokeWidth = 2
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round,
      );
      if (chartReadings.length == 1 && lastPoint != null) {
        canvas.drawCircle(lastPoint, 3, Paint()..color = colors[axis]);
      }
    }
  }

  void _paintLabel(
    Canvas canvas,
    String text,
    Offset anchor, {
    required TextAlign textAlign,
    bool centerVertically = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(color: labelColor, fontSize: 10),
      ),
      textDirection: TextDirection.ltr,
      textAlign: textAlign,
    )..layout();
    final x = textAlign == TextAlign.right
        ? anchor.dx - painter.width
        : (textAlign == TextAlign.center
              ? anchor.dx - painter.width / 2
              : anchor.dx);
    final y = centerVertically ? anchor.dy - painter.height / 2 : anchor.dy;
    painter.paint(canvas, Offset(x, y));
  }

  List<double>? _axisValues(_TimedReading reading) {
    final data = reading.data;
    if (highG) {
      final x = data.hax;
      final y = data.hay;
      final z = data.haz;
      if (x == null || y == null || z == null) return null;
      return [x, y, z];
    }
    return acceleration
        ? [data.ax, data.ay, data.az]
        : [data.gx, data.gy, data.gz];
  }

  @override
  bool shouldRepaint(covariant _SensorChartPainter oldDelegate) => true;
}
