import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/transport/car_transport.dart';

class _MemoryStore implements SecretStore {
  final values = <String, String>{};
  int writes = 0;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

/// A device that answers the system commands the enrollment sends.
class _FakeDevice implements CarTransport {
  _FakeDevice({
    required this.identity,
    this.validated = true,
    this.enrolled = false,
  });

  DeviceIdentity identity;
  bool validated;
  bool enrolled;
  final enrollments = <EnrollClientKeyCommand>[];
  final _controller = StreamController<DeviceToApp>.broadcast();

  void emit(DeviceToApp msg) => _controller.add(msg);

  void reportTrust(PhoneTrustLevel trust) => emit(
    DeviceToApp(
      platformId: virtual_car.kPlatformId,
      stateUpdate: StateUpdate(
        systemState: SystemState(phoneAccess: PhoneAccessState(trust: trust)),
      ),
    ),
  );

  @override
  TransportType get transportType => TransportType.ble;

  @override
  Stream<DeviceToApp> get messages => _controller.stream;

  @override
  Future<void> send(AppToDevice message) async {
    if (!message.hasSystemCommand()) return;
    final command = message.systemCommand;
    final response = CommandResponse(messageId: message.messageId);
    if (command.hasListPairedPhones()) {
      response
        ..success = true
        ..statusCode = CommandStatusCode.COMMAND_STATUS_CODE_OK
        ..systemResult = SystemCommandResult(
          pairedPhones: PairedPhones(
            phones: [
              PairedPhone(
                deviceId: [9, 9],
                isRequester: true,
                trust: validated
                    ? PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED
                    : PhoneTrustLevel.PHONE_TRUST_LEVEL_BONDED,
                remoteKeyEnrolled: enrolled,
                remoteKeyLabel: enrolled ? 'Pixel' : '',
              ),
            ],
          ),
        );
    } else if (command.hasEnrollClientKey()) {
      enrollments.add(command.enrollClientKey);
      if (validated) {
        enrolled = true;
        response
          ..success = true
          ..statusCode = CommandStatusCode.COMMAND_STATUS_CODE_OK
          ..systemResult = SystemCommandResult(deviceIdentity: identity);
      } else {
        response.statusCode =
            CommandStatusCode.COMMAND_STATUS_CODE_REJECTED_NOT_VALIDATED;
      }
    } else {
      return;
    }
    scheduleMicrotask(() => emit(DeviceToApp(commandResponse: response)));
  }

  @override
  void dispose() => _controller.close();
}

class _Transport extends Notifier<_FakeDevice> {
  _Transport(this._initial);
  final _FakeDevice _initial;

  @override
  _FakeDevice build() => _initial;

  void use(_FakeDevice device) => state = device;
}

late NotifierProvider<_Transport, _FakeDevice> _transportProvider;

const _config = PairedVehicleConfig(
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: '00:11:22:33:44:55',
  transportPreference: TransportPreference.ble,
);

/// A well-formed identity for a device whose public key is all [fill].
Future<DeviceIdentity> _identity(int fill) async {
  final key = List.filled(32, fill);
  return DeviceIdentity(publicKey: key, keyId: await deviceKeyIdOf(key));
}

ProviderContainer _container(
  _FakeDevice device,
  _MemoryStore store, {
  PairedVehicleConfig config = _config,
}) {
  _transportProvider = NotifierProvider<_Transport, _FakeDevice>(
    () => _Transport(device),
  );
  final container = ProviderContainer(
    overrides: [
      bleSourceDeviceIdProvider.overrideWithValue(const [1, 2, 3]),
      initialPairedVehiclesProvider.overrideWithValue(
        PairedVehicles.of(config),
      ),
      carTransportProvider.overrideWith((ref) => ref.watch(_transportProvider)),
      secretStoreProvider.overrideWithValue(store),
      clientKeyLabelProvider.overrideWith((_) async => 'Test phone'),
    ],
  );
  addTearDown(container.dispose);
  addTearDown(device.dispose);
  container.listen(vehicleStateProvider, (_, _) {}, onError: (_, _) {});
  container.listen(phoneAccessStateProvider, (_, _) {});
  container.listen(clientKeyEnrollmentProvider, (_, _) {});
  return container;
}

/// Lets the async enrollment (key derivation, hashes, round trips) settle.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('ClientKeyStore', () {
    test('makes the key once and keeps it', () async {
      final store = _MemoryStore();
      final first = await ClientKeyStore(store).load();
      expect(first.publicKey, hasLength(32));
      expect(first.privateKey, hasLength(32));
      expect(store.writes, 1);

      final again = await ClientKeyStore(store).load();
      expect(again.publicKey, first.publicKey);
      expect(store.writes, 1);
    });

