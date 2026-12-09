import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_libserialport/flutter_libserialport.dart';

import 'connection_keeper.dart';

// 6-DOF IMU Data Model
class IMUData {
  final double ax, ay, az;
  final double gx, gy, gz;
  final double? hax, hay, haz;

  /// False when the source only provided accelerometer values.
  final bool hasGyroscope;

  IMUData({
    required this.ax,
    required this.ay,
    required this.az,
    required this.gx,
    required this.gy,
    required this.gz,
    this.hax,
    this.hay,
    this.haz,
    this.hasGyroscope = true,
  });

  /// Overall High-G acceleration in g (the length of the X/Y/Z vector), or
  /// null when the source sent no High-G values.
  double? get highGMagnitude {
    final x = hax, y = hay, z = haz;
    if (x == null || y == null || z == null) return null;
    return sqrt(x * x + y * y + z * z);
  }

  /// Parses a BLE notification. The BLE firmware sends `ax,ay,az,gx,gy,gz`
  /// with acceleration in m/s² and gyroscope in degrees/second, so the
  /// gyroscope values are converted to radians/second here. It may append
  /// `hax,hay,haz`: the High-G accelerometer in g.
  static IMUData? tryParseEsp32BleCsv(String input) {
    final parts = input.trim().split(',');
    if (parts.length >= 6) {
      final values = parts
          .take(9)
          .map((p) => double.tryParse(p.trim()))
          .toList();
      bool valid(double? value) => value != null && value.isFinite;
      if (values.take(6).every(valid)) {
        const degreesToRadians = pi / 180;
        final hasHighG = values.length == 9 && values.skip(6).every(valid);
        return IMUData(
          ax: values[0]!,
          ay: values[1]!,
          az: values[2]!,
          gx: values[3]! * degreesToRadians,
          gy: values[4]! * degreesToRadians,
          gz: values[5]! * degreesToRadians,
          hax: hasHighG ? values[6] : null,
          hay: hasHighG ? values[7] : null,
          haz: hasHighG ? values[8] : null,
        );
      }
    }
    return null;
  }

  /// Parses accelerometer-only output such as the ADXL343 example sketch:
  /// `X: -1.234  Y: 2.5  Z: 9.80665  m/s^2`. Values are already in m/s².
  static IMUData? _tryParseAccelerometerOnly(String input) {
    const number = r'([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)';
    final match = RegExp(
      '^\\s*X:\\s*$number\\s*Y:\\s*$number\\s*Z:\\s*$number',
      caseSensitive: false,
    ).firstMatch(input);
    if (match == null) return null;
    final values = List<double>.generate(
      3,
      (index) => double.parse(match.group(index + 1)!),
    );
    if (values.any((value) => !value.isFinite)) return null;
    return IMUData(
      ax: values[0],
      ay: values[1],
      az: values[2],
      gx: 0,
      gy: 0,
      gz: 0,
      hasGyroscope: false,
    );
  }

  static IMUData? tryParse(String input) {
    final parts = input.trim().split(',');
    if (parts.length >= 6) {
      final values = parts.take(6).map(double.tryParse).toList();
      if (values.every((value) => value != null && value.isFinite)) {
        return IMUData(
          ax: values[0]!,
          ay: values[1]!,
          az: values[2]!,
          gx: values[3]!,
          gy: values[4]!,
          gz: values[5]!,
        );
      }
    }

    final labeled = RegExp(
      r'LowG\s*\[g\]\s*X:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
      r'\s*Y:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
      r'\s*Z:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?).*'
      r'Gyro\s*\[dps\]\s*X:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
      r'\s*Y:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
      r'\s*Z:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)',
      caseSensitive: false,
    ).firstMatch(input);
    if (labeled == null) return _tryParseAccelerometerOnly(input);

    final values = List<double>.generate(
      6,
      (index) => double.parse(labeled.group(index + 1)!),
    );
    if (values.any((value) => !value.isFinite)) return null;

    final highGMatch = RegExp(
      r'HighG\s*\[g\]\s*X:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
      r'\s*Y:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)'
      r'\s*Z:\s*([+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?)',
      caseSensitive: false,
    ).firstMatch(input);
    final highGValues = highGMatch == null
        ? null
        : List<double>.generate(
            3,
            (index) => double.parse(highGMatch.group(index + 1)!),
          );
    if (highGValues != null && highGValues.any((value) => !value.isFinite)) {
      return null;
    }

    const standardGravity = 9.80665;
    const degreesToRadians = pi / 180;
    return IMUData(
      ax: values[0] * standardGravity,
      ay: values[1] * standardGravity,
      az: values[2] * standardGravity,
      gx: values[3] * degreesToRadians,
      gy: values[4] * degreesToRadians,
      gz: values[5] * degreesToRadians,
      hax: highGValues?[0],
      hay: highGValues?[1],
      haz: highGValues?[2],
    );
  }
}

