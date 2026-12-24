import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_car_app/config/debug_server_config.g.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/providers/ble_connection_provider.dart';
import 'package:open_car_app/providers/lan_link_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/ble_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/transport/ble_transport.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/http_transport.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/transport/mqtt_transport.dart';

/// Returned by [carTransportProvider] when there is no link to build: during
/// the brief window between unpairing and provider disposal, so that dependent
/// providers don't crash, and out of Bluetooth and LAN reach when the relay
/// can't be used (no broker set, or remote access not set up over Bluetooth
/// yet).
class _NullCarTransport implements CarTransport {
  const _NullCarTransport();
  @override
  TransportType get transportType => TransportType.none;
  @override
  Stream<DeviceToApp> get messages => const Stream.empty();
  @override
  Future<void> send(AppToDevice message) async =>
      throw const CarTransportException('Not connected to the vehicle.');
  @override
  void dispose() {}
}

final carTransportProvider = Provider<CarTransport>((ref) {
  final vehicle = ref.watch(selectedVehicleProvider);
  if (vehicle == null) return const _NullCarTransport();
  // Only what the link depends on: a new link for each vehicle, but the links
  // must survive any other change to the pairing, like a rename or learning
  // the LAN address while connected. Rebuilding disposes the previous
  // vehicle's transport before this builds the next one.
  final (_, preference, httpHost, httpPort) = ref.watch(
    pairedVehicleProvider.select(
      (c) => (c?.id, c?.transportPreference, c?.httpHost, c?.httpPort),
    ),
  );

  if (kIsWeb) {
    dev.log('Using Stub transport for testing', name: 'TransportProvider');
    return vehicle.createStubTransport() ?? const _NullCarTransport();
  }

  // Debug-only: HTTP transport is used when the vehicle was paired via the
  // HTTP debug path. Host and port come from the persisted pairing config.
  if (kDebugMode &&
      preference == TransportPreference.http &&
      httpHost != null) {
    final transport = HttpCarTransport(
      host: httpHost,
      port: httpPort ?? kDebugServerPort,
      pollingIntervalMs: kDebugServerPollingIntervalMs,
    );
    dev.log(
      'Using HTTP transport ($httpHost:$httpPort)',
      name: 'TransportProvider',
    );
    ref.onDispose(transport.dispose);
    return transport;
  }

  // Only a ready link matters here: watching every Bluetooth state would
  // rebuild, and so reconnect the relay, each time a connect attempt starts
  // or fails while the car is out of reach.
  final ble = ref.watch(
    bleConnectionProvider.select((s) => s is BleReady ? s : null),
  );
  // Keeps the LAN link listened to while Bluetooth is up, so that it lets go
  // of its link as soon as Bluetooth is ready rather than on its next read.
  ref.listen(lanLinkProvider, (_, _) {});

  if (ble != null) {
    final transport = BleCarTransport(
      ble: ref.read(bleProvider),
      deviceId: ble.deviceId,
      serviceUuid: vehicle.bleServiceUuid,
      appToDeviceCharacteristicUuid: vehicle.bleAppToDeviceCharacteristicUuid,
      deviceToAppCharacteristicUuid: vehicle.bleDeviceToAppCharacteristicUuid,
      attMtu: ble.attMtu,
    );
    dev.log(
      'Using BLE transport (device: ${ble.deviceId})',
      name: 'TransportProvider',
    );
    ref.onDispose(transport.dispose);
    return transport;
  }

  // Then the LAN, when the phone and the device share a network. The link
  // belongs to [lanLinkProvider], which disposes it: not here.
  final lan = ref.watch(lanLinkProvider);
  if (lan != null) {
    dev.log('Using LAN transport (${lan.address})', name: 'TransportProvider');
    return lan;
  }

  // Else the MQTT relay, through the broker the user set. It runs the
  // secure channel, so it needs the pinned device identity and this phone's
  // key enrolled with the device (both over Bluetooth).
  final settings = ref.watch(effectiveMqttBrokerSettingsProvider);
  final (keyId, enrolled) = ref.watch(
    pairedVehicleProvider.select(
      (c) => (c?.deviceKeyId, c?.enrolledClientKey != null),
    ),
  );
  final publicKey = ref.read(pairedVehicleProvider)?.devicePublicKey;
  if (settings == null || settings.problem != null) {
    dev.log('No MQTT relay: no broker set', name: 'TransportProvider');
    return const _NullCarTransport();
  }
  if (keyId == null || publicKey == null || !enrolled) {
    dev.log(
      'No MQTT relay: remote access not set up over Bluetooth yet',
      name: 'TransportProvider',
    );
    return const _NullCarTransport();
  }
  final transport = MqttCarTransport(
    settings: settings,
    clientKey: ref.read(clientKeyStoreProvider).load(),
    device: PinnedDeviceIdentity(publicKey: publicKey, keyId: keyId),
    platformId: vehicle.platformId,
    sourceDeviceId: ref.read(bleSourceDeviceIdProvider),
  );
  dev.log('Using the MQTT relay', name: 'TransportProvider');
  ref.onDispose(transport.dispose);
  return transport;
});

final transportTypeProvider = Provider<TransportType>(
  (ref) => ref.watch(carTransportProvider).transportType,
);
