import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/mqtt_broker_device.dart';
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/mqtt_broker_device_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/mqtt_certificate_probe.dart';
import 'package:open_car_app/transport/mqtt_relay_constants.g.dart';
import 'package:open_car_app/transport/mqtt_tls.dart';

/// A self-signed certificate for `broker.test` (EC P-256), shared with the
/// firmware's tests, and the SHA-256 of its public key.
final _certDer = File('test/fixtures/broker-selfsigned.der').readAsBytesSync();
final _keyDer = File(
  'test/fixtures/broker-selfsigned-key.der',
).readAsBytesSync();
const _certKeySha256 =
    '92d70ae6947d808845035b72a34253b378bbdfc2262f0173adaa2d40561d5e18';

String _pem(String label, List<int> der) =>
    '-----BEGIN $label-----\n${base64.encode(der)}\n-----END $label-----\n';

final _certPem = _pem('CERTIFICATE', _certDer);
final _keyPem = _pem('PRIVATE KEY', _keyDer);

class _MemoryStore implements SecretStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

/// A certificate the platform would hand to `onBadCertificate`.
class _Certificate implements X509Certificate {
  _Certificate(this.der);

  @override
  final Uint8List der;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A device that answers the broker commands: accepts them from a validated
/// phone, or refuses them with [refusal].
class _FakeDevice implements CarTransport {
  bool validated = false;
  MqttBrokerRefusalReason? refusal;
  final commands = <SystemCommand>[];
  final _controller = StreamController<DeviceToApp>.broadcast();

  void reportTrust(PhoneTrustLevel trust) => _controller.add(
    DeviceToApp(
      platformId: virtual_car.kPlatformId,
      stateUpdate: StateUpdate(
        systemState: SystemState(phoneAccess: PhoneAccessState(trust: trust)),
      ),
    ),
  );

  void reportBroker(MqttBrokerState state) => _controller.add(
    DeviceToApp(
      platformId: virtual_car.kPlatformId,
      stateUpdate: StateUpdate(systemState: SystemState(mqttBroker: state)),
    ),
  );

  @override
  TransportType get transportType => TransportType.ble;

  @override
  Stream<DeviceToApp> get messages => _controller.stream;

  @override
  Future<void> send(AppToDevice message) async {
    if (!message.hasSystemCommand()) return;
    commands.add(message.systemCommand);
    final response = CommandResponse(messageId: message.messageId);
    if (!validated) {
      response.statusCode =
          CommandStatusCode.COMMAND_STATUS_CODE_REJECTED_NOT_VALIDATED;
    } else if (refusal case final reason?) {
      response
        ..statusCode = CommandStatusCode.COMMAND_STATUS_CODE_FAILED
        ..systemResult = SystemCommandResult(
          mqttBrokerRefusal: MqttBrokerRefusal(reason: reason),
        );
    } else {
      response
        ..success = true
        ..statusCode = CommandStatusCode.COMMAND_STATUS_CODE_OK;
    }
    scheduleMicrotask(
      () => _controller.add(DeviceToApp(commandResponse: response)),
    );
  }

  @override
  void dispose() => _controller.close();
}

const _config = PairedVehicleConfig(
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: '00:11:22:33:44:55',
  transportPreference: TransportPreference.ble,
);

ProviderContainer _container(_FakeDevice device, _MemoryStore store) {
  final container = ProviderContainer(
    overrides: [
      bleSourceDeviceIdProvider.overrideWithValue(const [1, 2, 3]),
      initialPairedVehiclesProvider.overrideWithValue(
        PairedVehicles.of(_config),
      ),
      carTransportProvider.overrideWithValue(device),
      secretStoreProvider.overrideWithValue(store),
    ],
  );
  addTearDown(container.dispose);
  addTearDown(device.dispose);
  container.listen(vehicleStateProvider, (_, _) {}, onError: (_, _) {});
  container.listen(phoneAccessStateProvider, (_, _) {});
  container.listen(mqttBrokerDeviceSyncProvider, (_, _) {});
  container.listen(deviceMqttBrokerStateProvider, (_, _) {});
  return container;
}

Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final _tlsRequired =
    MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_TLS_REQUIRED;
final _notTrusted =
    MqttBrokerConnection.MQTT_BROKER_CONNECTION_CERTIFICATE_NOT_TRUSTED;

const _tlsBroker = MqttBrokerSettings(
  url: 'mqtts://broker.test',
  username: 'phone',
  password: 'secret',
);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('certificates', () {
    test("hashes the certificate's public key like the device", () {
      expect(certificatePublicKeySha256Hex(_certDer), _certKeySha256);
      expect(certificatePublicKeySha256Hex(Uint8List.fromList([1, 2])), null);
    });

    test('reads PEM certificates and keys', () {
      expect(pemBlocks('$_certPem$_certPem'), [_certDer, _certDer]);
      expect(pemBlocks('not a certificate'), isEmpty);
      expect(privateKeyDer(_keyPem), _keyDer);
      expect(privateKeyDer(_pem('ENCRYPTED PRIVATE KEY', _keyDer)), isNull);
    });

    test('a pinned key accepts only its certificate', () {
      expect(pinnedKeyCheck(_certKeySha256)(_Certificate(_certDer)), isTrue);
      expect(pinnedKeyCheck('00' * 32)(_Certificate(_certDer)), isFalse);
      expect(pinnedKeyCheck(_certKeySha256)('not a certificate'), isFalse);
    });

    test('a checked certificate keeps, drops or asks about the pin', () {
      final certificate = BrokerCertificate(
        subject: '/CN=broker.test',
        issuer: '/CN=broker.test',
        notBefore: DateTime.utc(2026),
        notAfter: DateTime.utc(2036),
        sha256: '11' * 32,
        publicKeySha256: _certKeySha256,
      );
      const trusted = BrokerCertificateTrusted();
      final untrusted = BrokerCertificateUntrusted(certificate);
      const failed = BrokerCertificateCheckFailed('down');

      // Trusted by the phone's authorities: no pin needed.
      expect(pinAfterCheck(trusted, _certKeySha256), '');
      // The key accepted before: kept, without asking.
      expect(pinAfterCheck(untrusted, _certKeySha256), _certKeySha256);
      // Never accepted, or a changed key: the user decides.
      expect(pinAfterCheck(untrusted, ''), isNull);
      expect(pinAfterCheck(untrusted, '00' * 32), isNull);
      expect(pinAfterCheck(failed, ''), isNull);
      final chain = BrokerCertificateUntrusted(certificate, pinnable: false);
      expect(pinAfterCheck(chain, _certKeySha256), isNull);
      expect(certificate.name, 'broker.test');
      expect(certificate.selfSigned, isTrue);
    });
  });

