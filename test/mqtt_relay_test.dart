import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/noise_ik.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/mqtt_relay_constants.g.dart';
import 'package:open_car_app/transport/mqtt_transport.dart';

import 'support/fake_secure_device.dart';

const _keyId = '9b4174fd65e9e12b71a9';

List<int> _key(int start) => List.generate(32, (i) => start + i);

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

/// The broker, with the fake device behind it.
class _FakeBroker {
  _FakeBroker(this.device);

  final FakeSecureDevice device;
  final clients = <_FakeClient>[];

  /// Makes the next connections fail like this.
  MqttRelayConnectFailure? failWith;

  MqttRelayClient create(MqttBrokerSettings settings, String clientId) {
    final client = _FakeClient(this, clientId);
    clients.add(client);
    return client;
  }
}

class _FakeClient implements MqttRelayClient {
  _FakeClient(this.broker, this.clientId);

  final _FakeBroker broker;
  final String clientId;
  final published = <String>[];
  List<String>? subscribed;
  bool connected = false;
  bool closed = false;
  final _messages = StreamController<MqttRelayMessage>.broadcast();
  final _disconnected = Completer<void>();
  StreamSubscription<Uint8List>? _fromDevice;

  @override
  Future<void> connect(List<String> topics) async {
    if (broker.failWith case final failure?) {
      throw MqttRelayConnectException(failure);
    }
    subscribed = topics;
    final topic = topics.first;
    connected = true;
    _fromDevice = broker.device.frames.listen(
      (frame) => _messages.add((topic: topic, payload: frame)),
    );
  }

  @override
  Stream<MqttRelayMessage> get messages => _messages.stream;

  @override
  Future<void> get disconnected => _disconnected.future;

  @override
  void publish(String topic, Uint8List payload) {
    if (!connected) throw const CarTransportException('Not connected.');
    published.add(topic);
    broker.device.send(payload);
  }

  /// The broker delivers [payload] on [topic], like a retained message.
  void deliver(String topic, List<int> payload) =>
      _messages.add((topic: topic, payload: Uint8List.fromList(payload)));

  /// The broker drops the connection.
  void drop() {
    connected = false;
    unawaited(_fromDevice?.cancel());
    if (!_disconnected.isCompleted) _disconnected.complete();
  }

  @override
  void close() {
    closed = true;
    drop();
    unawaited(_messages.close());
  }
}

