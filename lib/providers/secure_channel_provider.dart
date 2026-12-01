import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/flutter_secret_store.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// Where the app keeps its secrets. Overridden in tests with a fake store.
final secretStoreProvider = Provider<SecretStore>(
  (_) => const FlutterSecretStore(),
);

/// The app's client key for the secure channel, made on first use.
final clientKeyStoreProvider = Provider<ClientKeyStore>(
  (ref) => ClientKeyStore(ref.watch(secretStoreProvider)),
);

/// The label this phone enrolls its key with, shown in the device's phone
/// list: the phone's maker and model, at most `max_client_label_bytes`.
final clientKeyLabelProvider = FutureProvider<String>((_) async {
  var label = 'Phone';
  try {
    if (Platform.isAndroid) {
      final info = await DeviceInfoPlugin().androidInfo;
      label = '${info.manufacturer} ${info.model}'.trim();
    }
  } catch (_) {
    // Keep the generic label.
  }
  return truncateUtf8(label, kMaxClientLabelBytes);
});

/// Longest client key label, in UTF-8 bytes
/// (`secure_channel.max_client_label_bytes`).
const kMaxClientLabelBytes = 32;

/// [text] cut to at most [maxBytes] UTF-8 bytes, on a character boundary.
String truncateUtf8(String text, int maxBytes) {
  final out = StringBuffer();
  var bytes = 0;
  for (final rune in text.runes) {
    final char = String.fromCharCode(rune);
    final size = utf8Length(char);
    if (bytes + size > maxBytes) break;
    out.write(char);
    bytes += size;
  }
  return out.toString();
}

/// The UTF-8 length of [text], in bytes.
int utf8Length(String text) => const Utf8Encoder().convert(text).length;

/// Where the app's client key stands with the current vehicle's device.
enum ClientKeyEnrollment {
  /// Nothing to do yet: not on a Bluetooth connection, or the phone isn't
  /// validated in the car.
  idle,

  /// Checking or enrolling the key.
  enrolling,

  /// The device has this phone's key, and the app has pinned its identity:
  /// remote access is set up.
  enrolled,

  /// Enrolling failed. Tried again on the next connection.
  failed,

  /// The device reported another identity than the one pinned for this
  /// vehicle ([deviceIdentityMismatchProvider]). Nothing is enrolled until the
  /// user decides.
  identityMismatch,
}

/// Enrolls the app's client key with the current vehicle's device, over
/// Bluetooth, once the phone is validated in the car: when the device doesn't
/// list this phone with a key, when the app has no device identity pinned for
/// the vehicle, or when the device last accepted another client key. Also pins
/// the device identity the device reports (`SystemState.device_identity`, or
/// the answer to the enrollment), and flags one that differs from the pinned
/// one instead of replacing it. Runs again on every connection.
///
/// Listened to from the start by `AppEntryRouter`, so it needs no UI step.
class ClientKeyEnrollmentNotifier extends Notifier<ClientKeyEnrollment> {
  /// Bumped on every rebuild, so a check that outlived its connection drops
  /// its result.
  int _generation = 0;
  bool _attempted = false;

  @override
  ClientKeyEnrollment build() {
    final generation = ++_generation;
    _attempted = false;
    ref.watch(pairedVehicleProvider.select((v) => v?.id));
    final transport = ref.watch(carTransportProvider);
    if (!_carriesIdentity(transport.transportType)) {
      return ClientKeyEnrollment.idle;
    }
    final platformId = ref.read(selectedVehicleProvider)?.platformId;
    final subscription = transport.messages.listen((msg) {
      if (platformId != null &&
          msg.platformId != 0 &&
          msg.platformId != platformId) {
        return;
      }
      if (!msg.hasStateUpdate() || !msg.stateUpdate.hasSystemState()) return;
      final system = msg.stateUpdate.systemState;
      if (system.hasDeviceIdentity()) {
        unawaited(_checkIdentity(system.deviceIdentity, generation));
      }
    });
    ref.onDispose(subscription.cancel);
    ref.listen(phoneAccessStateProvider.select((a) => a?.trust), (_, trust) {
      if (trust == PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED) {
        unawaited(_ensureEnrolled(generation));
      }
    }, fireImmediately: true);
    return ClientKeyEnrollment.idle;
  }