  group('MqttBrokerSettings', () {
    test('keeps every field through JSON', () {
      final settings = MqttBrokerSettings(
        url: 'mqtts://broker.test',
        username: 'phone',
        password: 'p',
        pinnedKeySha256: _certKeySha256,
        clientCertPem: _certPem,
        clientKeyPem: _keyPem,
        separateDeviceLogin: true,
        deviceUsername: 'car',
        devicePassword: 'd',
        deviceClientCertPem: _certPem,
        deviceClientKeyPem: _keyPem,
      );
      final json = jsonDecode(jsonEncode(settings.toJson()));
      expect(MqttBrokerSettings.fromJson(json), settings);
      expect(settings.trustMode, MqttBrokerTrustMode.pinnedKey);
      expect(settings.deviceLogin, (username: 'car', password: 'd'));
    });

    test('refuses a pin with a CA or without TLS', () {
      expect(
        MqttBrokerSettings(
          url: 'mqtts://broker.test',
          caPem: _certPem,
          pinnedKeySha256: _certKeySha256,
        ).problem,
        contains('not both'),
      );
      expect(
        const MqttBrokerSettings(
          url: 'mqtt://broker.test',
          pinnedKeySha256: _certKeySha256,
        ).problem,
        contains('need TLS'),
      );
      expect(
        const MqttBrokerSettings(
          url: 'mqtts://broker.test',
          pinnedKeySha256: 'abc',
        ).problem,
        isNotNull,
      );
    });
  });

  group('mqttBrokerDeviceCommands', () {
    SetMqttBrokerCommand broker(MqttBrokerSettings settings) =>
        mqttBrokerDeviceCommands(settings).commands!.broker;

    test('a public broker: the firmware roots, and the phone login', () {
      final plan = mqttBrokerDeviceCommands(_tlsBroker);
      final command = plan.commands!.broker;
      expect(command.url, 'mqtts://broker.test');
      expect(command.username, 'phone');
      expect(command.hasPassword(), isTrue);
      expect(command.password, 'secret');
      expect(command.trust.hasPublicRoots(), isTrue);
      // No client certificate: removes one set before.
      final certificate = plan.commands!.certificate!;
      expect(certificate.certificateDer, isEmpty);
      expect(certificate.privateKeyDer, isEmpty);
    });

    test('an accepted key: the same pin as the phone', () {
      final command = broker(
        _tlsBroker.copyWith(pinnedKeySha256: _certKeySha256),
      );
      expect(hex(command.trust.pinnedPublicKeySha256), _certKeySha256);
      expect(command.trust.pinnedPublicKeySha256, hasLength(32));
    });

    test('a CA: the last certificate of the file, as DER', () {
      final command = broker(
        MqttBrokerSettings(url: 'mqtts://broker.test', caPem: _certPem),
      );
      expect(command.trust.caCertificateDer, _certDer);
    });

    test('plain MQTT: no trust and no certificate', () {
      final plan = mqttBrokerDeviceCommands(
        const MqttBrokerSettings(url: 'mqtt://broker.lan'),
      );
      expect(plan.commands!.broker.hasTrust(), isFalse);
      expect(plan.commands!.certificate, isNull);
    });

    test("the device's own login and certificate", () {
      final plan = mqttBrokerDeviceCommands(
        MqttBrokerSettings(
          url: 'mqtts://broker.test',
          username: 'phone',
          password: 'secret',
          separateDeviceLogin: true,
          deviceUsername: 'car',
          deviceClientCertPem: _certPem,
          deviceClientKeyPem: _keyPem,
        ),
      );
      expect(plan.commands!.broker.username, 'car');
      // Set and empty: the device has no password.
      expect(plan.commands!.broker.hasPassword(), isTrue);
      expect(plan.commands!.broker.password, '');
      expect(plan.commands!.certificate!.certificateDer, _certDer);
      expect(plan.commands!.certificate!.privateKeyDer, _keyDer);
    });

    test('refuses what the device would refuse', () {
      final plan = mqttBrokerDeviceCommands(
        MqttBrokerSettings(
          url: 'mqtts://broker.test',
          username: 'u' * (kMqttBrokerMaxUsernameBytes + 1),
        ),
      );
      expect(plan.commands, isNull);
      expect(plan.problem, contains('too long'));
    });
  });