Future<void> _until(bool Function() condition) async {
  for (var i = 0; i < 500 && !condition(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(condition(), isTrue);
}

void main() {
  group('relay topics and client IDs', () {
    test('name the device and the client', () {
      const device = '1e1c177be4a37ca2c0ea';
      const client = '6c9a288323521dc27247';
      expect(
        mqttRelayTopic(
          kMqttRelayDeviceTopicTemplate,
          deviceKeyId: device,
          clientKeyId: client,
        ),
        'opencar/$device/d/$client',
      );
      expect(
        mqttRelayTopic(
          kMqttRelayClientTopicTemplate,
          deviceKeyId: device,
          clientKeyId: client,
        ),
        'opencar/$device/c/$client',
      );
    });

    test('the app client ID is the key ID and random hex', () {
      final random = Random(1);
      final first = mqttAppClientId('6c9a288323521dc27247', random);
      final second = mqttAppClientId('6c9a288323521dc27247', random);
      expect(first, matches(RegExp(r'^6c9a288323521dc27247-[0-9a-f]{8}$')));
      expect(second, isNot(first));
    });
  });

  group('broker address', () {
    test('defaults the port from the scheme', () {
      final plain = MqttBrokerAddress.tryParse('mqtt://broker.lan')!;
      expect((plain.host, plain.port, plain.tls), ('broker.lan', 1883, false));
      final tls = MqttBrokerAddress.tryParse('mqtts://broker.example.org')!;
      expect((tls.host, tls.port, tls.tls), ('broker.example.org', 8883, true));
    });

    test('takes a port, and a bare host is plain MQTT', () {
      final address = MqttBrokerAddress.tryParse(' 192.168.1.5:1884 ')!;
      expect(
        (address.host, address.port, address.tls),
        ('192.168.1.5', 1884, false),
      );
      expect(MqttBrokerAddress.tryParse('mqtts://b.org:9000')?.port, 9000);
    });

    test('refuses other schemes, credentials and paths', () {
      for (final text in [
        '',
        'http://broker.lan',
        'mqtt://user:pass@broker.lan',
        'mqtt://broker.lan/topic',
        'mqtt://',
      ]) {
        expect(MqttBrokerAddress.tryParse(text), isNull, reason: text);
      }
    });

    test('tells a private host from a public one', () {
      for (final host in [
        'localhost',
        'broker.lan',
        'mqtt.home.arpa',
        'pi.local',
        'box.tail1234.ts.net',
        '10.0.0.2',
        '127.0.0.1',
        '172.16.4.1',
        '172.31.255.1',
        '192.168.1.5',
        '100.64.0.1',
      ]) {
        expect(
          MqttBrokerAddress.tryParse(host)?.privateHost,
          isTrue,
          reason: host,
        );
      }
      for (final host in [
        'broker.example.org',
        'lan.example.org',
        '8.8.8.8',
        '172.32.0.1',
        '192.169.0.1',
        '100.128.0.1',
      ]) {
        expect(
          MqttBrokerAddress.tryParse(host)?.privateHost,
          isFalse,
          reason: host,
        );
      }
    });
  });

  group('broker settings', () {
    test('without a login when either login is missing', () {
      const url = 'mqtts://broker.example.org';
      expect(const MqttBrokerSettings(url: url).withoutLogin, isTrue);
      expect(
        const MqttBrokerSettings(url: url, username: 'phone').withoutLogin,
        isFalse,
      );
      expect(
        const MqttBrokerSettings(
          url: url,
          username: 'phone',
          separateDeviceLogin: true,
        ).withoutLogin,
        isTrue,
      );
      expect(
        const MqttBrokerSettings(
          url: url,
          username: 'phone',
          separateDeviceLogin: true,
          deviceUsername: 'car',
        ).withoutLogin,
        isFalse,
      );
    });

    test('only need an address', () {
      expect(const MqttBrokerSettings(url: 'mqtt://broker.lan').problem, null);
    });

    test('say what is wrong', () {
      expect(const MqttBrokerSettings(url: 'nope://x').problem, isNotNull);
      expect(
        const MqttBrokerSettings(
          url: 'mqtt://broker.lan',
          password: 'secret',
        ).problem,
        contains('username'),
      );
      expect(
        const MqttBrokerSettings(url: 'mqtt://broker.lan', caPem: 'ca').problem,
        contains('mqtts://'),
      );
    });

    test('are stored per vehicle in the secret store, and removed', () async {
      final secrets = _MemoryStore();
      final store = MqttBrokerStore(secrets);
      const settings = MqttBrokerSettings(
        url: 'mqtts://broker.lan',
        username: 'car',
        password: 'secret',
        caPem: 'ca',
      );

      await store.save('a', settings);
      expect(await store.load('a'), settings);
      expect(await store.load('b'), isNull);

      await store.delete('a');
      expect(await store.load('a'), isNull);
      expect(secrets.values, isEmpty);
    });

    test('that are corrupt read as none', () async {
      final secrets = _MemoryStore()..values['mqtt_broker.a'] = '{not json';
      expect(await MqttBrokerStore(secrets).load('a'), isNull);
    });
  });

  group('MqttCarTransport', () {
    late FakeSecureDevice device;
    late _FakeBroker broker;
    late ClientKey clientKey;
    late String clientKeyId;
    late PinnedDeviceIdentity identity;

    setUp(() async {
      final clientPrivate = _key(0x20);
      clientKey = ClientKey(
        privateKey: clientPrivate,
        publicKey: x25519PublicKey(clientPrivate),
      );
      clientKeyId = await deviceKeyIdOf(clientKey.publicKey);
      device = FakeSecureDevice(
        staticPrivate: _key(0),
        keyId: _keyId,
        enrolledClients: [clientKey.publicKey],
      );
      identity = PinnedDeviceIdentity(
        publicKey: device.staticPublic,
        keyId: device.keyId,
      );
      broker = _FakeBroker(device);
    });

    tearDown(() => device.dispose());

    MqttCarTransport transport({
      Duration heartbeat = const Duration(hours: 1),
      Duration receiveTimeout = const Duration(hours: 1),
      Duration handshakeTimeout = const Duration(seconds: 5),
    }) {
      final transport = MqttCarTransport(
        settings: const MqttBrokerSettings(url: 'mqtt://broker.lan'),
        clientKey: Future.value(clientKey),
        device: identity,
        platformId: 7,
        sourceDeviceId: const [1, 2, 3],
        clientFactory: broker.create,
        heartbeat: heartbeat,
        receiveTimeout: receiveTimeout,
        handshakeTimeout: handshakeTimeout,
        observeLifecycle: false,
      );
      addTearDown(transport.dispose);
      return transport;
    }

    test('subscribes to its topic and handshakes with a heartbeat', () async {
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.connected);

      final client = broker.clients.single;
      expect(client.clientId, startsWith('$clientKeyId-'));
      expect(client.subscribed, [
        'opencar/$_keyId/c/$clientKeyId',
        'opencar/$_keyId/state',
      ]);
      expect(client.published.toSet(), {'opencar/$_keyId/d/$clientKeyId'});
      expect(device.handshakes, 1);
      final heartbeat = device.received.single;
      expect(heartbeat.heartbeat, isTrue);
      expect(heartbeat.platformId, 7);
      expect(heartbeat.sourceDeviceId, [1, 2, 3]);
      expect(relay.transportType, TransportType.mqtt);
    });

    test('carries commands and their answers', () async {
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.connected);

      final answer = relay.messages.first;
      await relay.send(
        AppToDevice(messageId: Int64(9), basicCommandBytes: [1]),
      );
      expect((await answer).commandResponse.messageId, Int64(9));
    });

    test('keeps system commands for Bluetooth', () async {
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.connected);

      await expectLater(
        relay.send(
          AppToDevice(
            systemCommand: SystemCommand(restartCommand: RestartCommand()),
          ),
        ),
        throwsA(isA<CarTransportException>()),
      );
      expect(device.received.where((m) => m.hasSystemCommand()), isEmpty);
    });

    test(
      'sends the state key request, the one remote system command',
      () async {
        final relay = transport();
        await _until(() => relay.status.value == MqttRelayStatus.connected);

        await relay.send(
          AppToDevice(
            messageId: Int64(4),
            systemCommand: SystemCommand(getStateKey: GetStateKeyCommand()),
          ),
        );
        await _until(() => device.received.any((m) => m.hasSystemCommand()));
        expect(
          device.received
              .lastWhere((m) => m.hasSystemCommand())
              .systemCommand
              .hasGetStateKey(),
          isTrue,
        );
      },
    );

    test('passes on the retained state and nothing else as sealed', () async {
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.connected);
      final sealed = <List<int>>[];
      relay.sealedStates.listen(sealed.add);

      final client = broker.clients.single;
      client
        ..deliver('opencar/$_keyId/state', [4, 1, 2])
        ..deliver('opencar/other/state', [4, 3]);
      await pumpEventQueue();
      expect(sealed, [
        [4, 1, 2],
      ]);
    });

    test('says when the broker refuses the connection', () async {
      broker.failWith = MqttRelayConnectFailure.refused;
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.brokerRefused);
      expect(relay.status.value.isProblem, isTrue);
      expect(broker.clients.single.closed, isTrue);
    });

    test('keeps saying why it fails while it retries', () async {
      broker.failWith = MqttRelayConnectFailure.refused;
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.brokerRefused);
      final seen = <MqttRelayStatus>[];
      relay.status.addListener(() => seen.add(relay.status.value));

      await _until(() => broker.clients.length >= 2);
      await pumpEventQueue();
      expect(seen, isEmpty);

      broker.failWith = null;
      await _until(() => relay.status.value == MqttRelayStatus.connected);
      expect(seen.first, MqttRelayStatus.waitingForDevice);
    });

    test('stops on certificates that do not parse', () async {
      broker.failWith = MqttRelayConnectFailure.settings;
      final relay = transport();
      await _until(
        () => relay.status.value == MqttRelayStatus.certificatesInvalid,
      );
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      expect(broker.clients, hasLength(1));
    });

    test('says when the device does not answer', () async {
      device.answering = false;
      final relay = transport(
        handshakeTimeout: const Duration(milliseconds: 50),
      );
      await _until(
        () => relay.status.value == MqttRelayStatus.deviceNotAnswering,
      );
      await expectLater(
        relay.send(AppToDevice(messageId: Int64(1), basicCommandBytes: [1])),
        throwsA(isA<CarTransportException>()),
      );
    });

    test('handshakes again when the device goes quiet', () async {
      final relay = transport(
        receiveTimeout: const Duration(milliseconds: 200),
      );
      await _until(() => relay.status.value == MqttRelayStatus.connected);
      expect(device.handshakes, 1);

      await _until(() => device.handshakes >= 2);
      await _until(() => relay.status.value == MqttRelayStatus.connected);
    });

    test('reconnects with a new client ID after the broker drops', () async {
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.connected);
      final first = broker.clients.single;

      first.drop();
      await _until(() => broker.clients.length == 2);
      await _until(() => relay.status.value == MqttRelayStatus.connected);

      expect(broker.clients.last.clientId, isNot(first.clientId));
      expect(device.handshakes, 2);
    });

    test('lets go of the broker when disposed', () async {
      final relay = transport();
      await _until(() => relay.status.value == MqttRelayStatus.connected);
      relay.dispose();
      expect(broker.clients.single.closed, isTrue);
    });
  });
}