    test('replaces a stored key that cannot be read', () async {
      final store = _MemoryStore()
        ..values[ClientKeyStore.storageKey] = base64Encode([1, 2, 3]);
      final key = await ClientKeyStore(store).load();
      expect(key.publicKey, hasLength(32));
      expect(
        base64Decode(store.values[ClientKeyStore.storageKey]!),
        hasLength(32),
      );
    });
  });

  group('PinnedDeviceIdentity.fromReport', () {
    test('accepts a key whose key ID matches', () async {
      final identity = await PinnedDeviceIdentity.fromReport(
        await _identity(7),
      );
      expect(identity, isNotNull);
      expect(identity!.keyId, hasLength(2 * kSecureChannelKeyIdBytes));
    });

    test('refuses a wrong key ID or key length', () async {
      final good = await _identity(7);
      expect(
        await PinnedDeviceIdentity.fromReport(
          DeviceIdentity(publicKey: good.publicKey, keyId: '00' * 10),
        ),
        isNull,
      );
      expect(
        await PinnedDeviceIdentity.fromReport(
          DeviceIdentity(publicKey: [1, 2], keyId: good.keyId),
        ),
        isNull,
      );
    });
  });

  test('truncateUtf8 keeps whole characters', () {
    expect(truncateUtf8('Pixel 9', 32), 'Pixel 9');
    expect(utf8Length(truncateUtf8('é' * 20, 32)), 32);
    expect(utf8Length(truncateUtf8('a${'é' * 20}', 32)), 31);
  });

  group('clientKeyEnrollmentProvider', () {
    test('enrolls once the phone is validated and pins the identity', () async {
      final device = _FakeDevice(identity: await _identity(7));
      final store = _MemoryStore();
      final container = _container(device, store);

      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      final key = await container.read(clientKeyStoreProvider).load();
      expect(device.enrollments, hasLength(1));
      final sent = device.enrollments.single;
      expect(sent.publicKey, key.publicKey);
      expect(sent.kind, ClientKind.CLIENT_KIND_PHONE);
      expect(sent.label, 'Test phone');

      final vehicle = container.read(pairedVehicleProvider)!;
      expect(vehicle.devicePublicKey, device.identity.publicKey);
      expect(vehicle.deviceKeyId, device.identity.keyId);
      expect(vehicle.enrolledClientKey, key.publicKey);
      expect(
        container.read(clientKeyEnrollmentProvider),
        ClientKeyEnrollment.enrolled,
      );

      // Persisted with the pairing.
      final saved = await PairedVehicles.load();
      expect(saved.current!.devicePublicKey, device.identity.publicKey);
      expect(saved.current!.enrolledClientKey, key.publicKey);
    });

    test('does nothing while the phone is only bonded', () async {
      final device = _FakeDevice(
        identity: await _identity(7),
        validated: false,
      );
      final container = _container(device, _MemoryStore());

      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_BONDED);
      await _settle();

      expect(device.enrollments, isEmpty);
      expect(container.read(pairedVehicleProvider)!.devicePublicKey, isNull);
      expect(
        container.read(clientKeyEnrollmentProvider),
        ClientKeyEnrollment.idle,
      );
    });

    test('does not enroll again when already enrolled', () async {
      final identity = await _identity(7);
      final store = _MemoryStore();
      final key = await ClientKeyStore(store).load();
      final device = _FakeDevice(identity: identity, enrolled: true);
      final container = _container(
        device,
        store,
        config: _config.copyWith(
          devicePublicKey: identity.publicKey,
          deviceKeyId: identity.keyId,
          enrolledClientKey: key.publicKey,
        ),
      );

      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      expect(device.enrollments, isEmpty);
      expect(
        container.read(clientKeyEnrollmentProvider),
        ClientKeyEnrollment.enrolled,
      );
    });

    test('enrolls again when the device lost the key', () async {
      final identity = await _identity(7);
      final store = _MemoryStore();
      final key = await ClientKeyStore(store).load();
      final device = _FakeDevice(identity: identity);
      _container(
        device,
        store,
        config: _config.copyWith(
          devicePublicKey: identity.publicKey,
          deviceKeyId: identity.keyId,
          enrolledClientKey: key.publicKey,
        ),
      );

      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      expect(device.enrollments, hasLength(1));
    });

    test('flags a different device key and keeps the pinned one', () async {
      final pinned = await _identity(7);
      final device = _FakeDevice(identity: await _identity(8));
      final container = _container(
        device,
        _MemoryStore(),
        config: _config.copyWith(
          devicePublicKey: pinned.publicKey,
          deviceKeyId: pinned.keyId,
        ),
      );

      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      final vehicle = container.read(pairedVehicleProvider)!;
      expect(vehicle.devicePublicKey, pinned.publicKey);
      expect(vehicle.enrolledClientKey, isNull);
      expect(
        container.read(clientKeyEnrollmentProvider),
        ClientKeyEnrollment.identityMismatch,
      );
      expect(
        container.read(deviceIdentityMismatchProvider)!.keyId,
        device.identity.keyId,
      );

      // Trusting it pins the new identity and enrolls with it.
      await container.read(deviceIdentityMismatchProvider.notifier).trust();
      await _settle();
      final updated = container.read(pairedVehicleProvider)!;
      expect(updated.devicePublicKey, device.identity.publicKey);
      expect(updated.enrolledClientKey, isNotNull);
      expect(container.read(deviceIdentityMismatchProvider), isNull);
      expect(
        container.read(clientKeyEnrollmentProvider),
        ClientKeyEnrollment.enrolled,
      );
    });

    test('flags a different identity in the reported system state', () async {
      final pinned = await _identity(7);
      final device = _FakeDevice(
        identity: await _identity(8),
        validated: false,
      );
      final container = _container(
        device,
        _MemoryStore(),
        config: _config.copyWith(
          devicePublicKey: pinned.publicKey,
          deviceKeyId: pinned.keyId,
        ),
      );

      device.emit(
        DeviceToApp(
          platformId: virtual_car.kPlatformId,
          stateUpdate: StateUpdate(
            systemState: SystemState(deviceIdentity: device.identity),
          ),
        ),
      );
      await _settle();

      expect(container.read(deviceIdentityMismatchProvider), isNotNull);
      expect(
        container.read(pairedVehicleProvider)!.devicePublicKey,
        pinned.publicKey,
      );
    });

    test('unpairing forgets the pinned identity', () async {
      final device = _FakeDevice(identity: await _identity(7));
      final container = _container(device, _MemoryStore());

      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();
      expect(container.read(pairedVehicleProvider)!.devicePublicKey, isNotNull);

      await container.read(pairedVehiclesProvider.notifier).unpair();
      expect(container.read(pairedVehicleProvider), isNull);
      expect((await PairedVehicles.load()).vehicles, isEmpty);
    });
  });
}
