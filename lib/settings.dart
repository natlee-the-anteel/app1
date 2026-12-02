import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How strongly the device vibrates for a concussion warning.
enum HapticStrength {
  light('Light'),
  medium('Medium'),
  strong('Strong');

  const HapticStrength(this.label);
  final String label;
}

/// How easily the concussion warning triggers. Higher sensitivity warns at
/// lower impacts.
enum ConcussionSensitivity {
  low('Low', 75),
  medium('Medium', 50),
  high('High', 25);

  const ConcussionSensitivity(this.label, this.thresholdG);
  final String label;

  /// High-G acceleration, in g, above which the warning appears.
  final double thresholdG;
}

/// The user's choices from the Settings tab, saved between app launches.
class AppSettings extends ChangeNotifier {
  static const _hapticsEnabledKey = 'hapticsEnabled';
  static const _hapticStrengthKey = 'hapticStrength';
  static const _sensitivityKey = 'concussionSensitivity';

  bool _hapticsEnabled = true;
  HapticStrength _hapticStrength = HapticStrength.medium;
  ConcussionSensitivity _sensitivity = ConcussionSensitivity.medium;

  bool get hapticsEnabled => _hapticsEnabled;
  HapticStrength get hapticStrength => _hapticStrength;
  ConcussionSensitivity get sensitivity => _sensitivity;

  /// Only phones and tablets have a vibration motor.
  static bool get deviceCanVibrate =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  /// Reads the saved settings. Keeps the defaults for anything not saved yet
  /// or when storage is unavailable.
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _hapticsEnabled = prefs.getBool(_hapticsEnabledKey) ?? _hapticsEnabled;
      _hapticStrength = _byName(
        HapticStrength.values,
        prefs.getString(_hapticStrengthKey),
        _hapticStrength,
      );
      _sensitivity = _byName(
        ConcussionSensitivity.values,
        prefs.getString(_sensitivityKey),
        _sensitivity,
      );
      notifyListeners();
    } catch (_) {
      // The defaults stay in effect.
    }
  }

  void setHapticsEnabled(bool value) {
    if (value == _hapticsEnabled) return;
    _hapticsEnabled = value;
    notifyListeners();
    _save((prefs) => prefs.setBool(_hapticsEnabledKey, value));
  }

  void setHapticStrength(HapticStrength value) {
    if (value == _hapticStrength) return;
    _hapticStrength = value;
    notifyListeners();
    _save((prefs) => prefs.setString(_hapticStrengthKey, value.name));
  }

  void setSensitivity(ConcussionSensitivity value) {
    if (value == _sensitivity) return;
    _sensitivity = value;
    notifyListeners();
    _save((prefs) => prefs.setString(_sensitivityKey, value.name));
  }

  /// Vibrates once at the chosen strength when haptic feedback is on. Does
  /// nothing on devices without a vibration motor.
  Future<void> playHaptic() async {
    if (!_hapticsEnabled) return;
    switch (_hapticStrength) {
      case HapticStrength.light:
        await HapticFeedback.lightImpact();
      case HapticStrength.medium:
        await HapticFeedback.mediumImpact();
      case HapticStrength.strong:
        await HapticFeedback.heavyImpact();
    }
  }

  Future<void> _save(Future<bool> Function(SharedPreferences) write) async {
    try {
      await write(await SharedPreferences.getInstance());
    } catch (_) {
      // The setting still applies until the app closes.
    }
  }

  static T _byName<T extends Enum>(List<T> values, String? name, T fallback) {
    for (final value in values) {
      if (value.name == name) return value;
    }
    return fallback;
  }
}
