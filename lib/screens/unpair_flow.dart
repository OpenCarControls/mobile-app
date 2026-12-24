import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

// Transport constants are identical in every vehicle's constants.g.dart.
import 'package:open_car_app/cars/virtual_car/constants.g.dart'
    show kBleFirstSetupPairingWindowSeconds;
import 'package:open_car_app/platform/bluetooth_bond.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/screens/help_screen.dart';
import 'package:open_car_app/widgets/settings_rows.dart';

const _bondStays =
    "The device keeps this phone's pairing until a validated phone removes "
    'it, or its paired phones are reset (see Help).';

/// Unpairs the vehicle with [id], called [name], once the user confirms. While
/// it is connected over Bluetooth, the device forgets this phone first;
/// otherwise the user is told that it doesn't. [onUnpairing] runs right before
/// the vehicle goes, to leave screens that need it. See "Unpairing" in
/// `docs/ui-screens.md`.
Future<void> unpairVehicle(
  BuildContext context,
  WidgetRef ref, {
  required String id,
  required String name,
  VoidCallback? onUnpairing,
}) async {
  // The widget that started this may be gone by the end.
  final container = ProviderScope.containerOf(context, listen: false);
  final navigator = Navigator.of(context, rootNavigator: true);
  final paired = container.read(pairedVehiclesProvider);
  final vehicle = paired.vehicles.where((v) => v.id == id).firstOrNull;
  if (vehicle == null) return;

  bool isConnected() =>
      container.read(pairedVehiclesProvider).currentId == id &&
      container.read(transportTypeProvider).carriesSystemCommands;

  final connected = isConnected();
  final confirmed = await confirmSettingsAction(
    context,
    title: 'Unpair $name?',
    message: [
      if (connected)
        '$name will be removed from this app, and this phone from the device. '
            'To use it again, put the device in pairing mode and pair again.'
      else ...[
        '$name will be removed from this app.',
        "It isn't connected over Bluetooth. $_bondStays Until then, this phone "
            'can pair with it again without pairing mode.',
      ],
      if (paired.vehicles.length > 1) 'Your other vehicles are not affected.',
    ].join('\n\n'),
    action: 'Unpair',
    danger: true,
  );
  if (!confirmed || !navigator.mounted) return;

  var removed = false;
  var wasLastPhone = false;
  if (connected) {
    final result = await _removeFromDevice(
      navigator,
      container.read(phoneValidationActionsProvider),
      isConnected: isConnected,
    );
    if (!navigator.mounted) return;
    removed = result.failure == null;
    wasLastPhone = result.wasLastPhone;
    if (result.failure case final failure?) {
      final anyway = await confirmSettingsAction(
        navigator.context,
        title: 'Unpair in this app only?',
        message: '$failure $_bondStays',
        action: 'Unpair anyway',
        danger: true,
      );
      if (!anyway || !navigator.mounted) return;
    }
  }

  onUnpairing?.call();
  await container.read(pairedVehiclesProvider.notifier).unpair(id);
  if (!removed) return;

  final forgotten =
      !vehicle.usesBle ||
      await container.read(bluetoothBondProvider).forget(vehicle.bleRemoteId);
  if (!navigator.mounted || (forgotten && !wasLastPhone)) return;
  await showDialog<void>(
    context: navigator.context,
    builder: (context) => AlertDialog(
      title: Text('$name is unpaired'),
      content: Text(
        [
          if (wasLastPhone)
            'No phone is paired with the device any more. To pair one again, '
                'hold its pairing button or, if it has none, unplug it and '
                "plug it back in: it's then in pairing mode for "
                '${HelpScreen.duration(kBleFirstSetupPairingWindowSeconds)}.',
          if (!forgotten)
            'Before you pair this phone with it again, forget the OpenCar '
                "device in Android's Bluetooth settings.",
        ].join('\n\n'),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('OK'),
        ),
      ],
    ),
  );
}

/// Has the device remove this phone, behind a progress dialog. `failure` says
/// why it didn't, or that it isn't known; `wasLastPhone` is whether no other
/// phone was paired with it.
Future<({String? failure, bool wasLastPhone})> _removeFromDevice(
  NavigatorState navigator,
  PhoneValidationActions actions, {
  required bool Function() isConnected,
}) async {
  final progress = DialogRoute<void>(
    context: navigator.context,
    barrierDismissible: false,
    builder: (_) => const PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(
          spacing: 20,
          children: [
            CircularProgressIndicator(),
            Expanded(child: Text('Removing this phone from the device…')),
          ],
        ),
      ),
    ),
  );
  unawaited(navigator.push(progress));
  try {
    var wasLastPhone = false;
    try {
      final phones = await actions.listPairedPhones().timeout(
        const Duration(seconds: 3),
      );
      wasLastPhone = phones.length == 1 && phones.single.isThisPhone;
    } on Exception {
      // Only decides what the user is told afterwards.
    }
    if (!isConnected()) {
      return (
        failure: 'The Bluetooth connection was lost.',
        wasLastPhone: false,
      );
    }
    await actions.removeThisPhone();
    return (failure: null, wasLastPhone: wasLastPhone);
  } on CommandRejectedException catch (e) {
    return (
      failure: "The device didn't remove this phone: ${e.message}.",
      wasLastPhone: false,
    );
  } on Exception {
    // The link can also end before the answer to a removal that worked.
    return (
      failure: "The device didn't confirm that it removed this phone.",
      wasLastPhone: false,
    );
  } finally {
    if (progress.isActive) navigator.removeRoute(progress);
  }
}
