import 'dart:async';

/// Finds the ESP32 and keeps it connected.
///
/// - Searches for up to [searchDuration] when started.
/// - While searching, starts a fresh scan every [scanRestartInterval]. A scan
///   left running for minutes can stop reporting devices on some systems,
///   where a newly started one finds them at once.
/// - If a connection attempt fails, keeps searching in the same window.
/// - Treats a connection as lost when the system reports it, or when the
///   ESP32 has sent nothing for [silenceTimeout]. It then disconnects cleanly
///   and starts a fresh search window.
/// - Stops when a window ends with nothing connected; start a new keeper to
///   search again.
///
/// The Bluetooth work itself is passed in, so these rules can be tested
/// without a radio. [D] is whatever identifies a found device.
class ConnectionKeeper<D> {
  ConnectionKeeper({
    required this.scan,
    required this.cancelScan,
    required this.connect,
    required this.untilDisconnected,
    required this.disconnect,
    required this.onStatus,
    this.searchDuration = const Duration(minutes: 5),
    this.scanRestartInterval = const Duration(seconds: 15),
    this.scanRestartPause = const Duration(seconds: 1),
    this.retryDelay = const Duration(seconds: 8),
    this.silenceTimeout = const Duration(seconds: 6),
  });

  /// Scans until the ESP32 is found. Completes with null if [cancelScan] is
  /// called first.
  final Future<D?> Function() scan;

  /// Ends a scan that is in progress.
  final void Function() cancelScan;

  /// Connects to a found device and starts its readings. Returns null on
  /// success, or a sentence saying what went wrong.
  final Future<String?> Function(D device) connect;

  /// Completes when the system reports that the connection has ended.
  final Future<void> Function(D device) untilDisconnected;

  /// Releases everything held for a device whose connection has ended, so
  /// the system does not keep a half-open link to it.
  final Future<void> Function(D device) disconnect;

  /// Receives the text to show the user.
  final void Function(String status) onStatus;

  /// How long one search lasts.
  final Duration searchDuration;

  /// How long one scan runs before it is replaced by a fresh one.
  final Duration scanRestartInterval;

  /// The gap between ending one scan and starting the next.
  final Duration scanRestartPause;

  /// The pause between a failed connection attempt and the next scan. Android
  /// blocks an app that starts 5 scans within 30 seconds, so scans must start
  /// more than 7.5 seconds apart on average.
  final Duration retryDelay;

  /// How long a connected ESP32 may send nothing before the connection is
  /// treated as lost. The firmware sends something at least once a second.
  final Duration silenceTimeout;

  /// A last wait after [silenceTimeout] runs out. A phone can pause the app in
  /// the background; when it resumes, the countdown has already run out, and
  /// this gives the readings that were waiting time to arrive first.
  static const silenceGrace = Duration(seconds: 1);

  bool _stopped = false;
  Completer<void>? _pause;
  Completer<_ConnectionEnd>? _connectionEnd;
  Timer? _silenceTimer;

  String get _durationText {
    final minutes = searchDuration.inMinutes;
    if (minutes >= 1) return minutes == 1 ? '1 minute' : '$minutes minutes';
    return '${searchDuration.inSeconds} seconds';
  }

  /// Runs until a search ends with nothing connected, or [stop] is called.
  Future<void> run() async {
    _ConnectionEnd? previousEnd;
    while (!_stopped) {
      final again = 'Searching for it again (for up to $_durationText)...';
      onStatus(switch (previousEnd) {
        null => 'Searching for the ESP32 (for up to $_durationText)...',
        _ConnectionEnd.reported =>
          'The connection to the ESP32 was lost. $again',
        _ConnectionEnd.silent => 'The ESP32 stopped sending readings. $again',
      });
      final search = await _search();
      if (_stopped) return;

      final end = search.connectionEnd;
      if (end == null) {
        final problem = search.lastProblem;
        onStatus(
          problem == null
              ? 'No ESP32 found after $_durationText. Use Search again to '
                    'keep looking.'
              : 'Stopped searching after $_durationText. $problem Use Search '
                    'again to keep looking.',
        );
        return;
      }
      previousEnd = end;
    }
  }

  /// Call whenever the connected ESP32 sends anything. It restarts the
  /// countdown that treats a silent connection as lost.
  void noteActivity() {
    final end = _connectionEnd;
    if (end == null || end.isCompleted) return;
    _silenceTimer?.cancel();
    _silenceTimer = Timer(silenceTimeout, () {
      _silenceTimer = Timer(silenceGrace, () {
        if (!end.isCompleted) end.complete(_ConnectionEnd.silent);
      });
    });
  }

  /// Ends the search, or the wait while connected.
  void stop() {
    _stopped = true;
    cancelScan();
    _endPause();
    final end = _connectionEnd;
    if (end != null && !end.isCompleted) end.complete(_ConnectionEnd.reported);
  }

  /// One search window. `connectionEnd` says how a connection that was made
  /// has ended. It is null if the window ran out instead; `lastProblem` is
  /// then the last failed attempt's problem, or null if no device was found.
  Future<({_ConnectionEnd? connectionEnd, String? lastProblem})>
  _search() async {
    var expired = false;
    String? lastProblem;
    final window = Timer(searchDuration, () {
      expired = true;
      cancelScan();
      _endPause();
    });
    try {
      while (!_stopped && !expired) {
        final device = await _scanOnce();
        if (_stopped || expired) break;
        if (device == null) {
          // This scan ran its time. Start a fresh one.
          await _wait(scanRestartPause);
          continue;
        }

        final problem = await connect(device);
        if (_stopped) break;
        if (problem == null) {
          window.cancel();
          final end = await _whileConnected(device);
          if (!_stopped) {
            await disconnect(device);
            // Gives the ESP32 a moment to start advertising again, and keeps
            // scan starts spaced out if connections keep failing early.
            await _wait(scanRestartPause);
          }
          return (connectionEnd: end, lastProblem: null);
        }

        lastProblem = problem;
        if (expired) break;
        onStatus('$problem Still searching...');
        await _wait(retryDelay);
      }
    } finally {
      window.cancel();
    }
    return (connectionEnd: null, lastProblem: lastProblem);
  }

  /// One scan, ended after [scanRestartInterval] if nothing was found.
  Future<D?> _scanOnce() async {
    final restart = Timer(scanRestartInterval, cancelScan);
    try {
      return await scan();
    } finally {
      restart.cancel();
    }
  }

  /// Waits for the connection to end, by the system's report or by silence.
  Future<_ConnectionEnd> _whileConnected(D device) async {
    final end = Completer<_ConnectionEnd>();
    _connectionEnd = end;
    void reported(Object? _) {
      if (!end.isCompleted) end.complete(_ConnectionEnd.reported);
    }

    unawaited(untilDisconnected(device).then(reported, onError: reported));
    noteActivity(); // starts the silence countdown
    try {
      return await end.future;
    } finally {
      _silenceTimer?.cancel();
      _silenceTimer = null;
      _connectionEnd = null;
    }
  }

  Future<void> _wait(Duration duration) {
    final pause = Completer<void>();
    _pause = pause;
    final timer = Timer(duration, _endPause);
    return pause.future.whenComplete(timer.cancel);
  }

  void _endPause() {
    final pause = _pause;
    _pause = null;
    if (pause != null && !pause.isCompleted) pause.complete();
  }
}

/// How a connection ended.
enum _ConnectionEnd {
  /// The system reported the disconnection.
  reported,

  /// The ESP32 sent nothing for too long.
  silent,
}
