import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
}

/// What unpairing uses; tests override it.
final bluetoothBondProvider = Provider<BluetoothBond>(
  (_) => const BluetoothBond(),
);