  /// The identity is only trusted from the bonded Bluetooth link (and the
  /// debug HTTP transport, which imitates it).
  static bool _carriesIdentity(TransportType type) =>
      type == TransportType.ble || type == TransportType.http;

  void _set(int generation, ClientKeyEnrollment value) {
    if (generation == _generation) state = value;
  }

  /// Pins [reported] if no identity is pinned, and flags a different one.
  /// Returns false when it doesn't match the pinned identity.
  Future<bool> _checkIdentity(DeviceIdentity reported, int generation) async {
    final identity = await PinnedDeviceIdentity.fromReport(reported);
    if (identity == null || generation != _generation) return false;
    final check = await ref
        .read(pairedVehiclesProvider.notifier)
        .checkDeviceIdentity(identity);
    if (generation != _generation) return false;
    if (check == DeviceIdentityCheck.mismatch) {
      ref.read(deviceIdentityMismatchProvider.notifier).report(identity);
      _set(generation, ClientKeyEnrollment.identityMismatch);
      return false;
    }
    return true;
  }

  Future<void> _ensureEnrolled(int generation) async {
    if (_attempted || generation != _generation) return;
    _attempted = true;
    _set(generation, ClientKeyEnrollment.enrolling);
    try {
      final key = await ref.read(clientKeyStoreProvider).load();
      final phones = await ref
          .read(phoneValidationActionsProvider)
          .listPairedPhones();
      if (generation != _generation) return;
      final me = phones.where((p) => p.isThisPhone).firstOrNull;
      final vehicle = ref.read(pairedVehicleProvider);
      final upToDate =
          (me?.remoteKeyEnrolled ?? false) &&
          vehicle?.devicePublicKey != null &&
          sameBytes(vehicle?.enrolledClientKey, key.publicKey);
      if (upToDate) {
        _set(generation, ClientKeyEnrollment.enrolled);
        return;
      }
      final label = await ref.read(clientKeyLabelProvider.future);
      final response = await ref
          .read(vehicleStateProvider.notifier)
          .sendSystemCommand(
            SystemCommand(
              enrollClientKey: EnrollClientKeyCommand(
                publicKey: key.publicKey,
                kind: ClientKind.CLIENT_KIND_PHONE,
                label: label,
              ),
            ),
          );
      if (generation != _generation) return;
      final result = response.systemResult;
      if (result.whichResult() != SystemCommandResult_Result.deviceIdentity) {
        throw const CarTransportException(
          'The device did not send its identity.',
        );
      }
      if (!await _checkIdentity(result.deviceIdentity, generation)) {
        if (state != ClientKeyEnrollment.identityMismatch) {
          _set(generation, ClientKeyEnrollment.failed);
        }
        return;
      }
      await ref
          .read(pairedVehiclesProvider.notifier)
          .setEnrolledClientKey(key.publicKey);
      _set(generation, ClientKeyEnrollment.enrolled);
    } catch (_) {
      _set(generation, ClientKeyEnrollment.failed);
    }
  }
}

final clientKeyEnrollmentProvider =
    NotifierProvider<ClientKeyEnrollmentNotifier, ClientKeyEnrollment>(
      ClientKeyEnrollmentNotifier.new,
    );

/// The identity the current vehicle's device reported when it differs from
/// the pinned one: it was erased or replaced, or isn't the same device. Null
/// otherwise. In memory only, cleared when the vehicle changes. The dashboard
/// shows a banner that lets the user trust it or unpair.
class DeviceIdentityMismatchNotifier extends Notifier<PinnedDeviceIdentity?> {
  @override
  PinnedDeviceIdentity? build() {
    ref.watch(pairedVehicleProvider.select((v) => v?.id));
    return null;
  }

  void report(PinnedDeviceIdentity identity) => state = identity;

  /// Pins the reported identity in place of the old one. The client key is
  /// enrolled again on the next check.
  Future<void> trust() async {
    final identity = state;
    if (identity == null) return;
    await ref
        .read(pairedVehiclesProvider.notifier)
        .replaceDeviceIdentity(identity);
    state = null;
    ref.invalidate(clientKeyEnrollmentProvider);
  }
}

final deviceIdentityMismatchProvider =
    NotifierProvider<DeviceIdentityMismatchNotifier, PinnedDeviceIdentity?>(
      DeviceIdentityMismatchNotifier.new,
    );
