import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:imu_monitor/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// Records the vibration requests the app sends to the device.
  List<Object?> recordHaptics() {
    final calls = <Object?>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') calls.add(call.arguments);
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    return calls;
  }

  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('higher sensitivity warns at lower impacts', () {
    expect(ConcussionSensitivity.low.thresholdG, 75);
    expect(ConcussionSensitivity.medium.thresholdG, 50);
    expect(ConcussionSensitivity.high.thresholdG, 25);
  });

  test('starts with haptics on, medium strength, medium sensitivity', () {
    final settings = AppSettings();

    expect(settings.hapticsEnabled, isTrue);
    expect(settings.hapticStrength, HapticStrength.medium);
    expect(settings.sensitivity, ConcussionSensitivity.medium);
  });

  test('saved settings come back after a restart', () async {
    final settings = AppSettings()
      ..setHapticsEnabled(false)
      ..setHapticStrength(HapticStrength.strong)
      ..setSensitivity(ConcussionSensitivity.high);
    await pumpEventQueue();

    final reloaded = AppSettings();
    await reloaded.load();

    expect(reloaded.hapticsEnabled, isFalse);
    expect(reloaded.hapticStrength, HapticStrength.strong);
    expect(reloaded.sensitivity, ConcussionSensitivity.high);
    settings.dispose();
    reloaded.dispose();
  });

  test('unrecognized saved values fall back to the defaults', () async {
    SharedPreferences.setMockInitialValues({
      'hapticStrength': 'earthquake',
      'concussionSensitivity': 'extreme',
    });

    final settings = AppSettings();
    await settings.load();

    expect(settings.hapticStrength, HapticStrength.medium);
    expect(settings.sensitivity, ConcussionSensitivity.medium);
  });

  test('vibrates at the chosen strength', () async {
    final haptics = recordHaptics();
    final settings = AppSettings();

    settings.setHapticStrength(HapticStrength.light);
    await settings.playHaptic();
    settings.setHapticStrength(HapticStrength.strong);
    await settings.playHaptic();

    expect(haptics, [
      'HapticFeedbackType.lightImpact',
      'HapticFeedbackType.heavyImpact',
    ]);
  });

  test('does not vibrate when haptic feedback is off', () async {
    final haptics = recordHaptics();
    final settings = AppSettings()..setHapticsEnabled(false);

    await settings.playHaptic();

    expect(haptics, isEmpty);
  });
}
