import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/cars/virtual_car/v1/virtual_car.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart' as pb;
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/sealed_state_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/sealed_state.dart';
import 'package:open_car_app/transport/car_transport.dart';

import 'support/seal_state.dart';

const _deviceKeyId = '1e1c177be4a37ca2c0ea';
final _key = SealedStateKey(epoch: 3, key: List.generate(32, (i) => 0x80 + i));
final _now = DateTime.utc(2026, 12, 14, 12);

/// The relay, as far as the last-known state goes.
class _Relay implements CarTransport, SealedStateSource {
  final _messages = StreamController<DeviceToApp>.broadcast();
  final _sealed = StreamController<Uint8List>.broadcast();
  final sent = <AppToDevice>[];

  /// The state key the device answers with.
  SealedStateKey deviceKey = _key;

  @override
  TransportType transportType = TransportType.mqtt;

  @override
  Stream<DeviceToApp> get messages => _messages.stream;

  @override
  Stream<Uint8List> get sealedStates => _sealed.stream;

  @override
  Future<void> send(AppToDevice message) async {
    sent.add(message);
    if (message.systemCommand.hasGetStateKey()) {
      scheduleMicrotask(
        () => _messages.add(
          DeviceToApp(
            commandResponse: CommandResponse(
              messageId: message.messageId,
              success: true,
              systemResult: pb.SystemCommandResult(
                stateKey: pb.StateKey(
                  key: deviceKey.key,
                  epoch: deviceKey.epoch,
                ),
              ),
            ),
          ),
        ),
      );
    }
  }

  void live({required int odometer, required int epoch}) => _messages.add(
    DeviceToApp(
      platformId: virtual_car.kPlatformId,
      stateUpdate: StateUpdate(
        vehicleState: VehicleState(
          basicStateBytes: BasicState(odometer: odometer).writeToBuffer(),
        ),
        systemState: pb.SystemState(stateKeyEpoch: epoch),
      ),
    ),
  );

  void retained(List<int> frame) => _sealed.add(Uint8List.fromList(frame));

  @override
  void dispose() {
    unawaited(_messages.close());
    unawaited(_sealed.close());
  }
}

/// The enrollment, set by the test.
class _Enrollment extends ClientKeyEnrollmentNotifier {
  @override
  ClientKeyEnrollment build() => ClientKeyEnrollment.idle;

  void set(ClientKeyEnrollment value) => state = value;
}

class _MemoryStore implements SecretStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

/// Seals [odometer] like the device, at [takenAt].
Future<List<int>> _seal({
  required int odometer,
  required DateTime takenAt,
  Duration? unchangedFor,
  Duration? carDataAge,
}) => sealState(
  platformId: virtual_car.kPlatformId,
  basicStateBytes: BasicState(odometer: odometer).writeToBuffer(),
  takenAt: takenAt,
  key: _key,
  deviceKeyId: _deviceKeyId,
  unchangedFor: unchangedFor,
  carDataAge: carDataAge,
);

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 200 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), isTrue);
}

var _overBluetooth = false;

