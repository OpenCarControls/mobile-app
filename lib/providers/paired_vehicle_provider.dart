import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/connection_activity_provider.dart';
import 'package:open_car_app/providers/dashboard_layout_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/notification_settings_provider.dart';
import 'package:open_car_app/providers/sealed_state_provider.dart';
import 'package:open_car_app/providers/vehicle_summary_provider.dart';
import 'package:open_car_app/secure/device_identity.dart';

/// How a device identity compares with the one pinned for the vehicle.
enum DeviceIdentityCheck {
  /// No identity was pinned: this one now is.
  pinned,

  /// The same key as the pinned one.
  matches,

  /// Another key than the pinned one, which stays: the device was erased or
  /// replaced, or it isn't the same device.
  mismatch,

  /// No vehicle is paired.
  noVehicle,
}

/// Holds the value loaded from SharedPreferences before [runApp].
/// Overridden in [ProviderScope] at app startup — never reads storage itself.
final initialPairedVehiclesProvider = Provider<PairedVehicles>(
  (_) => const PairedVehicles(),
);

class PairedVehiclesNotifier extends Notifier<PairedVehicles> {
  /// Writes run one at a time, so an older list can't replace a newer one.
  Future<void> _lastWrite = Future.value();

  @override
  PairedVehicles build() => ref.read(initialPairedVehiclesProvider);

  Future<void> _commit(PairedVehicles next) {
    state = next;
    return _lastWrite = _lastWrite.then(
      (_) => next.save(),
      onError: (_) => next.save(),
    );
  }

  /// Adds [config] and makes it current. Pairing a device again replaces its
  /// entry, keeping its id, name and LAN address and so what is stored for it.
  /// Its broker settings are sent to the device again, which may have lost
  /// them with the bond.
  Future<void> pair(PairedVehicleConfig config) async {
    PairedVehicleConfig? existing;
    for (final vehicle in state.vehicles) {
      if (vehicle.id == config.id || vehicle.isSameDevice(config)) {
        existing = vehicle;
        break;
      }
    }
    final paired = existing == null
        ? config
        : config.copyWith(
            id: existing.id,
            name: existing.name,
            clearName: existing.name == null,
            lanAddress: existing.lanAddress,
            manualLanAddress: existing.manualLanAddress,
          );
    // Before the list changes: that can bring up the link that sends them.
    if (existing != null) await _resendBroker(existing.id);
    await _commit(
      PairedVehicles(
        vehicles: existing == null
            ? [...state.vehicles, paired]
            : [
                for (final vehicle in state.vehicles)
                  vehicle.id == existing.id ? paired : vehicle,
              ],
        currentId: paired.id,
      ),
    );
  }

  /// Has the broker settings saved for the vehicle with [id], if any, sent to
  /// its device once this phone is validated. Best effort: a failure must not
  /// stop the pairing, and the broker screen offers to send them too.
  Future<void> _resendBroker(String id) async {
    try {
      final store = ref.read(mqttBrokerStoreProvider);
      if (await store.load(id) != null) await store.setDevicePending(id, true);
    } catch (e) {
      dev.log('Broker settings not marked to resend: $e', name: 'Pairing');
    }
  }

  /// Makes the vehicle with [id] current. Its providers rebuild for it, ending
  /// the previous vehicle's links first.
  Future<void> switchTo(String id) async {
    if (id == state.current?.id || !state.vehicles.any((v) => v.id == id)) {
      return;
    }
    await _commit(PairedVehicles(vehicles: state.vehicles, currentId: id));
  }

  /// Names the vehicle with [id]. A blank [name] goes back to the platform's.
  Future<void> rename(String id, String name) {
    final trimmed = name.trim();
    return _update(
      id,
      (vehicle) => vehicle.copyWith(
        name: trimmed.isEmpty ? null : trimmed,
        clearName: trimmed.isEmpty,
      ),
    );
  }

  /// Remembers the current vehicle's last known LAN address (`ip:port`). The
  /// device repeats it, so this does nothing unless it changed.
  Future<void> setLanAddress(String address) async {
    final current = state.current;
    if (current == null || current.lanAddress == address) return;
    await _update(
      current.id,
      (vehicle) => vehicle.copyWith(lanAddress: address),
    );
  }

  /// Sets the LAN address the user entered for the current vehicle, or clears
  /// it with null.
  Future<void> setManualLanAddress(String? address) async {
    final current = state.current;
    if (current == null) return;
    await _update(
      current.id,
      (vehicle) => address == null
          ? vehicle.copyWith(clearManualLanAddress: true)
          : vehicle.copyWith(manualLanAddress: address),
    );
  }