// Common Interface
abstract class SensorService {
  Stream<IMUData> get stream;
  Stream<String> get statusStream;
  String get status;
  void start();
  void stop();
}

// PC Mock Implementation
class MockSensorService implements SensorService {
  final _controller = StreamController<IMUData>.broadcast();
  final _statusController = StreamController<String>.broadcast();
  Timer? _timer;
  String _status = 'Mock sensor is running.';

  @override
  Stream<IMUData> get stream => _controller.stream;

  @override
  Stream<String> get statusStream => _statusController.stream;

  @override
  String get status => _status;

  @override
  void start() {
    _status = 'Mock sensor is running.';
    _statusController.add(_status);
    _timer = Timer.periodic(const Duration(milliseconds: 100), (t) {
      final time = t.tick * 0.1;
      _controller.add(
        IMUData(
          ax: sin(time),
          ay: cos(time),
          az: 9.81,
          gx: sin(time * 0.5),
          gy: cos(time * 0.5),
          gz: 0.0,
        ),
      );
    });
  }

  @override
  void stop() {
    _timer?.cancel();
  }
}

// Real USB Serial Implementation
class RealSensorService implements SensorService {
  final String portAddress;
  SerialPort? _port;
  SerialPortReader? _reader;
  final _controller = StreamController<IMUData>.broadcast();
  final _statusController = StreamController<String>.broadcast();
  String _buffer = '';
  String _status = 'Waiting to connect to the ESP32...';
  final int baudRate;

  RealSensorService(this.portAddress, {this.baudRate = 115200});

  void _setStatus(String value) {
    _status = value;
    _statusController.add(value);
  }

  // Normalizes port strings to prevent double /dev/ prefixes
  static String formatPortPath(String path) {
    if (path.isEmpty) return '';
    // Windows ports are plain names like COM3.
    if (Platform.isWindows) return path;
    return path.startsWith('/dev/') ? path : '/dev/$path';
  }

  static const _usbSerialKeywords = [
    'usb',
    'wch',
    'slab',
    'cp210',
    'ch34',
    'uart',
    'jtag',
  ];

  static String findArduinoPort() {
    final available = SerialPort.availablePorts;
    for (final port in available) {
      final name = port.toLowerCase();
      // On Windows the name is just COMx, so also check the port's
      // description and transport type.
      var description = '';
      var isUsb = false;
      final info = SerialPort(port);
      try {
        description = (info.description ?? '').toLowerCase();
        isUsb = info.transport == SerialPortTransport.usb;
      } catch (_) {
        // Metadata is optional; fall back to the name check.
      } finally {
        info.dispose();
      }
      if (isUsb ||
          _usbSerialKeywords.any(
            (k) => name.contains(k) || description.contains(k),
          )) {
        return formatPortPath(port);
      }
    }
    return '';
  }

  @override
  Stream<IMUData> get stream => _controller.stream;

  @override
  Stream<String> get statusStream => _statusController.stream;

  @override
  String get status => _status;

  @override
  void start() {
    try {
      _open();
    } catch (error) {
      debugPrint('[USB serial] $error');
      // The serial library has no iOS version, so loading it fails there with
      // one of these two errors.
      _setStatus(
        error is ArgumentError || error is UnsupportedError
            ? 'USB serial is not available on this device. Use Bluetooth LE.'
            : 'USB serial error: $error',
      );
    }
  }

  void _open() {
    _setStatus('Searching for an ESP32 USB serial port...');
    final target = portAddress.isNotEmpty
        ? formatPortPath(portAddress)
        : findArduinoPort();

    if (target.isEmpty) {
      final ports = SerialPort.availablePorts;
      _setStatus(
        ports.isEmpty
            ? 'No serial ports found. Connect the ESP32 by USB, then use '
                  'Reconnect.'
            : 'No likely ESP32 port found. Available ports: ${ports.join(', ')}',
      );
      return;
    }

    _setStatus('Opening $target...');
    _port = SerialPort(target);

    if (!_port!.openReadWrite()) {
      final lastErr = SerialPort.lastError;
      _setStatus('Could not open $target: $lastErr');
      return;
    }

    try {
      final config = _port!.config;
      config.baudRate = baudRate;
      _port!.config = config;
    } catch (e) {
      _setStatus('Could not configure $target at $baudRate baud: $e');
      _port!.close();
      return;
    }

    _setStatus(
      'Connected to $target at $baudRate baud; waiting for sensor data...',
    );
    _reader = SerialPortReader(_port!);
    _reader!.stream.listen(
      (Uint8List data) {
        _buffer += utf8.decode(data, allowMalformed: true);
        while (_buffer.contains('\n')) {
          int newlineIndex = _buffer.indexOf('\n');
          String line = _buffer.substring(0, newlineIndex).trim();
          _buffer = _buffer.substring(newlineIndex + 1);

          if (line.isNotEmpty) {
            final parsed = IMUData.tryParse(line);
            if (parsed == null) {
              _setStatus(
                'Received unrecognized sensor data from $target. Expected six CSV '
                'values or labeled LowG/Gyro values with optional HighG [g] data; '
                'got: $line',
              );
            } else {
              _setStatus('Receiving sensor data from $target.');
              _controller.add(parsed);
            }
          }
        }
      },
      onError: (Object err) {
        _setStatus('Serial read error on $target: $err');
      },
      onDone: () {
        _setStatus('Serial connection to $target closed.');
      },
    );
  }