  test('tells whether the device has the settings', () {
    final settings = _tlsBroker.copyWith(pinnedKeySha256: _certKeySha256);
    final state = MqttBrokerState(
      source: MqttBrokerSource.MQTT_BROKER_SOURCE_SET_OVER_BLE,
      url: 'mqtts://broker.test',
      username: 'phone',
      passwordSet: true,
      trustKind: MqttBrokerTrustKind.MQTT_BROKER_TRUST_KIND_PINNED_PUBLIC_KEY,
      trustFingerprint: fromHex(_certKeySha256),
    );
    expect(deviceHasMqttBroker(state, settings), isTrue);
    expect(deviceHasMqttBroker(state, _tlsBroker), isFalse);
    expect(
      deviceHasMqttBroker(state.deepCopy()..username = 'other', settings),
      isFalse,
    );
    expect(deviceHasMqttBroker(state, null), isFalse);
  });

  group('mqttBrokerDeviceSyncProvider', () {
    test('saved settings wait for a validated phone', () async {
      final store = _MemoryStore();
      final device = _FakeDevice();
      final container = _container(device, store);
      await container
          .read(mqttBrokerSettingsProvider.notifier)
          .save(_tlsBroker);
      await container.read(mqttBrokerDeviceSyncProvider.notifier).saved();
      await _settle();

      // The phone isn't validated: nothing sent, the settings wait.
      expect(device.commands, isEmpty);
      expect(
        container.read(mqttBrokerDeviceSyncProvider).status,
        MqttBrokerDeviceSyncStatus.pending,
      );
      expect(
        await MqttBrokerStore(store).isDevicePending(_config.storageKey),
        isTrue,
      );

      device
        ..validated = true
        ..reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      expect(device.commands.map((c) => c.whichAction()), [
        SystemCommand_Action.setMqttBroker,
        SystemCommand_Action.setMqttClientCertificate,
      ]);
      expect(device.commands.first.setMqttBroker.password, 'secret');
      expect(
        container.read(mqttBrokerDeviceSyncProvider).status,
        MqttBrokerDeviceSyncStatus.sent,
      );
      expect(
        await MqttBrokerStore(store).isDevicePending(_config.storageKey),
        isFalse,
      );
    });

    test('removing the broker clears it on the device', () async {
      final store = _MemoryStore();
      final device = _FakeDevice()..validated = true;
      final container = _container(device, store);
      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      await container.read(mqttBrokerSettingsProvider.notifier).save(null);
      await container.read(mqttBrokerDeviceSyncProvider.notifier).saved();
      await _settle();

      expect(device.commands.single.hasClearMqttBroker(), isTrue);
    });

    test("shows the device's refusal and doesn't retry it", () async {
      final store = _MemoryStore();
      final device = _FakeDevice()
        ..validated = true
        ..refusal = _tlsRequired;
      final container = _container(device, store);
      device.reportTrust(PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED);
      await _settle();

      await container
          .read(mqttBrokerSettingsProvider.notifier)
          .save(const MqttBrokerSettings(url: 'mqtt://broker.lan'));
      await container.read(mqttBrokerDeviceSyncProvider.notifier).saved();
      await _settle();

      final sync = container.read(mqttBrokerDeviceSyncProvider);
      expect(sync.status, MqttBrokerDeviceSyncStatus.refused);
      expect(sync.message, contains('LTE'));
      expect(
        await MqttBrokerStore(store).isDevicePending(_config.storageKey),
        isFalse,
      );
    });

    test('reads the broker the device reports', () async {
      final device = _FakeDevice();
      final container = _container(device, _MemoryStore());
      device.reportBroker(
        MqttBrokerState(
          source: MqttBrokerSource.MQTT_BROKER_SOURCE_SET_OVER_BLE,
          connection: _notTrusted,
        ),
      );
      await _settle();

      final state = container.read(deviceMqttBrokerStateProvider)!;
      expect(mqttBrokerConnectionText(state), contains("doesn't trust"));
      final outOfMemory = state.deepCopy()
        ..connection =
            MqttBrokerConnection.MQTT_BROKER_CONNECTION_OUT_OF_MEMORY;
      expect(mqttBrokerConnectionText(outOfMemory), contains('memory'));
    });
  });
}
