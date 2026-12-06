import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/noise_ik.dart';
import 'package:open_car_app/secure/secure_frames.dart';
import 'package:open_car_app/secure/secure_session.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/lan_constants.g.dart';
import 'package:open_car_app/transport/lan_discovery.dart';
import 'package:open_car_app/transport/lan_transport.dart';

import 'support/fake_secure_device.dart';

const _keyId = '9b4174fd65e9e12b71a9';

Uint8List _hex(String text) {
  final clean = text.replaceAll(' ', '');
  return Uint8List.fromList([
    for (var i = 0; i < clean.length; i += 2)
      int.parse(clean.substring(i, i + 2), radix: 16),
  ]);
}

List<int> _key(int start) => List.generate(32, (i) => start + i);

/// A source that throws, like a discovery that can't run.
class _Broken implements LanDiscoverySource {
  @override
  Future<List<LanAddress>> find(String keyId) => throw StateError('broken');
}

// ── DNS records, for the mDNS parser ────────────────────────────────────────

List<int> _record(String name, int type, List<int> data) => [
  ...encodeDnsName(name),
  type >> 8,
  type & 0xff,
  0x80,
  1,
  0,
  0,
  0,
  120,
  data.length >> 8,
  data.length & 0xff,
  ...data,
];

List<int> _txt(Map<String, String> entries) => [
  for (final MapEntry(:key, :value) in entries.entries) ...[
    '$key=$value'.length,
    ...'$key=$value'.codeUnits,
  ],
];

Uint8List _mdnsResponse({required String keyId, String version = '1'}) {
  const service = '$kLanMdnsService.local';
  const instance = 'OpenCar-1234.$service';
  const host = 'oc.local';
  final records = [
    _record(service, 12, encodeDnsName(instance)),
    _record(instance, 33, [0, 0, 0, 0, 0x12, 0x7f, ...encodeDnsName(host)]),
    _record(
      instance,
      16,
      _txt({kLanMdnsTxtDeviceId: keyId, kLanMdnsTxtVersion: version}),
    ),
    _record(host, 1, [192, 168, 1, 20]),
  ];
  final header = Uint8List(12);
  ByteData.sublistView(header)
    ..setUint16(2, 0x8400)
    ..setUint16(6, records.length);
  return Uint8List.fromList([...header, for (final r in records) ...r]);
}