  @override
  void stop() {
    _reader?.close();
    _port?.close();
  }
}

// Bluetooth LE Implementation
//
// Searches for the ESP32 advertising [serviceUuid] for up to
// [searchDuration], connects, and subscribes to notifications on
// [characteristicUuid]. If the connection is lost it searches again, for the
// same length of time. Each notification (or each newline-terminated line, if
// the firmware sends newlines) should be `ax,ay,az,gx,gy,gz` — see README.md.
class BleSensorService implements SensorService {
  static final serviceUuid = Guid('4fafc201-1fb5-459e-8fcc-c5c9c331914b');
  static final characteristicUuid = Guid(
    'beb5483e-36e1-4688-b7f5-ea07361b26a8',
  );

  /// How long the app searches at startup and after a lost connection.
  static const searchDuration = Duration(minutes: 5);

  final _controller = StreamController<IMUData>.broadcast();
  final _statusController = StreamController<String>.broadcast();
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  BluetoothDevice? _device;
  Completer<BluetoothDevice?>? _scanResult;
  String _buffer = '';
  bool _stopped = false;
  String _status = 'Waiting to connect to the ESP32 over Bluetooth LE...';

  late final _keeper = ConnectionKeeper<BluetoothDevice>(
    scan: _scan,
    cancelScan: _cancelScan,
    connect: _connectTo,
    untilDisconnected: _untilDisconnected,
    disconnect: _disconnectQuietly,
    onStatus: _setSearchStatus,
    searchDuration: searchDuration,
  );

  @override
  Stream<IMUData> get stream => _controller.stream;

  @override
  Stream<String> get statusStream => _statusController.stream;

  @override
  String get status => _status;

  void _setStatus(String value) {
    if (_stopped) return;
    // Each change also goes to the console, to help diagnose connection
    // problems from `flutter run` output.
    if (value != _status) debugPrint('[Bluetooth] $value');
    _status = value;
    _statusController.add(value);
  }

  @override
  void start() {
    _stopped = false;
    unawaited(_run());
  }

