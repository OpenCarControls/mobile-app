import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_car_app/config/developer_options_config.dart';
import 'package:open_car_app/firmware/firmware_version.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// The firmware the device runs, as it reports it over Bluetooth
/// (`SystemState.firmware` and `firmware_version`).
class DeviceFirmware {
  const DeviceFirmware({
    required this.platformId,
    required this.version,
    required this.hardwareProfile,
    required this.updateSupported,
    required this.onTrial,
    required this.rolledBack,
  });

  /// The vehicle platform it is for. Not always the paired vehicle's: right
  /// after the device was moved to another car it is the new one.
  final int platformId;
  final String version;

  /// Which releases fit this device.
  final String hardwareProfile;
  final bool updateSupported;

  /// An update that hasn't confirmed itself yet.
  final bool onTrial;

  /// The last update didn't work, and the device went back to this firmware.
  final bool rolledBack;

  /// Whether [release] is newer. Any release is, for a development build.
  bool isOlderThan(FirmwareVersion release) {
    final running = FirmwareVersion.tryParse(version);
    return running == null || running.compareTo(release) < 0;
  }

  @override
  bool operator ==(Object other) =>
      other is DeviceFirmware &&
      other.platformId == platformId &&
      other.version == version &&
      other.hardwareProfile == hardwareProfile &&
      other.updateSupported == updateSupported &&
      other.onTrial == onTrial &&
      other.rolledBack == rolledBack;

  @override
  int get hashCode => Object.hash(
    platformId,
    version,
    hardwareProfile,
    updateSupported,
    onTrial,
    rolledBack,
  );
}

/// Null until the device reports its firmware on the current connection, and
/// again when the connection changes. Never cached. Firmware from before
/// updates existed never reports it.
class DeviceFirmwareNotifier extends Notifier<DeviceFirmware?> {
  @override
  DeviceFirmware? build() {
    final transport = ref.watch(carTransportProvider);
    if (!transport.transportType.carriesSystemCommands) return null;
    // Unlike the other device providers this one listens to a device of
    // another platform: that is how it shows that it was moved.
    final subscription = transport.messages.listen(_onMessage);
    ref.onDispose(subscription.cancel);
    return null;
  }

  void _onMessage(DeviceToApp msg) {
    if (!msg.hasStateUpdate() || !msg.stateUpdate.hasSystemState()) return;
    final system = msg.stateUpdate.systemState;
    if (!system.hasFirmware()) return;
    final firmware = system.firmware;
    state = DeviceFirmware(
      platformId: msg.platformId,
      version: system.firmwareVersion,
      hardwareProfile: firmware.hardwareProfile,
      updateSupported: firmware.updateSupported,
      onTrial: firmware.onTrial,
      rolledBack: firmware.rolledBack,
    );
  }
}

final deviceFirmwareProvider =
    NotifierProvider<DeviceFirmwareNotifier, DeviceFirmware?>(
      DeviceFirmwareNotifier.new,
    );

/// Follows a device that was moved to another car: once its new firmware is
/// confirmed, the paired vehicle becomes one of that platform. Also when the
/// app wasn't there to see the update end, or another phone did it.
final devicePlatformSyncProvider = Provider<void>((ref) {
  ref.listen(deviceFirmwareProvider, fireImmediately: true, (_, firmware) {
    if (firmware == null || firmware.onTrial || firmware.platformId == 0) {
      return;
    }
    if (ref.read(selectedVehicleProvider)?.platformId == firmware.platformId) {
      return;
    }
    for (final vehicle in ref.read(availableVehiclesProvider)) {
      if (vehicle.platformId == firmware.platformId) {
        unawaited(
          ref
              .read(pairedVehiclesProvider.notifier)
              .changePlatform(vehicle.platformName),
        );
      }
    }
  });
});

/// Holds the value loaded from SharedPreferences before [runApp].
final initialDeveloperOptionsProvider = Provider<bool>((_) => false);

class DeveloperOptionsNotifier extends Notifier<bool> {
  @override
  bool build() => ref.read(initialDeveloperOptionsProvider);

  Future<void> set(bool shown) async {
    state = shown;
    await saveDeveloperOptions(shown);
  }
}

/// Whether the settings show what is only useful to developers: installing an
/// older firmware.
final developerOptionsProvider =
    NotifierProvider<DeveloperOptionsNotifier, bool>(
      DeveloperOptionsNotifier.new,
    );
