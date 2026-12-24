import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:open_car_app/firmware/firmware_release.dart';
import 'package:open_car_app/firmware/firmware_transfer.dart';
import 'package:open_car_app/generated/opencar/core/v1/firmware.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/ble_connection_provider.dart';
import 'package:open_car_app/providers/ble_provider.dart';
import 'package:open_car_app/providers/device_firmware_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// Reads and downloads the releases. Tests replace it.
final firmwareReleasesProvider = Provider<FirmwareReleases>((ref) {
  final client = http.Client();
  ref.onDispose(client.close);
  return FirmwareReleases(client);
});

/// The releases for a platform that fit the connected device, newest first.
final firmwareReleaseListProvider = FutureProvider.autoDispose
    .family<List<FirmwareRelease>, String>((ref, platformName) async {
      final profile = ref.watch(
        deviceFirmwareProvider.select((f) => f?.hardwareProfile),
      );
      if (profile == null || profile.isEmpty) return const [];
      return ref
          .read(firmwareReleasesProvider)
          .fetch(platformName: platformName, hardwareProfile: profile);
    }, retry: (_, _) => null);

/// The newest release for the current vehicle if it is newer than what the
/// device runs, null when there is none or it isn't known.
final availableFirmwareProvider = Provider.autoDispose<FirmwareRelease?>((ref) {
  final vehicle = ref.watch(selectedVehicleProvider);
  final firmware = ref.watch(deviceFirmwareProvider);
  if (vehicle == null || firmware == null || !firmware.updateSupported) {
    return null;
  }
  final newest = ref
      .watch(firmwareReleaseListProvider(vehicle.platformName))
      .value
      ?.firstOrNull;
  return newest != null && firmware.isOlderThan(newest.version) ? newest : null;
});

enum FirmwareUpdateStep {
  downloading,
  sending,

  /// The device checks the image and restarts into it.
  installing,

  /// The device runs it, but hasn't confirmed yet that it works.
  confirming,
  done,
  failed,
}

@immutable
class FirmwareUpdate {
  const FirmwareUpdate(
    this.release,
    this.step, {
    this.progress = 0,
    this.error,
  });

  final FirmwareRelease release;
  final FirmwareUpdateStep step;

  /// Of the step, from 0 to 1, for [FirmwareUpdateStep.downloading] and
  /// [FirmwareUpdateStep.sending].
  final double progress;

  /// For the user, when [step] is [FirmwareUpdateStep.failed].
  final String? error;

  bool get isRunning =>
      step != FirmwareUpdateStep.done && step != FirmwareUpdateStep.failed;

  /// Until the device installs it, giving up changes nothing.
  bool get canCancel =>
      step == FirmwareUpdateStep.downloading ||
      step == FirmwareUpdateStep.sending;
}

/// Installs a release on the device: downloads it, sends it, and waits until
/// the device says that it works. Outlives the screen that started it, and the
/// connection: the device restarts at the end.
class FirmwareUpdateNotifier extends Notifier<FirmwareUpdate?> {
  /// How long the device may be away before the transfer is given up.
  static const _reconnectTimeout = Duration(minutes: 2);

  /// How long the device may take from the end of the transfer to confirming
  /// the new firmware, or going back.
  static const _installTimeout = Duration(minutes: 4);

  FirmwareTransfer? _transfer;
  bool _cancelled = false;

  /// The paired vehicle being updated ([PairedVehicleConfig.id]). Everything
  /// below talks to the current one, which the user may switch meanwhile.
  String? _vehicleId;

  /// The last whole package, to try again without another download.
  (Uri, Uint8List)? _downloaded;

  @override
  FirmwareUpdate? build() => null;

