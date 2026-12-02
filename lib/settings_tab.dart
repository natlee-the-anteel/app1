import 'package:flutter/material.dart';

import 'settings.dart';

/// The Settings tab: haptic feedback and concussion detection sensitivity.
class SettingsTab extends StatelessWidget {
  const SettingsTab({super.key, required this.settings});

  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: settings,
      builder: (context, _) => ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _section(context, 'Haptic feedback', [
            SwitchListTile(
              title: const Text('Haptic feedback'),
              subtitle: const Text(
                'Vibrate when a possible concussion is detected',
              ),
              value: settings.hapticsEnabled,
              onChanged: (value) {
                settings.setHapticsEnabled(value);
                settings.playHaptic();
              },
            ),
            ListTile(
              title: const Text('Strength'),
              enabled: settings.hapticsEnabled,
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: SegmentedButton<HapticStrength>(
                    showSelectedIcon: false,
                    segments: [
                      for (final strength in HapticStrength.values)
                        ButtonSegment(
                          value: strength,
                          label: Text(strength.label),
                        ),
                    ],
                    selected: {settings.hapticStrength},
                    onSelectionChanged: settings.hapticsEnabled
                        ? (selection) {
                            settings.setHapticStrength(selection.first);
                            // Lets the user feel the strength they picked.
                            settings.playHaptic();
                          }
                        : null,
                  ),
                ),
              ),
            ),
            if (!AppSettings.deviceCanVibrate)
              const ListTile(
                dense: true,
                leading: Icon(Icons.info_outline),
                title: Text(
                  'This device cannot vibrate. Haptic feedback works on '
                  'phones and tablets.',
                ),
              ),
          ]),
          const SizedBox(height: 12),
          _section(context, 'Concussion detection', [
            ListTile(
              title: const Text('Sensitivity'),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SizedBox(height: 8),
                  SegmentedButton<ConcussionSensitivity>(
                    showSelectedIcon: false,
                    segments: [
                      for (final level in ConcussionSensitivity.values)
                        ButtonSegment(value: level, label: Text(level.label)),
                    ],
                    selected: {settings.sensitivity},
                    onSelectionChanged: (selection) =>
                        settings.setSensitivity(selection.first),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Warns when High-G acceleration goes above '
                    '${settings.sensitivity.thresholdG.toStringAsFixed(0)} g. '
                    'Higher sensitivity warns at lighter impacts.',
                  ),
                ],
              ),
            ),
          ]),
        ],
      ),
    );
  }

  Widget _section(BuildContext context, String title, List<Widget> children) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                title,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            ...children,
          ],
        ),
      ),
    );
  }
}
