import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A device Android is bonded with, and the services it remembers of it.
class BondedDevice {
  const BondedDevice({
    required this.address,
    this.name = '',
    this.serviceUuids = const [],
  });

  final String address;
  final String name;

  /// Lowercase. Android may not have kept them, so an empty list says nothing.
  final List<String> serviceUuids;
}

/// This phone's side of a Bluetooth bond. Android keeps it when the device
/// removes its own, and then can't pair with that device again until it is
/// forgotten. Android only: `MainActivity` answers the channel.
class BluetoothBond {
  const BluetoothBond();

  static const _channel = MethodChannel('opencar/bluetooth');

  /// Makes Android forget the device at [address], like Forget in its
  /// Bluetooth settings. Returns whether it is forgotten: Android has no public
  /// way to do this, so it may refuse, and the user has to do it.
  Future<bool> forget(String address) async {
    try {
      final forgotten = await _channel
          .invokeMethod<bool>('forgetDevice', {'address': address})
          .timeout(const Duration(seconds: 3));
      return forgotten ?? false;
    } on Exception catch (e) {
      dev.log('Forgetting $address failed: $e', name: 'BluetoothBond');
      return false;
    }
  }

  /// The Bluetooth LE devices this phone is bonded with, whether or not they
  /// are in reach. Needs the Bluetooth connect permission. Empty when Android
  /// can't tell, e.g. with Bluetooth off.
  Future<List<BondedDevice>> bondedDevices() async {
    try {
      final devices = await _channel
          .invokeListMethod<Map<Object?, Object?>>('bondedDevices')
          .timeout(const Duration(seconds: 3));
      return [
        for (final device in devices ?? const <Map<Object?, Object?>>[])
          BondedDevice(
            address: device['address']! as String,
            name: device['name'] as String? ?? '',
            serviceUuids: [
              for (final uuid in device['uuids'] as List<Object?>? ?? const [])
                (uuid! as String).toLowerCase(),
            ],
          ),
      ];
    } on Exception catch (e) {
      dev.log('Listing bonded devices failed: $e', name: 'BluetoothBond');
      return const [];
    }
  }
}

/// What unpairing and the pairing wizard use; tests override it.
final bluetoothBondProvider = Provider<BluetoothBond>(
  (_) => const BluetoothBond(),
);
