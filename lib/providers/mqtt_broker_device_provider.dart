import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/config/mqtt_broker_device.dart';
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// The device's broker, as it reports it over Bluetooth
/// (`SystemState.mqtt_broker`): where its settings come from and whether it
/// reaches the broker. Null until it reports it on the current connection,
/// and on any other link (the LAN and the relay don't carry system state).
class DeviceMqttBrokerStateNotifier extends Notifier<MqttBrokerState?> {
  @override
  MqttBrokerState? build() {
    final transport = ref.watch(carTransportProvider);
    if (!transport.transportType.carriesSystemCommands) return null;
    final platformId = ref.read(selectedVehicleProvider)?.platformId;
    final subscription = transport.messages.listen((msg) {
      if (platformId != null &&
          msg.platformId != 0 &&
          msg.platformId != platformId) {
        return;
      }
      if (!msg.hasStateUpdate() || !msg.stateUpdate.hasSystemState()) return;
      final system = msg.stateUpdate.systemState;
      if (!system.hasMqttBroker()) return;
      // Fields are optional: merge into what this connection reported so far.
      state = MqttBrokerState()
        ..mergeFromMessage(state ?? MqttBrokerState())
        ..mergeFromMessage(system.mqttBroker);
    });
    ref.onDispose(subscription.cancel);
    return null;
  }
}

final deviceMqttBrokerStateProvider =
    NotifierProvider<DeviceMqttBrokerStateNotifier, MqttBrokerState?>(
      DeviceMqttBrokerStateNotifier.new,
    );

/// Where sending the broker settings to the device stands.
enum MqttBrokerDeviceSyncStatus {
  /// Nothing to send.
  idle,

  /// Saved on the phone, not on the device yet: sent on the next Bluetooth
  /// connection from a validated phone.
  pending,

  /// Sending.
  sending,

  /// The device took them.
  sent,

  /// The device refused them, or they can't be sent ([MqttBrokerDeviceSync]
  /// has the reason). Not tried again until they change.
  refused,
}

class MqttBrokerDeviceSync {
  const MqttBrokerDeviceSync(this.status, [this.message]);

  final MqttBrokerDeviceSyncStatus status;

  /// Why they were refused, or why they wait.
  final String? message;

  static const idle = MqttBrokerDeviceSync(MqttBrokerDeviceSyncStatus.idle);
}

/// Sends the broker settings saved on the phone to the car's device over
/// Bluetooth (`SetMqttBrokerCommand`, then with `mqtts://` its client
/// certificate), or clears them there when they were removed
/// (`ClearMqttBrokerCommand`). The device only takes them from a phone
/// validated in the car. When it can't be reached, they wait and go on the
/// next connection where this phone is validated.
///
/// Listened to from the start by `AppEntryRouter`, so it needs no UI step.
class MqttBrokerDeviceSyncNotifier extends Notifier<MqttBrokerDeviceSync> {
  /// Bumped on every rebuild, so a send that outlived its connection drops
  /// its result.
  int _generation = 0;
  bool _sending = false;

  @override
  MqttBrokerDeviceSync build() {
    final generation = ++_generation;
    _sending = false;
    final key = ref.watch(
      pairedVehicleProvider.select((vehicle) => vehicle?.storageKey),
    );
    ref.watch(carTransportProvider);
    if (key == null) return MqttBrokerDeviceSync.idle;
    ref.listen(phoneAccessStateProvider.select((a) => a?.trust), (_, trust) {
      if (trust == PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED) {
        unawaited(_sendIfPending(key, generation));
      }
    }, fireImmediately: true);
    unawaited(_loadPending(key, generation));
    return MqttBrokerDeviceSync.idle;
  }

  Future<void> _loadPending(String key, int generation) async {
    final pending = await _store.isDevicePending(key);
    if (generation != _generation || !pending) return;
    if (state.status == MqttBrokerDeviceSyncStatus.idle) {
      state = const MqttBrokerDeviceSync(MqttBrokerDeviceSyncStatus.pending);
    }
  }