  /// Installs [release]. [allowPlatformChange] is for a release for another
  /// platform, once the user agreed to move the device to another car.
  Future<void> install(
    FirmwareRelease release, {
    bool allowPlatformChange = false,
  }) async {
    if (state?.isRunning ?? false) return;
    _cancelled = false;
    _vehicleId = ref.read(pairedVehicleProvider)?.id;
    state = FirmwareUpdate(release, FirmwareUpdateStep.downloading);
    try {
      final bytes = await _download(release);
      _checkCancelled();
      final (package, manifest) = await readFirmwarePackage(bytes);
      if (manifest.platformName != release.platformName ||
          manifest.version != '${release.version}') {
        throw const FormatException(
          'The package is not the one the release announces.',
        );
      }
      _downloaded = (release.packageUrl, bytes);
      _checkCancelled();
      state = FirmwareUpdate(release, FirmwareUpdateStep.sending);
      await _waitForDevice();
      final transfer = _transfer = FirmwareTransfer(
        package: package,
        allowPlatformChange: allowPlatformChange,
        send: (command, timeout) async {
          _checkVehicle();
          return ref
              .read(vehicleStateProvider.notifier)
              .sendSystemCommand(command, timeout: timeout);
        },
        waitForDevice: _waitForDevice,
        onProgress: (progress) {
          final sent = progress >= 1;
          state = FirmwareUpdate(
            release,
            sent ? FirmwareUpdateStep.installing : FirmwareUpdateStep.sending,
            progress: progress,
          );
        },
      );
      // Subscribed before the device restarts, so its restart isn't missed.
      final result = _watchInstall(manifest);
      try {
        await transfer.run();
        result.start();
        await result.done;
      } finally {
        result.close();
      }
      _downloaded = null;
      state = FirmwareUpdate(release, FirmwareUpdateStep.done, progress: 1);
    } on FirmwareTransferCancelledException {
      state = null;
      // Before that the device has nothing of this update, and could be
      // receiving another phone's.
      if (_transfer != null) _giveUpOnDevice();
    } catch (e, stack) {
      dev.log('Update failed: $e', name: 'FirmwareUpdate', stackTrace: stack);
      state = FirmwareUpdate(
        release,
        FirmwareUpdateStep.failed,
        error: firmwareErrorText(e),
      );
    } finally {
      _transfer = null;
      await _setLinkPriority(ConnectionPriority.balanced);
    }
  }

  /// Gives the update up, as long as [FirmwareUpdate.canCancel].
  void cancel() {
    if (state?.canCancel != true) return;
    _cancelled = true;
    _transfer?.cancel();
  }

  /// Forgets a finished or failed update.
  void dismiss() {
    if (state?.isRunning ?? false) return;
    state = null;
  }

  void _checkCancelled() {
    if (_cancelled) throw const FirmwareTransferCancelledException();
  }

  void _checkVehicle() {
    if (ref.read(pairedVehicleProvider)?.id != _vehicleId) {
      throw const FirmwareVehicleSwitchedException();
    }
  }

  Future<Uint8List> _download(FirmwareRelease release) async {
    if (_downloaded case (
      final url,
      final bytes,
    ) when url == release.packageUrl) {
      return bytes;
    }
    return ref
        .read(firmwareReleasesProvider)
        .download(
          release,
          onProgress: (progress) {
            if (_cancelled) return;
            state = FirmwareUpdate(
              release,
              FirmwareUpdateStep.downloading,
              progress: progress,
            );
          },
        );
  }

  /// Frees the device's side. Best effort: it forgets the update by itself.
  void _giveUpOnDevice() {
    if (ref.read(pairedVehicleProvider)?.id != _vehicleId ||
        ref.read(deviceFirmwareProvider) == null) {
      return;
    }
    ref
        .read(vehicleStateProvider.notifier)
        .sendSystemCommand(
          SystemCommand(cancelFirmwareUpdate: CancelFirmwareUpdateCommand()),
        )
        .ignore();
  }

  /// Completes once the device has reported its firmware on the current
  /// connection, with the link set for a fast transfer.
  Future<void> _waitForDevice() async {
    final deadline = DateTime.now().add(_reconnectTimeout);
    _checkVehicle();
    while (ref.read(deviceFirmwareProvider) == null) {
      _checkCancelled();
      if (DateTime.now().isAfter(deadline)) {
        throw const FirmwareDeviceGoneException();
      }
      await Future<void>.delayed(const Duration(milliseconds: 250));
      _checkVehicle();
    }
    await _setLinkPriority(ConnectionPriority.highPerformance);
  }

  Future<void> _setLinkPriority(ConnectionPriority priority) async {
    final link = ref.read(bleConnectionProvider);
    if (link is! BleReady) return;
    try {
      await ref
          .read(bleProvider)
          .requestConnectionPriority(
            deviceId: link.deviceId,
            priority: priority,
          );
    } on Exception catch (e) {
      // Only the speed depends on it. iOS decides for itself.
      dev.log('Connection priority not changed: $e', name: 'FirmwareUpdate');
    }
  }

  _InstallWatch _watchInstall(FirmwareManifest manifest) => _InstallWatch(
    ref,
    manifest,
    vehicleId: _vehicleId,
    timeout: _installTimeout,
    onTrial: () {
      if (state case final update?) {
        state = FirmwareUpdate(
          update.release,
          FirmwareUpdateStep.confirming,
          progress: 1,
        );
      }
    },
  );
}

