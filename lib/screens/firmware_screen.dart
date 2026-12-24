import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/firmware/firmware_release.dart';
import 'package:open_car_app/models/vehicle_definition.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/device_firmware_provider.dart';
import 'package:open_car_app/providers/firmware_update_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/widgets/settings_rows.dart';

/// The firmware of the car's device: what it runs, installing a newer
/// release, and moving the device to another car. Over Bluetooth only. Opened
/// from settings. See "Firmware" in `docs/ui-screens.md`.
class FirmwareScreen extends ConsumerWidget {
  const FirmwareScreen({super.key});

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const FirmwareScreen()));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final update = ref.watch(firmwareUpdateProvider);
    final firmware = ref.watch(deviceFirmwareProvider);
    final vehicle = ref.watch(selectedVehicleProvider);
    if (vehicle == null) return const SizedBox.shrink();

    return Scaffold(
      appBar: AppBar(title: const Text('Firmware')),
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          8,
          16,
          24 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          if (update != null)
            _UpdateCard(update: update)
          else ...[
            _InstalledCard(firmware: firmware),
            ..._choices(context, ref, vehicle, firmware),
          ],
        ],
      ),
    );
  }

  List<Widget> _choices(
    BuildContext context,
    WidgetRef ref,
    VehicleDefinition vehicle,
    DeviceFirmware? firmware,
  ) {
    // Watched from the start: the device repeats it only every few seconds.
    final access = ref.watch(phoneAccessStateProvider);
    if (!ref.watch(transportTypeProvider).carriesSystemCommands) {
      return const [
        SizedBox(height: 16),
        _Note(
          'Stand near the vehicle and connect over Bluetooth to update the '
          'device.',
        ),
      ];
    }
    if (firmware == null) return const [];
    if (!firmware.updateSupported) {
      return const [
        SizedBox(height: 16),
        _Note(
          "This device can't be updated over Bluetooth. Connect it to a "
          'computer to update it.',
        ),
      ];
    }
    if (access != null && isOutrankedByValidatedPhone(access)) {
      return const [
        SizedBox(height: 16),
        _Note(
          'Only a phone validated in this car can update the device. Validate '
          'this phone first, from settings.',
        ),
      ];
    }
    return [
      const SettingsSectionTitle('Updates'),
      _ReleasesCard(vehicle: vehicle, firmware: firmware),
      const SettingsSectionTitle('Another car'),
      SettingsCard(
        children: [
          SettingsRow(
            title: 'Move the device to another car',
            subtitle: 'Installs the firmware for that car',
            opensScreen: true,
            onTap: () => _moveToAnotherCar(context, ref, vehicle),
          ),
        ],
      ),
    ];
  }

  Future<void> _moveToAnotherCar(
    BuildContext context,
    WidgetRef ref,
    VehicleDefinition current,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    final target = await showDialog<VehicleDefinition>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Which car?'),
        scrollable: true,
        content: SettingsCard(
          children: [
            for (final vehicle in ref.read(availableVehiclesProvider))
              if (vehicle.platformId != current.platformId)
                SettingsRow(
                  title: vehicle.platformLabel,
                  opensScreen: true,
                  onTap: () => Navigator.of(context).pop(vehicle),
                ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
    if (target == null || !context.mounted) return;

    final FirmwareRelease? release;
    try {
      final releases = await ref.read(
        firmwareReleaseListProvider(target.platformName).future,
      );
      release = releases.firstOrNull;
    } catch (e) {
      messenger.showSnackBar(SnackBar(content: Text(firmwareErrorText(e))));
      return;
    }
    if (!context.mounted) return;
    if (release == null) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            'There is no ${target.platformLabel} firmware for this device yet.',
          ),
        ),
      );
      return;
    }
    final confirmed = await confirmSettingsAction(
      context,
      title: 'Move the device to another car?',
      message:
          'The device gets the ${target.platformLabel} firmware and no longer '
          'works with this car. It keeps its paired phones, Wi-Fi network and '
          'MQTT broker, and forgets the control approval and which phones were '
          'validated. The app forgets the name, the dashboard layouts and the '
          'last state of this car.\n\n$_installNote',
      action: 'Move',
      danger: true,
    );
    if (!confirmed) return;
    await ref
        .read(firmwareUpdateProvider.notifier)
        .install(release, allowPlatformChange: true);
  }
}

const _installNote =
    'The car must be in park. Stay near it with the app open: this takes a '
    'few minutes, and the device restarts at the end.';

Future<void> _confirmInstall(
  BuildContext context,
  WidgetRef ref,
  FirmwareRelease release, {
  required bool older,
}) async {
  final confirmed = await confirmSettingsAction(
    context,
    title: 'Install version ${release.version}?',
    message: older
        ? 'This is older than what the device runs, and may not understand '
              'settings made since.\n\n$_installNote'
        : _installNote,
    action: 'Install',
  );
  if (!confirmed) return;
  await ref.read(firmwareUpdateProvider.notifier).install(release);
}

class _InstalledCard extends StatelessWidget {
  const _InstalledCard({required this.firmware});

  final DeviceFirmware? firmware;

