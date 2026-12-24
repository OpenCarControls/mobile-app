import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/background/state_check.dart';
import 'package:open_car_app/config/notification_settings.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';

/// Whether this platform has the background check: Android only.
final notificationsSupportedProvider = Provider<bool>(
  (_) => !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
);

/// Asks for the notification permission. Faked in tests.
final notificationPermissionProvider = Provider<Future<bool> Function()>(
  (_) => VehicleAlerts().requestPermission,
);

/// Schedules or cancels the background check. Faked in tests.
final stateCheckSchedulerProvider =
    Provider<Future<void> Function({required bool any})>(
      (_) => scheduleStateCheck,
    );

/// The vehicles (by storage key) with notifications on. Loaded at startup.
final initialNotifyingVehiclesProvider = Provider<Set<String>>((_) => {});

/// Turns notifications on and off per vehicle, and keeps the background
/// check scheduled while any vehicle has them on.
class NotificationSettingsNotifier extends Notifier<Set<String>> {
  @override
  Set<String> build() => ref.read(initialNotifyingVehiclesProvider);

  /// Whether the current vehicle notifies.
  bool get current {
    final key = ref.read(pairedVehicleProvider)?.storageKey;
    return key != null && state.contains(key);
  }

  /// Turns notifications on or off for the current vehicle. Turning them on
  /// asks for the permission first; returns false when it is refused.
  Future<bool> setCurrent(bool on) async {
    final key = ref.read(pairedVehicleProvider)?.storageKey;
    if (key == null) return false;
    // The user knows about them now: no need to offer them later.
    await markNotificationsOffered(key);
    if (on && !await ref.read(notificationPermissionProvider)()) return false;
    final next = {...state};
    on ? next.add(key) : next.remove(key);
    state = next;
    await saveNotifyingVehicles(next);
    await ref.read(stateCheckSchedulerProvider)(any: next.isNotEmpty);
    return true;
  }

  /// Remembers that notifications were offered for the current vehicle.
  /// Returns whether that is the first time.
  Future<bool> markOffered() async {
    final key = ref.read(pairedVehicleProvider)?.storageKey;
    return key != null && await markNotificationsOffered(key);
  }

  /// Forgets an unpaired vehicle.
  Future<void> forget(String vehicleKey) async {
    if (state.contains(vehicleKey)) {
      state = {...state}..remove(vehicleKey);
      await ref.read(stateCheckSchedulerProvider)(any: state.isNotEmpty);
    }
    await NotifiedState.forget(vehicleKey);
  }
}

final notificationSettingsProvider =
    NotifierProvider<NotificationSettingsNotifier, Set<String>>(
      NotificationSettingsNotifier.new,
    );
