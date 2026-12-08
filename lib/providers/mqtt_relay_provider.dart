import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/config/mqtt_broker_config.g.dart';
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/transport/mqtt_certificate_probe.dart';
import 'package:open_car_app/transport/mqtt_transport.dart';

/// Where each vehicle's broker settings are kept.
final mqttBrokerStoreProvider = Provider<MqttBrokerStore>(
  (ref) => MqttBrokerStore(ref.watch(secretStoreProvider)),
);

/// The broker in `config.toml`, used in debug builds by a vehicle that has
/// none set, so a developer doesn't have to type it on each install. Null in
/// release builds and when `config.toml` keeps the example's placeholder.
MqttBrokerSettings? debugMqttBrokerSettings() {
  if (!kDebugMode || kMqttBrokerHost.endsWith('.example.com')) return null;
  final tls = kMqttCaCertPem.isNotEmpty;
  return MqttBrokerSettings(
    url: '${tls ? 'mqtts' : 'mqtt'}://$kMqttBrokerHost:$kMqttBrokerPort',
    username: kMqttUsername,
    password: kMqttPassword,
    caPem: kMqttCaCertPem,
    clientCertPem: kMqttClientCertPem,
    clientKeyPem: kMqttClientKeyPem,
  );
}

/// The broker settings the user set for the current vehicle, or null.
class MqttBrokerSettingsNotifier extends AsyncNotifier<MqttBrokerSettings?> {
  @override
  Future<MqttBrokerSettings?> build() async {
    final key = ref.watch(
      pairedVehicleProvider.select((vehicle) => vehicle?.storageKey),
    );
    if (key == null) return null;
    return ref.watch(mqttBrokerStoreProvider).load(key);
  }

  /// Saves [settings] for the current vehicle; null removes them.
  Future<void> save(MqttBrokerSettings? settings) async {
    final key = ref.read(pairedVehicleProvider)?.storageKey;
    if (key == null) return;
    final store = ref.read(mqttBrokerStoreProvider);
    if (settings == null) {
      await store.delete(key);
    } else {
      await store.save(key, settings);
    }
    state = AsyncData(settings);
  }
}

final mqttBrokerSettingsProvider =
    AsyncNotifierProvider<MqttBrokerSettingsNotifier, MqttBrokerSettings?>(
      MqttBrokerSettingsNotifier.new,
      retry: (_, _) => null,
    );

/// The broker the relay uses for the current vehicle: the user's, else in
/// debug builds the one in `config.toml`. Null while loading and when there is
/// none.
final effectiveMqttBrokerSettingsProvider = Provider<MqttBrokerSettings?>((
  ref,
) {
  final stored = ref.watch(mqttBrokerSettingsProvider);
  if (stored.isLoading && !stored.hasValue) return null;
  return stored.value ?? debugMqttBrokerSettings();
});

/// What the relay is doing, while it is the current link; null otherwise.
final mqttRelayStatusProvider = Provider<MqttRelayStatus?>((ref) {
  final transport = ref.watch(carTransportProvider);
  if (transport is! MqttCarTransport) return null;
  final status = transport.status;
  void changed() => ref.invalidateSelf();
  status.addListener(changed);
  ref.onDispose(() => status.removeListener(changed));
  return status.value;
});

/// This phone's client key ID, which names its relay topics.
final clientKeyIdProvider = FutureProvider<String>((ref) async {
  final key = await ref.watch(clientKeyStoreProvider).load();
  return deviceKeyIdOf(key.publicKey);
}, retry: (_, _) => null);

/// Checks a broker's certificate before the settings are saved. Faked in
/// tests.
final mqttCertificateProbeProvider = Provider<MqttCertificateProbe>(
  (_) => probeBrokerCertificate,
);