  @override
  Widget build(BuildContext context) {
    final firmware = this.firmware;
    return SettingsCard(
      children: [
        SettingsRow(
          title: 'Installed',
          value: firmware == null || firmware.version.isEmpty
              ? '—'
              : firmware.version,
        ),
        if (firmware?.onTrial ?? false)
          const SettingsRow(
            title: 'Checking the new firmware…',
            subtitle: 'The device confirms it after a few seconds.',
          ),
        if (firmware?.rolledBack ?? false)
          const SettingsRow(
            title: "The last update didn't work",
            subtitle: 'The device went back to the firmware it had.',
          ),
      ],
    );
  }
}

/// The newer release if there is one, and every other one with the developer
/// options on.
class _ReleasesCard extends ConsumerWidget {
  const _ReleasesCard({required this.vehicle, required this.firmware});

  final VehicleDefinition vehicle;
  final DeviceFirmware firmware;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = firmwareReleaseListProvider(vehicle.platformName);
    final releases = ref.watch(provider);
    final developer = ref.watch(developerOptionsProvider);
    return SettingsCard(
      children: switch (releases) {
        AsyncData(:final value) => [
          if (value.firstOrNull case final newest?
              when firmware.isOlderThan(newest.version))
            _AvailableRow(
              release: newest,
              enabled: !firmware.onTrial,
              onInstall: () =>
                  _confirmInstall(context, ref, newest, older: false),
            )
          else
            SettingsRow(
              title: value.isEmpty
                  ? 'No release for this device yet'
                  : 'Up to date',
            ),
          if (developer)
            for (final release in value)
              if (!(release == value.first &&
                  firmware.isOlderThan(release.version)))
                SettingsRow(
                  title: 'Version ${release.version}',
                  value: '${release.version}' == firmware.version
                      ? 'Installed'
                      : null,
                  opensScreen: true,
                  enabled: !firmware.onTrial,
                  onTap: () => _confirmInstall(
                    context,
                    ref,
                    release,
                    older: !firmware.isOlderThan(release.version),
                  ),
                ),
        ],
        AsyncError() => [
          SettingsRow(
            title: "Couldn't check for updates",
            subtitle: 'Check your internet connection. Tap to try again.',
            onTap: () => ref.invalidate(provider),
          ),
        ],
        _ => const [SettingsRow(title: 'Checking for updates…')],
      },
    );
  }
}

class _AvailableRow extends StatelessWidget {
  const _AvailableRow({
    required this.release,
    required this.enabled,
    required this.onInstall,
  });

  final FirmwareRelease release;
  final bool enabled;
  final VoidCallback onInstall;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Text(
            'Version ${release.version} is available',
            style: Theme.of(context).textTheme.bodyLarge,
          ),
          if (release.notes.isNotEmpty)
            Text(
              _plainNotes(release.notes),
              maxLines: 12,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: context.tokens.textSecondary,
              ),
            ),
          FilledButton(
            onPressed: enabled ? onInstall : null,
            child: const Text('Install'),
          ),
        ],
      ),
    );
  }

  /// The notes are simple Markdown lists under headings.
  static String _plainNotes(String markdown) => markdown
      .replaceAll(RegExp(r'^#+\s*', multiLine: true), '')
      .replaceAll(RegExp(r'^[-*]\s+', multiLine: true), '• ')
      .replaceAll('`', '');
}

/// An update under way, or how it ended.
class _UpdateCard extends ConsumerWidget {
  const _UpdateCard({required this.update});

  final FirmwareUpdate update;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = context.tokens;
    final text = Theme.of(context).textTheme;
    final notifier = ref.read(firmwareUpdateProvider.notifier);
    final version = update.release.version;
    final (title, detail) = switch (update.step) {
      FirmwareUpdateStep.downloading => (
        'Downloading version $version',
        'From the internet to this phone.',
      ),
      FirmwareUpdateStep.sending => (
        'Sending version $version to the device',
        'Stay near the car and keep the app open.',
      ),
      FirmwareUpdateStep.installing => (
        'Installing version $version',
        'The device checks it and restarts.',
      ),
      FirmwareUpdateStep.confirming => (
        'Checking version $version',
        'The device runs it, and goes back to the previous one if it '
            "doesn't work.",
      ),
      FirmwareUpdateStep.done => ('Version $version is installed', null),
      FirmwareUpdateStep.failed => ('The update failed', update.error),
    };
    final measured = update.canCancel;
    return SettingsCard(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              Text(title, style: text.bodyLarge),
              if (update.isRunning)
                LinearProgressIndicator(
                  value: measured ? update.progress : null,
                  semanticsLabel: title,
                ),
              if (measured)
                Text(
                  '${(update.progress * 100).floor()}%',
                  style: text.bodyMedium?.copyWith(color: tokens.textSecondary),
                ),
              if (detail != null)
                Text(
                  detail,
                  style: text.bodyMedium?.copyWith(
                    color: update.step == FirmwareUpdateStep.failed
                        ? tokens.danger
                        : tokens.textSecondary,
                  ),
                ),
              if (update.canCancel)
                OutlinedButton(
                  onPressed: notifier.cancel,
                  child: const Text('Cancel'),
                ),
              if (!update.isRunning)
                FilledButton(
                  onPressed: notifier.dismiss,
                  child: const Text('OK'),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      SettingsCard(children: [SettingsRow(title: text)]);
}