void main() {
  group('LanAddress', () {
    test('parses ip:port and a bare host', () {
      expect(
        LanAddress.tryParse('192.168.1.20:5000'),
        const LanAddress('192.168.1.20', 5000),
      );
      expect(
        LanAddress.tryParse(' 192.168.1.20 '),
        const LanAddress('192.168.1.20', kLanTcpPort),
      );
      expect(
        LanAddress.tryParse('192.168.1.20:5000').toString(),
        '192.168.1.20:5000',
      );
    });

    test('refuses what is not an address', () {
      for (final text in [null, '', '  ', ':80', 'host:', 'host:x', 'h:0']) {
        expect(LanAddress.tryParse(text), isNull, reason: '$text');
      }
      expect(LanAddress.tryParse('host:65536'), isNull);
    });
  });

  group('UDP probe', () {
    test('the probe names the key ID, or any device', () {
      final probe = encodeLanProbe(_keyId);
      expect(probe, hasLength(kLanProbeBytes));
      expect(probe.sublist(0, 4), kLanProbeMagic.codeUnits);
      expect(probe[4], kLanProtocolVersion);
      expect(probe.sublist(5), _hex(_keyId));

      expect(encodeLanProbe(null).sublist(5), List.filled(10, 0));
    });

    test('parses the contract test vector reply', () {
      final reply = parseLanProbeReply(
        _hex('4f434452 01 9b4174fd65e9e12b71a9 127e'),
      );
      expect(reply?.keyId, _keyId);
      expect(reply?.port, 4734);
    });

    test('ignores other replies', () {
      final good = _hex('4f434452 01 9b4174fd65e9e12b71a9 127e');
      expect(parseLanProbeReply(good.sublist(0, 16)), isNull);
      Uint8List changed(int index, int value) =>
          Uint8List.fromList(good)..[index] = value;
      expect(parseLanProbeReply(changed(0, 0)), isNull);
      expect(parseLanProbeReply(changed(4, 9)), isNull);
    });

    test('broadcasts to the /24 of each local address', () {
      final targets = probeTargets([
        InternetAddress('192.168.1.20'),
        InternetAddress('10.0.0.7'),
      ]).map((a) => a.address);
      expect(
        targets,
        containsAll(['255.255.255.255', '192.168.1.255', '10.0.0.255']),
      );
    });

    test('only private IPv4 addresses are the LAN', () {
      expect(isPrivateIpv4(InternetAddress('192.168.1.2')), isTrue);
      expect(isPrivateIpv4(InternetAddress('172.20.0.2')), isTrue);
      expect(isPrivateIpv4(InternetAddress('10.1.2.3')), isTrue);
      expect(isPrivateIpv4(InternetAddress('100.64.0.1')), isFalse);
      expect(isPrivateIpv4(InternetAddress('8.8.8.8')), isFalse);
      expect(isPrivateIpv4(InternetAddress('::1')), isFalse);
    });
  });

  group('mDNS', () {
    test('the query asks for the service PTR', () {
      final query = encodeMdnsQuery(kLanMdnsService);
      expect(query.sublist(4, 6), [0, 1]);
      expect(
        query.sublist(12, query.length - 4),
        encodeDnsName('$kLanMdnsService.local'),
      );
      expect(query.sublist(query.length - 4), [0, 12, 0, 1]);
    });

    test('reads the instance from its PTR, SRV, TXT and A records', () {
      final instances = parseMdnsResponse(_mdnsResponse(keyId: _keyId));
      expect(instances, hasLength(1));
      final instance = instances.single;
      expect(instance.keyId, _keyId);
      expect(instance.version, '1');
      expect(instance.port, 0x127f);
      expect(instance.host, '192.168.1.20');
    });

    test('a malformed response gives nothing', () {
      final response = _mdnsResponse(keyId: _keyId);
      expect(parseMdnsResponse(response.sublist(0, 30)), isEmpty);
      expect(parseMdnsResponse(Uint8List(3)), isEmpty);
    });
  });

  group('discoverAndConnect', () {
    const a = LanAddress('192.168.1.2');
    const b = LanAddress('192.168.1.3');

    test('tries each source in order and skips addresses tried', () async {
      final tried = <LanAddress>[];
      final result = await discoverAndConnect<LanAddress>(
        keyId: _keyId,
        sources: [
          const KnownAddresses([a]),
          _Broken(),
          const KnownAddresses([a, b]),
        ],
        connect: (address) async {
          tried.add(address);
          if (address == a) throw const SocketException('refused');
          return address;
        },
      );
      expect(result, b);
      expect(tried, [a, b]);
    });

    test('gives null when nothing connects, or once cancelled', () async {
      var calls = 0;
      expect(
        await discoverAndConnect<LanAddress>(
          keyId: _keyId,
          sources: const [
            KnownAddresses([a, b]),
          ],
          connect: (_) async {
            calls++;
            throw const SocketException('refused');
          },
        ),
        isNull,
      );
      expect(calls, 2);

      expect(
        await discoverAndConnect<LanAddress>(
          keyId: _keyId,
          sources: const [
            KnownAddresses([a]),
          ],
          connect: (address) async => address,
          cancelled: () => true,
        ),
        isNull,
      );
    });
  });

  group('LanCarTransport', () {
    late FakeSecureDevice device;
    late ClientKey clientKey;
    late PinnedDeviceIdentity identity;
    late ServerSocket server;
    late Completer<Socket> accepted;

    setUp(() async {
      final clientPrivate = _key(0x20);
      clientKey = ClientKey(
        privateKey: clientPrivate,
        publicKey: x25519PublicKey(clientPrivate),
      );
      device = FakeSecureDevice(
        staticPrivate: _key(0),
        keyId: _keyId,
        enrolledClients: [clientKey.publicKey],
      );
      identity = PinnedDeviceIdentity(
        publicKey: device.staticPublic,
        keyId: device.keyId,
      );
      accepted = Completer<Socket>();
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      // The device's end: frames from the socket go to the fake device, and
      // its frames go back with their length prefix.
      server.listen((socket) {
        final decoder = StreamFrameDecoder();
        socket.listen((chunk) {
          for (final frame in decoder.add(chunk)) {
            device.send(frame);
          }
        });
        device.frames.listen((frame) => socket.add(encodeStreamFrame(frame)));
        accepted.complete(socket);
      });
    });

    tearDown(() async {
      await server.close();
      device.dispose();
    });

    LanAddress address() => LanAddress('127.0.0.1', server.port);

    test('handshakes, then carries messages both ways', () async {
      final transport = await LanCarTransport.connect(
        address: address(),
        clientKey: clientKey,
        device: identity,
      );
      addTearDown(transport.dispose);
      expect(transport.transportType, TransportType.lan);
      expect(transport.address, address());
      expect(device.handshakes, 1);

      final answer = transport.messages.first;
      await transport.send(AppToDevice(messageId: Int64(7)));
      expect((await answer).commandResponse.messageId, Int64(7));
      expect(device.received.single.messageId, Int64(7));
    });

    test('refuses system commands', () async {
      final transport = await LanCarTransport.connect(
        address: address(),
        clientKey: clientKey,
        device: identity,
      );
      addTearDown(transport.dispose);
      expect(
        () => transport.send(
          AppToDevice(
            systemCommand: SystemCommand(restartCommand: RestartCommand()),
          ),
        ),
        throwsA(isA<CarTransportException>()),
      );
      expect(device.received, isEmpty);
    });

    test('reports when the device closes the connection', () async {
      final transport = await LanCarTransport.connect(
        address: address(),
        clientKey: clientKey,
        device: identity,
      );
      addTearDown(transport.dispose);
      (await accepted.future).destroy();
      await transport.closed.timeout(const Duration(seconds: 2));
      expect(
        () => transport.send(AppToDevice(messageId: Int64(1))),
        throwsA(isA<CarTransportException>()),
      );
    });

    test('closes when the device stays silent', () async {
      final transport = await LanCarTransport.connect(
        address: address(),
        clientKey: clientKey,
        device: identity,
        receiveTimeout: const Duration(milliseconds: 300),
      );
      addTearDown(transport.dispose);
      var closed = false;
      unawaited(transport.closed.then((_) => closed = true));
      // A frame from the device restarts the wait.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final answer = transport.messages.first;
      await transport.send(AppToDevice(messageId: Int64(3)));
      await answer;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(closed, isFalse);
      // Then nothing more arrives.
      await transport.closed.timeout(const Duration(seconds: 2));
    });

    test('fails when the answer is not from the pinned device', () async {
      final other = PinnedDeviceIdentity(
        publicKey: x25519PublicKey(_key(0x40)),
        keyId: _keyId,
      );
      await expectLater(
        LanCarTransport.connect(
          address: address(),
          clientKey: clientKey,
          device: other,
          handshakeTimeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<SecureHandshakeTimeoutException>()),
      );
    });

    test('fails fast when nothing listens', () async {
      final port = server.port;
      await server.close();
      await expectLater(
        LanCarTransport.connect(
          address: LanAddress('127.0.0.1', port),
          clientKey: clientKey,
          device: identity,
        ),
        throwsA(isA<SocketException>()),
      );
    });
  });
}