  Future<void> _run() async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        _setStatus('Bluetooth LE is not supported on this device.');
        return;
      }
      await _keeper.run();
    } catch (e) {
      _setStatus('Bluetooth error: $e');
    }
  }

  /// Scans until the ESP32 is seen, or until [_cancelScan] is called.
  Future<BluetoothDevice?> _scan() async {
    final result = Completer<BluetoothDevice?>();
    _scanResult = result;
    StreamSubscription<List<ScanResult>>? scanSub;
    try {
      if (!await _bluetoothIsOn(result)) return null;

      scanSub = FlutterBluePlus.onScanResults.listen(
        (results) {
          if (result.isCompleted) return;
          // Check the advertised services here too: the Windows plugin
          // ignores the withServices filter and reports every nearby device.
          for (final found in results) {
            if (found.advertisementData.serviceUuids.contains(serviceUuid)) {
              result.complete(found.device);
              return;
            }
          }
        },
        // A scan the system refuses (Android does this when scans start too
        // often) reports an error and finds nothing. The next fresh scan,
        // a few seconds later, takes over.
        onError: (Object error) => debugPrint('[Bluetooth] Scan error: $error'),
      );
      // No timeout here: the search window ends the scan through _cancelScan.
      await FlutterBluePlus.startScan(withServices: [serviceUuid]);
      return await result.future;
    } finally {
      await scanSub?.cancel();
      try {
        await FlutterBluePlus.stopScan();
      } catch (_) {
        // Nothing to stop.
      }
      if (identical(_scanResult, result)) _scanResult = null;
    }
  }

  void _cancelScan() {
    final result = _scanResult;
    if (result != null && !result.isCompleted) result.complete(null);
  }

  /// Waits for Bluetooth to be switched on, since a scan cannot start while
  /// it is off. Returns false if the scan was cancelled first.
  Future<bool> _bluetoothIsOn(Completer<BluetoothDevice?> scan) async {
    final on = Completer<void>();
    final adapterSub = FlutterBluePlus.adapterState.listen((state) {
      if (state == BluetoothAdapterState.on && !on.isCompleted) on.complete();
    }, onError: (Object _) {});
    // Only say so if it stays off: at startup the state is briefly unknown,
    // and on Apple devices it stays that way until Bluetooth access is allowed.
    final offNotice = Timer(const Duration(seconds: 3), () {
      _setStatus(_bluetoothOffStatus);
    });
    try {
      await Future.any<void>([on.future, scan.future]);
    } finally {
      offNotice.cancel();
      await adapterSub.cancel();
    }
    if (scan.isCompleted) return false;
    // Bluetooth is on: put the search message back if the notice replaced it.
    if (_status == _bluetoothOffStatus) _setStatus(_searchStatus);
    return true;
  }

  static const _bluetoothOffStatus =
      'Bluetooth is off or not allowed for this app. Turn it on to search.';

  // The search's own latest message, restored once Bluetooth is back on.
  String _searchStatus = '';

  void _setSearchStatus(String value) {
    _searchStatus = value;
    _setStatus(value);
  }

  /// Connects to [device] and starts its readings. Returns null on success,
  /// or a sentence saying what went wrong.
  Future<String?> _connectTo(BluetoothDevice device) async {
    final name = device.platformName.isNotEmpty
        ? device.platformName
        : device.remoteId.str;
    _device = device;
    _buffer = '';
    try {
      _setStatus('Connecting to $name...');
      // Personal / nonprofit / educational license tier (see README.md).
      await device.connect(
        license: License.nonprofit,
        timeout: const Duration(seconds: 15),
      );
      if (_stopped) return 'The search was stopped.';

      _setStatus('Connected to $name; discovering services...');
      final services = await device.discoverServices();
      BluetoothCharacteristic? characteristic;
      for (final service in services) {
        if (service.uuid != serviceUuid) continue;
        for (final c in service.characteristics) {
          if (c.uuid == characteristicUuid) characteristic = c;
        }
      }
      if (characteristic == null) {
        await _disconnectQuietly(device);
        return 'Connected to $name, but it has no sensor characteristic '
            '$characteristicUuid.';
      }

      for (final sub in _subscriptions) {
        unawaited(sub.cancel());
      }
      _subscriptions.clear();
      final valueSub = characteristic.onValueReceived.listen(
        (value) => _handleValue(value, name),
      );
      device.cancelWhenDisconnected(valueSub);
      _subscriptions.add(valueSub);
      await characteristic.setNotifyValue(true);
      _setStatus('Connected to $name; waiting for sensor data...');
      return null;
    } catch (e) {
      await _disconnectQuietly(device);
      final detail = e is FlutterBluePlusException
          ? (e.description ?? '$e')
          : '$e';
      return 'Could not connect to $name ($detail).';
    }
  }

  Future<void> _untilDisconnected(BluetoothDevice device) async {
    await device.connectionState.firstWhere(
      (state) => state == BluetoothConnectionState.disconnected,
      orElse: () => BluetoothConnectionState.disconnected,
    );
    _buffer = '';
  }

  Future<void> _disconnectQuietly(BluetoothDevice device) async {
    try {
      await device.disconnect();
    } catch (_) {
      // Already disconnected.
    }
  }

  void _handleValue(List<int> value, String name) {
    // Anything from the ESP32 shows the connection is alive.
    _keeper.noteActivity();
    final text = utf8.decode(value, allowMalformed: true);

    // Firmware without newlines sends one complete record per notification.
    if (!text.contains('\n') && _buffer.isEmpty) {
      _handleRecord(text, name);
      return;
    }

    _buffer += text;
    var newlineIndex = _buffer.indexOf('\n');
    while (newlineIndex >= 0) {
      final line = _buffer.substring(0, newlineIndex);
      _buffer = _buffer.substring(newlineIndex + 1);
      _handleRecord(line, name);
      newlineIndex = _buffer.indexOf('\n');
    }
  }

  void _handleRecord(String record, String name) {
    final line = record.trim();
    if (line.isEmpty) return;
    final parsed = IMUData.tryParseEsp32BleCsv(line) ?? IMUData.tryParse(line);
    if (parsed == null) {
      _setStatus(
        'Received unrecognized data from $name. Expected ax,ay,az,gx,gy,gz; '
        'got: $line',
      );
      return;
    }
    if (!_status.startsWith('Receiving')) {
      _setStatus('Receiving sensor data from $name over Bluetooth LE.');
    }
    _controller.add(parsed);
  }

  @override
  void stop() {
    _stopped = true;
    _keeper.stop();
    for (final sub in _subscriptions) {
      sub.cancel();
    }
    _subscriptions.clear();
    _buffer = '';
    FlutterBluePlus.stopScan().catchError((_) {});
    _device?.disconnect().catchError((_) {});
    _device = null;
  }
}