  /// Pins [identity] for the current vehicle if it has none, and says how it
  /// compares with the pinned one. Never replaces a pinned identity: that is
  /// [replaceDeviceIdentity], once the user agrees.
  Future<DeviceIdentityCheck> checkDeviceIdentity(
    PinnedDeviceIdentity identity,
  ) async {
    final current = state.current;
    if (current == null) return DeviceIdentityCheck.noVehicle;
    final pinned = current.devicePublicKey;
    if (pinned == null) {
      await _update(
        current.id,
        (vehicle) => vehicle.copyWith(
          devicePublicKey: identity.publicKey,
          deviceKeyId: identity.keyId,
        ),
      );
      return DeviceIdentityCheck.pinned;
    }
    return sameBytes(pinned, identity.publicKey)
        ? DeviceIdentityCheck.matches
        : DeviceIdentityCheck.mismatch;
  }

  /// Pins [identity] for the current vehicle in place of the one it had (the
  /// device was erased or replaced, and the user trusts it). The client key is
  /// enrolled again.
  Future<void> replaceDeviceIdentity(PinnedDeviceIdentity identity) async {
    final current = state.current;
    if (current == null) return;
    await _update(
      current.id,
      (vehicle) => vehicle.copyWith(
        devicePublicKey: identity.publicKey,
        deviceKeyId: identity.keyId,
        clearEnrolledClientKey: true,
      ),
    );
  }

  /// Remembers that the current vehicle's device accepted [clientKey].
  Future<void> setEnrolledClientKey(List<int> clientKey) async {
    final current = state.current;
    if (current == null || sameBytes(current.enrolledClientKey, clientKey)) {
      return;
    }
    await _update(
      current.id,
      (vehicle) => vehicle.copyWith(enrolledClientKey: clientKey),
    );
  }

  /// The current vehicle's device now runs [vehicleId]'s firmware: it was moved
  /// to another car. The pairing stays; what was stored about the old car goes,
  /// its name included.
  Future<void> changePlatform(String vehicleId) async {
    final current = state.current;
    if (current == null || current.vehicleId == vehicleId) return;
    await _forgetVehicleData(current.id);
    await _update(
      current.id,
      (vehicle) => vehicle.copyWith(vehicleId: vehicleId, clearName: true),
    );
  }

  /// Everything stored about the car with [id], but not how to reach it.
  Future<void> _forgetVehicleData(String id) => Future.wait([
    ref.read(connectionActivityLogsProvider.notifier).forget(id),
    ref.read(savedLayoutsProvider.notifier).forget(id),
    ref.read(unsupportedCommandsProvider.notifier).forget(id),
    ref.read(vehicleSummariesProvider.notifier).forget(id),
    ref.read(notificationSettingsProvider.notifier).forget(id),
  ]);

  Future<void> _update(
    String id,
    PairedVehicleConfig Function(PairedVehicleConfig) change,
  ) => _commit(
    PairedVehicles(
      vehicles: [
        for (final vehicle in state.vehicles)
          vehicle.id == id ? change(vehicle) : vehicle,
      ],
      currentId: state.currentId,
    ),
  );

  /// Removes the vehicle with [id], or the current one, and everything stored
  /// for it. Unpairing the current vehicle makes the first remaining one
  /// current; with none left, the router shows the wizard.
  Future<void> unpair([String? id]) async {
    final target = id ?? state.current?.id;
    if (target == null || !state.vehicles.any((v) => v.id == target)) return;
    final remaining = [
      for (final vehicle in state.vehicles)
        if (vehicle.id != target) vehicle,
    ];
    await _commit(
      PairedVehicles(
        vehicles: remaining,
        currentId: state.current?.id == target
            ? remaining.firstOrNull?.id
            : state.currentId,
      ),
    );
    // Not waited for: secure storage answers through a platform channel, which
    // may never answer (in tests), and a failure must not stop the unpairing.
    unawaited(
      ref
          .read(mqttBrokerStoreProvider)
          .forget(target)
          .catchError((Object _) {}),
    );
    unawaited(
      ref.read(stateKeyStoreProvider).delete(target).catchError((Object _) {}),
    );
    await _forgetVehicleData(target);
  }
}

final pairedVehiclesProvider =
    NotifierProvider<PairedVehiclesNotifier, PairedVehicles>(
      PairedVehiclesNotifier.new,
    );

/// The current vehicle; null when none is paired. Change it through
/// [pairedVehiclesProvider].
final pairedVehicleProvider = Provider<PairedVehicleConfig?>(
  (ref) => ref.watch(pairedVehiclesProvider).current,
);

/// Whether the first-run wizard still has steps to show after pairing. While
/// it does, the router keeps showing the wizard, although a vehicle is paired.
///
/// Held in memory only: an app closed during those steps opens on the
/// dashboard, whose banners and settings offer the same set-up.
class WizardSetupPendingNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void begin() => state = true;

  void finish() => state = false;
}

final wizardSetupPendingProvider =
    NotifierProvider<WizardSetupPendingNotifier, bool>(
      WizardSetupPendingNotifier.new,
    );