  MqttBrokerStore get _store => ref.read(mqttBrokerStoreProvider);

  /// Whether the device can take system commands from this phone now.
  bool get _canSend =>
      ref.read(transportTypeProvider).carriesSystemCommands &&
      ref.read(phoneAccessStateProvider)?.trust ==
          PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;

  /// The phone's broker settings for the current vehicle changed (null:
  /// removed). Sends them to the device now if it can, and otherwise
  /// remembers to.
  Future<void> saved() async {
    final key = ref.read(pairedVehicleProvider)?.storageKey;
    if (key == null) return;
    await _store.setDevicePending(key, true);
    state = const MqttBrokerDeviceSync(MqttBrokerDeviceSyncStatus.pending);
    await _send(key, _generation);
  }

  /// Sends the settings again, for example when the device reports other
  /// ones.
  Future<void> resend() => saved();

  Future<void> _sendIfPending(String key, int generation) async {
    final pending = await _store.isDevicePending(key);
    if (pending) await _send(key, generation);
  }

  Future<void> _send(String key, int generation) async {
    if (_sending || generation != _generation || !_canSend) return;
    _sending = true;
    void set(MqttBrokerDeviceSync value) {
      if (generation == _generation) state = value;
    }

    set(const MqttBrokerDeviceSync(MqttBrokerDeviceSyncStatus.sending));
    try {
      final settings = await ref.read(mqttBrokerSettingsProvider.future);
      final vehicleState = ref.read(vehicleStateProvider.notifier);
      if (settings == null) {
        await vehicleState.sendSystemCommand(
          SystemCommand(clearMqttBroker: ClearMqttBrokerCommand()),
        );
      } else {
        final plan = mqttBrokerDeviceCommands(settings);
        final commands = plan.commands;
        if (commands == null) {
          await _store.setDevicePending(key, false);
          set(
            MqttBrokerDeviceSync(
              MqttBrokerDeviceSyncStatus.refused,
              plan.problem,
            ),
          );
          return;
        }
        await vehicleState.sendSystemCommand(
          SystemCommand(setMqttBroker: commands.broker),
        );
        if (commands.certificate case final certificate?) {
          await vehicleState.sendSystemCommand(
            SystemCommand(setMqttClientCertificate: certificate),
          );
        }
      }
      await _store.setDevicePending(key, false);
      set(const MqttBrokerDeviceSync(MqttBrokerDeviceSyncStatus.sent));
    } on CommandRejectedException catch (e) {
      if (e.needsValidation) {
        set(
          const MqttBrokerDeviceSync(
            MqttBrokerDeviceSyncStatus.pending,
            'Validate this phone in the car to send the broker to the device.',
          ),
        );
        return;
      }
      await _store.setDevicePending(key, false);
      final refusal = e.response.systemResult;
      set(
        MqttBrokerDeviceSync(
          MqttBrokerDeviceSyncStatus.refused,
          refusal.hasMqttBrokerRefusal()
              ? mqttBrokerRefusalText(refusal.mqttBrokerRefusal.reason)
              : e.message,
        ),
      );
    } catch (_) {
      // Lost the connection, or no answer: tried again on the next one.
      set(const MqttBrokerDeviceSync(MqttBrokerDeviceSyncStatus.pending));
    } finally {
      _sending = false;
    }
  }
}

final mqttBrokerDeviceSyncProvider =
    NotifierProvider<MqttBrokerDeviceSyncNotifier, MqttBrokerDeviceSync>(
      MqttBrokerDeviceSyncNotifier.new,
    );

/// Whether the device should be offered the phone's settings again: it
/// reports other settings than the ones saved on the phone, and nothing is
/// waiting to be sent.
final deviceMqttBrokerDiffersProvider = Provider<bool>((ref) {
  final device = ref.watch(deviceMqttBrokerStateProvider);
  final stored = ref.watch(mqttBrokerSettingsProvider);
  if (device == null || !device.hasSource() || !stored.hasValue) return false;
  return !deviceHasMqttBroker(device, stored.value);
});