void main() {
  late _Relay relay;
  late _MemoryStore secrets;
  late ProviderContainer container;
  late PairedVehicleConfig vehicle;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    relay = _Relay();
    if (_overBluetooth) relay.transportType = TransportType.ble;
    secrets = _MemoryStore();
    vehicle = PairedVehicleConfig(
      vehicleId: virtual_car.kPlatformName,
      bleRemoteId: '00:11:22:33:44:55',
      transportPreference: TransportPreference.ble,
      deviceKeyId: _deviceKeyId,
    );
    container = ProviderContainer(
      overrides: [
        bleSourceDeviceIdProvider.overrideWithValue(const [1, 2, 3]),
        initialPairedVehiclesProvider.overrideWithValue(
          PairedVehicles.of(vehicle),
        ),
        carTransportProvider.overrideWithValue(relay),
        secretStoreProvider.overrideWithValue(secrets),
        sealedStateClockProvider.overrideWithValue(() => _now),
        clientKeyEnrollmentProvider.overrideWith(_Enrollment.new),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(relay.dispose);
    container
      ..listen(vehicleStateProvider, (_, _) {})
      ..listen(sealedStateProvider, (_, _) {});
  });

  BasicState basic() =>
      container.read(vehicleStateProvider).basicState as BasicState;

  Future<void> storeKey(SealedStateKey key) async {
    await StateKeyStore(secrets).save(vehicle.storageKey, key);
    container.invalidate(sealedStateProvider);
    await _until(() => container.read(sealedStateProvider)?.epoch == key.epoch);
  }

  test(
    'shows the retained state while the car is offline, dated by it',
    () async {
      await storeKey(_key);
      final takenAt = _now.subtract(const Duration(minutes: 20));
      relay.retained(await _seal(odometer: 1200, takenAt: takenAt));

      await _until(() => basic().odometer == 1200);
      final snapshot = container.read(vehicleStateProvider);
      expect(snapshot.isStateLive, isFalse);
      expect(snapshot.lastUpdated, takenAt.toLocal());
    },
  );

  test('dates the change and the car data back from the sealed time', () async {
    await storeKey(_key);
    final takenAt = _now.subtract(const Duration(minutes: 1));
    relay.retained(
      await _seal(
        odometer: 1300,
        takenAt: takenAt,
        unchangedFor: const Duration(minutes: 16),
        carDataAge: const Duration(minutes: 15),
      ),
    );

    await _until(() => basic().odometer == 1300);
    final snapshot = container.read(vehicleStateProvider);
    expect(snapshot.lastUpdated, takenAt.toLocal());
    expect(
      snapshot.stateChangedAt,
      takenAt.subtract(const Duration(minutes: 16)).toLocal(),
    );
    expect(
      snapshot.carDataAt,
      takenAt.subtract(const Duration(minutes: 15)).toLocal(),
    );
    expect(snapshot.isCarAsleep, isTrue);
  });

  test('keeps a newer state over an older retained one', () async {
    await storeKey(_key);
    relay.retained(
      await _seal(
        odometer: 1300,
        takenAt: _now.subtract(const Duration(minutes: 5)),
      ),
    );
    await _until(() => basic().odometer == 1300);

    relay.retained(
      await _seal(
        odometer: 1100,
        takenAt: _now.subtract(const Duration(hours: 1)),
      ),
    );
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(basic().odometer, 1300);
  });

  test('ignores the retained state while the state is live', () async {
    await storeKey(_key);
    relay.live(odometer: 50, epoch: 3);
    await _until(() => container.read(vehicleStateProvider).isStateLive);

    relay.retained(await _seal(odometer: 10, takenAt: _now));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(basic().odometer, 50);
  });

  test('fetches the key when the device reports another epoch', () async {
    await storeKey(SealedStateKey(epoch: 2, key: List.filled(32, 1)));
    relay.live(odometer: 50, epoch: 3);

    await _until(() => container.read(sealedStateProvider)?.epoch == 3);
    final request = relay.sent.single;
    expect(request.systemCommand.hasGetStateKey(), isTrue);
    expect(request.platformId, virtual_car.kPlatformId);
    expect(
      (await StateKeyStore(secrets).load(vehicle.storageKey))?.key,
      _key.key,
    );

    // The same epoch again asks for nothing.
    relay.live(odometer: 51, epoch: 3);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(relay.sent, hasLength(1));
  });

  test(
    'waits for the key to open a state sealed with an unknown one',
    () async {
      final takenAt = _now.subtract(const Duration(minutes: 1));
      relay.retained(await _seal(odometer: 700, takenAt: takenAt));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(basic().hasOdometer(), isFalse);

      await storeKey(_key);
      // The broker sends the retained state again on the next connection.
      relay.retained(await _seal(odometer: 700, takenAt: takenAt));
      await _until(() => basic().odometer == 700);
    },
  );

  group('over Bluetooth', () {
    setUpAll(() => _overBluetooth = true);
    tearDownAll(() => _overBluetooth = false);

    test('asks for the key only once the phone is enrolled', () async {
      // Pairing again after a rotation: the device reports the new epoch
      // before this phone is validated and enrolled.
      relay.live(odometer: 50, epoch: 2);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(relay.sent, isEmpty);

      (container.read(clientKeyEnrollmentProvider.notifier) as _Enrollment).set(
        ClientKeyEnrollment.enrolled,
      );
      relay.deviceKey = SealedStateKey(epoch: 2, key: List.filled(32, 2));
      await _until(() => container.read(sealedStateProvider)?.epoch == 2);
      expect(relay.sent.single.systemCommand.hasGetStateKey(), isTrue);
      expect(relay.sent.single.sourceDeviceId, [1, 2, 3]);
    });
  });
}