/// Follows the device from the end of the transfer until the new firmware is
/// confirmed. What it reports counts only from its restart on, which shows as
/// the connection ending: the same version can be installed again.
class _InstallWatch {
  _InstallWatch(
    Ref ref,
    this._manifest, {
    required String? vehicleId,
    required Duration timeout,
    required void Function() onTrial,
  }) : _vehicleId = vehicleId,
       _timeout = timeout,
       _onTrial = onTrial {
    _vehicle = ref.listen(pairedVehicleProvider.select((v) => v?.id), (_, _) {
      _checkVehicle();
    });
    _subscription = ref.listen(deviceFirmwareProvider, (_, firmware) {
      if (!_started || _result.isCompleted) return;
      if (firmware == null) {
        _restarted = true;
      } else if (_restarted) {
        _onReport(firmware);
      }
    });
  }

  final FirmwareManifest _manifest;
  final String? _vehicleId;
  final Duration _timeout;
  final void Function() _onTrial;
  late final ProviderSubscription<String?> _vehicle;
  late final ProviderSubscription<DeviceFirmware?> _subscription;
  final _result = Completer<void>();
  Timer? _timer;
  bool _started = false;
  bool _restarted = false;

  Future<void> get done => _result.future;

  void start() {
    _started = true;
    // The connection may already have ended.
    _restarted = _subscription.read() == null;
    _timer = Timer(_timeout, () {
      if (!_result.isCompleted) {
        _result.completeError(const FirmwareDeviceGoneException());
      }
    });
    _checkVehicle();
  }

  /// Another vehicle's device says nothing about this update.
  void _checkVehicle() {
    if (!_started || _result.isCompleted) return;
    if (_vehicle.read() != _vehicleId) {
      _result.completeError(const FirmwareVehicleSwitchedException());
    }
  }

  void _onReport(DeviceFirmware firmware) {
    final installed =
        firmware.version == _manifest.version &&
        firmware.platformId == _manifest.platformId &&
        !firmware.rolledBack;
    if (!installed) {
      _result.completeError(
        FirmwareNotInstalledException(rolledBack: firmware.rolledBack),
      );
    } else if (firmware.onTrial) {
      _onTrial();
    } else {
      _result.complete();
    }
  }

  void close() {
    _timer?.cancel();
    _vehicle.close();
    _subscription.close();
  }
}

/// The device didn't come back in time.
class FirmwareDeviceGoneException implements Exception {
  const FirmwareDeviceGoneException();
}

/// The user switched to another vehicle during the update.
class FirmwareVehicleSwitchedException implements Exception {
  const FirmwareVehicleSwitchedException();
}

/// The device restarted, but doesn't run the new firmware.
class FirmwareNotInstalledException implements Exception {
  const FirmwareNotInstalledException({required this.rolledBack});

  final bool rolledBack;
}

final firmwareUpdateProvider =
    NotifierProvider<FirmwareUpdateNotifier, FirmwareUpdate?>(
      FirmwareUpdateNotifier.new,
    );

/// Why an update failed, for the user.
String firmwareErrorText(Object error) {
  if (firmwareRefusalOf(error) case final reason?) {
    return switch (reason) {
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_CAR_NOT_PARKED =>
        'Put the car in park, then try again.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_BUSY =>
        'The device is already installing an update.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_ON_TRIAL =>
        'The device is still checking its last update. Try again in a '
            'minute.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_INVALID_SIGNATURE =>
        "The device doesn't trust this firmware: it isn't an official "
            'release.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_OTHER_HARDWARE =>
        'This firmware is for another device.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_OTHER_PLATFORM =>
        'This firmware is for another car.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_NOT_SUPPORTED =>
        "This device can't be updated over Bluetooth.",
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_TOO_LARGE =>
        "This firmware doesn't fit on the device.",
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_IMAGE_MISMATCH =>
        'The firmware arrived damaged. Try again.',
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_STORAGE_FAILED =>
        "The device couldn't store the firmware. Try again.",
      _ => 'The device refused the update.',
    };
  }
  return switch (error) {
    CommandRejectedException(needsValidation: true) =>
      'Only a phone validated in this car can update the device.',
    CommandRejectedException(:final message) => message,
    FirmwareNotInstalledException(rolledBack: true) =>
      "The new firmware didn't work, so the device went back to the one it "
          'had.',
    FirmwareNotInstalledException() =>
      'The device restarted without the new firmware. Try again.',
    FirmwareDeviceGoneException() =>
      "The device didn't come back. Stay near the car, and check that the "
          'device has power.',
    FirmwareVehicleSwitchedException() =>
      'You switched to another vehicle during the update. Switch back to '
          'check its device.',
    FirmwareTransferStalledException() =>
      'The connection to the device is too poor. Move closer and try again.',
    FirmwareDownloadException(:final message) ||
    CarTransportException(:final message) => message,
    FormatException(:final message) => message,
    _ => "The firmware couldn't be downloaded. Check your internet connection.",
  };
}
