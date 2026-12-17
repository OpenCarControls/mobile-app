import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/background/state_check.dart';
import 'package:open_car_app/cars/egmp/constants.g.dart' as egmp;
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/config/notification_settings.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/cars/egmp/v1/egmp.pb.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/sealed_state.dart';
import 'package:open_car_app/transport/mqtt_transport.dart';

import 'support/seal_state.dart';

const _deviceKeyId = '1e1c177be4a37ca2c0ea';
final _key = SealedStateKey(epoch: 3, key: List.generate(32, (i) => 0x80 + i));
final _now = DateTime.utc(2026, 12, 14, 12);

typedef _Port = BasicState_ChargePortState;

class _MemoryStore implements SecretStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _Client implements MqttRelayClient {
  _Client(this.retained);

  final Uint8List? retained;
  final _messages = StreamController<MqttRelayMessage>.broadcast();
  List<String>? subscribed;
  bool closed = false;

  @override
  Future<void> connect(List<String> topics) async {
    subscribed = topics;
    final payload = retained;
    if (payload != null) {
      scheduleMicrotask(
        () => _messages.add((topic: topics.single, payload: payload)),
      );
    }
  }

  @override
  Stream<MqttRelayMessage> get messages => _messages.stream;

  @override
  Future<void> get disconnected => Completer<void>().future;

  @override
  void publish(String topic, Uint8List payload) {}

  @override
  void close() {
    closed = true;
    unawaited(_messages.close());
  }
}

Future<Uint8List> _seal(
  BasicState basic,
  DateTime takenAt, {
  Duration? unchangedFor,
}) async => Uint8List.fromList(
  await sealState(
    platformId: egmp.kPlatformId,
    basicStateBytes: basic.writeToBuffer(),
    takenAt: takenAt,
    key: _key,
    deviceKeyId: _deviceKeyId,
    unchangedFor: unchangedFor,
  ),
);

void main() {
  late SharedPreferences prefs;
  late _MemoryStore secrets;
  late PairedVehicleConfig vehicle;
  late List<({int id, String title, String body, DateTime? when})> posted;
  late List<String> topics;
  Uint8List? retained;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    secrets = _MemoryStore();
    vehicle = PairedVehicleConfig(
      vehicleId: egmp.kPlatformName,
      name: 'EV6',
      bleRemoteId: '00:11:22:33:44:55',
      transportPreference: TransportPreference.ble,
      deviceKeyId: _deviceKeyId,
    );
    posted = [];
    topics = [];
    retained = null;
    await MqttBrokerStore(
      secrets,
    ).save(vehicle.storageKey, MqttBrokerSettings(url: 'mqtts://broker:8883'));
    await StateKeyStore(secrets).save(vehicle.storageKey, _key);
  });

  Future<void> check({Set<String>? notifying}) => StateCheck(
    vehicles: [vehicle],
    definitions: kVehicleDefinitions,
    notifying: notifying ?? {vehicle.storageKey},
    secrets: secrets,
    prefs: prefs,
    read: (settings, clientId, topic) async {
      topics.add(topic);
      return retained;
    },
    post: (id, title, body, {when}) async =>
        posted.add((id: id, title: title, body: body, when: when)),
    now: () => _now,
  ).run();

  final charging = BasicState(
    batterySoc: 78,
    chargePortState: _Port.CHARGE_PORT_STATE_AC_CHARGING,
    acChargeLimitPercent: 80,
  );
  final charged = BasicState(
    batterySoc: 80,
    chargePortState: _Port.CHARGE_PORT_STATE_AC_CONNECTED,
    acChargeLimitPercent: 80,
  );

  test('notifies a change between two checks, once', () async {
    retained = await _seal(charging, _now.subtract(const Duration(hours: 1)));
    await check();
    expect(topics, ['opencar/$_deviceKeyId/state']);
    expect(posted, isEmpty, reason: 'the first state is the baseline');

    retained = await _seal(charged, _now.subtract(const Duration(minutes: 5)));
    await check();
    expect(posted.single.title, 'EV6');
    expect(posted.single.body, 'Charging finished. Battery at 80%.');
    expect(
      posted.single.id,
      notificationId(vehicle.storageKey, 'battery_charging_ended'),
    );

    // The same retained state again: nothing new.
    await check();
    expect(posted, hasLength(1));
    expect(posted.single.when, isNull, reason: 'the device gave no age');
  });

  test('dates a notification by when the state changed', () async {
    retained = await _seal(charging, _now.subtract(const Duration(hours: 1)));
    await check();
    // A refresh 5 min ago of a state unchanged for 40 min: charging
    // finished 45 min ago, not when this check noticed.
    retained = await _seal(
      charged,
      _now.subtract(const Duration(minutes: 5)),
      unchangedFor: const Duration(minutes: 40),
    );
    await check();
    expect(posted.single.when, _now.subtract(const Duration(minutes: 45)));
  });

  test('ignores an older state than the last one', () async {
    retained = await _seal(charging, _now.subtract(const Duration(minutes: 5)));
    await check();
    retained = await _seal(charged, _now.subtract(const Duration(hours: 1)));
    await check();
    expect(posted, isEmpty);
    final last = await NotifiedState.load(vehicle.storageKey, prefs);
    expect(BasicState.fromBuffer(last!.basicStateBytes).batterySoc, 78);
  });

  test('skips a vehicle with notifications off', () async {
    retained = await _seal(charging, _now);
    await check(notifying: {});
    expect(topics, isEmpty);
  });

  test('skips a vehicle without a state key', () async {
    await StateKeyStore(secrets).delete(vehicle.storageKey);
    retained = await _seal(charging, _now);
    await check();
    expect(topics, isEmpty);
  });

  test('ignores a state sealed with another key', () async {
    await StateKeyStore(secrets).save(
      vehicle.storageKey,
      SealedStateKey(epoch: 2, key: List.filled(32, 7)),
    );
    retained = await _seal(charging, _now);
    await check();
    expect(await NotifiedState.load(vehicle.storageKey, prefs), isNull);
  });

  group('readRetainedState', () {
    final settings = MqttBrokerSettings(url: 'mqtts://broker:8883');

    test('returns the retained message and disconnects', () async {
      final client = _Client(Uint8List.fromList([4, 1]));
      final payload = await readRetainedState(
        settings,
        'id',
        'opencar/x/state',
        clientFactory: (_, _) => client,
      );
      expect(payload, [4, 1]);
      expect(client.subscribed, ['opencar/x/state']);
      expect(client.closed, isTrue);
    });

    test('gives up when the broker has none', () async {
      final client = _Client(null);
      final payload = await readRetainedState(
        settings,
        'id',
        'opencar/x/state',
        clientFactory: (_, _) => client,
        wait: const Duration(milliseconds: 20),
      );
      expect(payload, isNull);
      expect(client.closed, isTrue);
    });
  });

  test('notification IDs are stable and per vehicle and rule', () {
    expect(notificationId('a', 'r'), notificationId('a', 'r'));
    expect(notificationId('a', 'r'), isNot(notificationId('b', 'r')));
    expect(notificationId('a', 'r'), greaterThanOrEqualTo(0));
  });
}
