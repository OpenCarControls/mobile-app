import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/noise_ik.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/secure/secure_frames.dart';
import 'package:open_car_app/secure/secure_session.dart';

import 'support/fake_secure_device.dart';

/// The contract's test vectors, from the `contracts/` checkout.
final Map<String, Object?> _vectors =
    jsonDecode(
          File('contracts/docs/secure-channel-vectors.json').readAsStringSync(),
        )
        as Map<String, Object?>;

Uint8List _hex(Object? value) {
  final text = value! as String;
  return Uint8List.fromList([
    for (var i = 0; i < text.length; i += 2)
      int.parse(text.substring(i, i + 2), radix: 16),
  ]);
}

String _toHex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

List<int> _key(int start) => List.generate(32, (i) => start + i);

/// A settable clock.
class _Clock {
  DateTime now = DateTime(2026, 12, 1, 12);
  DateTime call() => now;
  void advance(Duration d) => now = now.add(d);
}

Future<void> _settle() => pumpEventQueue();

void main() {
  group('contract vectors', () {
    final device = PinnedDeviceIdentity(
      publicKey: _hex(_vectors['device_static_public']),
      keyId: _vectors['device_key_id']! as String,
    );
    final sessionId = ByteData.sublistView(
      _hex(_vectors['session_id']),
    ).getUint32(0);

    SecureHandshake start() => SecureHandshake.start(
      clientPrivateKey: _hex(_vectors['client_static_private']),
      device: device,
      sessionId: sessionId,
      ephemeralPrivateKey: _hex(_vectors['client_ephemeral_private']),
    );

    test('the constants match', () {
      expect(_vectors['protocol'], kSecureChannelProtocol);
      expect(
        x25519PublicKey(_hex(_vectors['device_static_private'])),
        _hex(_vectors['device_static_public']),
      );
      expect(
        x25519PublicKey(_hex(_vectors['client_static_private'])),
        _hex(_vectors['client_static_public']),
      );
      expect(secureChannelPrologue(device.keyId), _hex(_vectors['prologue']));
    });

    test('the device key ID', () async {
      expect(await deviceKeyIdOf(device.publicKey), device.keyId);
    });

    test('the handshake init frame, byte for byte', () {
      final init = start().initFrame;
      expect(init, hasLength(1 + 4 + kNoiseMessage1Bytes));
      expect(_toHex(init), _vectors['handshake_init_frame']);
    });

    test('the handshake response opens the session', () {
      final handshake = start();
      final response =
          parseSecureFrame(_hex(_vectors['handshake_response_frame']))!
              as HandshakeResponseFrame;
      final session = handshake.finish(response);
      expect(_toHex(session.handshakeHash), _vectors['handshake_hash']);
    });

    test('transport frames in both directions', () {
      final handshake = start();
      final session = handshake.finish(
        parseSecureFrame(_hex(_vectors['handshake_response_frame']))!
            as HandshakeResponseFrame,
      );
      final keys = NoiseIkInitiator.start(
        prologue: _hex(_vectors['prologue']),
        clientStatic: _hex(_vectors['client_static_private']),
        clientEphemeral: _hex(_vectors['client_ephemeral_private']),
        deviceStatic: device.publicKey,
      ).$1.finish(_hex(_vectors['handshake_response_frame']).sublist(5));

      for (final v in (_vectors['client_to_device']! as List).cast<Map>()) {
        final counter = v['counter'] as int;
        final frame = encodeTransport(
          sessionId,
          counter,
          keys.send.encrypt(counter, _hex(v['plaintext'])),
        );
        expect(_toHex(frame), v['frame'], reason: 'counter $counter');
      }
      for (final v in (_vectors['device_to_client']! as List).cast<Map>()) {
        final frame = parseSecureFrame(_hex(v['frame']))! as TransportFrame;
        expect(frame.counter, v['counter']);
        expect(
          keys.receive.decrypt(frame.counter, frame.ciphertext),
          _hex(v['plaintext']),
        );
        // The session accepts the tag (the vector's plaintext isn't a
        // DeviceToApp, so it may still drop the message), then refuses a
        // replay.
        final opened = session.open(frame);
        if (opened is SecureDropped) {
          expect(opened.reason, 'not a DeviceToApp');
        }
        expect(
          (session.open(frame) as SecureDropped).reason,
          'replayed or outside the window',
        );
      }
    });

    test('the session seals the first client frame like the vector', () {
      final session = start().finish(
        parseSecureFrame(_hex(_vectors['handshake_response_frame']))!
            as HandshakeResponseFrame,
      );
      // An empty keepalive at counter 0 has the same layout as the vectors.
      final keepalive = session.sealKeepalive();
      expect(keepalive.sublist(0, 13), [
        kSecureFrameTypeTransport,
        ..._hex(_vectors['session_id']),
        ...List.filled(8, 0),
      ]);
      expect(keepalive, hasLength(13 + kNoiseTagBytes));
    });

    test('the unknown session frame', () {
      final frame = parseSecureFrame(_hex(_vectors['unknown_session_frame']));
      expect(frame, isA<UnknownSessionFrame>());
      expect(frame!.sessionId, sessionId);
    });

    test('a response from another device key fails', () {
      final other = PinnedDeviceIdentity(
        publicKey: x25519PublicKey(_key(0x90)),
        keyId: device.keyId,
      );
      final handshake = SecureHandshake.start(
        clientPrivateKey: _hex(_vectors['client_static_private']),
        device: other,
        sessionId: sessionId,
        ephemeralPrivateKey: _hex(_vectors['client_ephemeral_private']),
      );
      expect(
        () => handshake.finish(
          parseSecureFrame(_hex(_vectors['handshake_response_frame']))!
              as HandshakeResponseFrame,
        ),
        throwsA(isA<NoiseException>()),
      );
    });
  });

  group('frames', () {
    test('malformed frames are dropped', () {
      expect(parseSecureFrame([]), isNull);
      expect(parseSecureFrame([3, 0, 0, 0]), isNull);
      expect(parseSecureFrame([9, 0, 0, 0, 1]), isNull);
      expect(
        parseSecureFrame([kSecureFrameTypeUnknownSession, 0, 0, 0, 1, 0]),
        isNull,
      );
      // A transport frame shorter than counter + tag.
      expect(parseSecureFrame([3, 0, 0, 0, 1, ...List.filled(20, 0)]), isNull);
      // The client never takes a handshake init.
      expect(parseSecureFrame([1, 0, 0, 0, 1, ...List.filled(96, 0)]), isNull);
    });

    test('a transport frame over the plaintext limit is dropped', () {
      final ok = encodeTransport(
        1,
        0,
        List.filled(kSecureChannelMaxPlaintextBytes + kNoiseTagBytes, 0),
      );
      expect(parseSecureFrame(ok), isA<TransportFrame>());
      final tooLong = encodeTransport(
        1,
        0,
        List.filled(kSecureChannelMaxPlaintextBytes + kNoiseTagBytes + 1, 0),
      );
      expect(parseSecureFrame(tooLong), isNull);
    });

    test('stream framing splits and joins across chunks', () {
      final a = Uint8List.fromList([1, 2, 3]);
      final b = Uint8List.fromList(List.filled(300, 7));
      final stream = [...encodeStreamFrame(a), ...encodeStreamFrame(b)];
      expect(stream.sublist(0, 2), [0, 3]);
      final decoder = StreamFrameDecoder();
      final out = <Uint8List>[];
      for (var i = 0; i < stream.length; i += 5) {
        out.addAll(
          decoder.add(
            stream.sublist(i, i + 5 > stream.length ? stream.length : i + 5),
          ),
        );
      }
      expect(out, [a, b]);
      expect(decoder.add(encodeStreamFrame(const [])), [Uint8List(0)]);
    });
  });

  group('replay window', () {
    test('accepts new counters, in order or not, once each', () {
      final window = ReplayWindow();
      for (final c in [0, 1, 5, 3]) {
        expect(window.mayAccept(c), isTrue, reason: '$c');
        window.accept(c);
      }
      for (final c in [0, 1, 5, 3]) {
        expect(window.mayAccept(c), isFalse, reason: 'replayed $c');
      }
      expect(window.mayAccept(2), isTrue);
      expect(window.mayAccept(4), isTrue);
    });

    test('drops counters outside the window', () {
      final window = ReplayWindow()..accept(100);
      expect(window.mayAccept(100 - kSecureChannelReplayWindow), isFalse);
      expect(window.mayAccept(100 - kSecureChannelReplayWindow + 1), isTrue);
      expect(window.mayAccept(1000), isTrue);
    });
  });

  group('SecureChannel', () {
    late FakeSecureDevice device;
    late ClientKey clientKey;
    late PinnedDeviceIdentity identity;
    late _Clock clock;

    setUp(() async {
      final clientPrivate = _key(0x20);
      clientKey = ClientKey(
        privateKey: clientPrivate,
        publicKey: x25519PublicKey(clientPrivate),
      );
      device = FakeSecureDevice(
        staticPrivate: _key(0),
        keyId: _vectors['device_key_id']! as String,
        enrolledClients: [clientKey.publicKey],
      );
      identity = PinnedDeviceIdentity(
        publicKey: device.staticPublic,
        keyId: device.keyId,
      );
      clock = _Clock();
    });

    tearDown(() => device.dispose());

    SecureChannel channel({PinnedDeviceIdentity? pinned}) {
      final c = SecureChannel(
        pipe: device,
        clientKey: clientKey,
        device: pinned ?? identity,
        handshakeTimeout: const Duration(milliseconds: 50),
        clock: clock.call,
      );
      addTearDown(c.dispose);
      return c;
    }

    AppToDevice command(int id) => AppToDevice(messageId: Int64(id));

    test('handshakes on first use and carries messages both ways', () async {
      final c = channel();
      final answers = <DeviceToApp>[];
      c.messages.listen(answers.add);
      await c.send(command(7));
      await _settle();
      expect(device.handshakes, 1);
      expect(device.received.single.messageId, Int64(7));
      expect(answers.single.commandResponse.messageId, Int64(7));

      await c.send(command(8));
      await _settle();
      expect(device.handshakes, 1);
      expect(answers.last.commandResponse.messageId, Int64(8));
    });

    test('drops a replayed or duplicated frame', () async {
      final c = channel();
      final answers = <DeviceToApp>[];
      c.messages.listen(answers.add);
      await c.connect();
      final frames = <Uint8List>[];
      final sub = device.frames.listen(frames.add);
      device.push(c.session!.sessionId, DeviceToApp(platformId: 1));
      await _settle();
      await sub.cancel();
      expect(answers, hasLength(1));

      device.inject(frames.single); // QoS 1 duplicate, or a replay.
      await _settle();
      expect(answers, hasLength(1));
    });

    test('drops a frame with a forged tag', () async {
      final c = channel();
      final answers = <DeviceToApp>[];
      c.messages.listen(answers.add);
      await c.connect();
      final forged = encodeTransport(
        c.session!.sessionId,
        0,
        List.filled(20 + kNoiseTagBytes, 1),
      );
      device.inject(forged);
      await _settle();
      expect(answers, isEmpty);
    });

    test('times out when the device does not answer (unknown key)', () async {
      device.answering = false;
      final c = channel();
      await expectLater(
        c.send(command(1)),
        throwsA(isA<SecureHandshakeTimeoutException>()),
      );
      expect(
        const SecureHandshakeTimeoutException().toString(),
        contains('Bluetooth'),
      );
    });

    test('times out with a removed client key', () async {
      device.enrolledClients.clear();
      final c = channel();
      await expectLater(
        c.connect(),
        throwsA(isA<SecureHandshakeTimeoutException>()),
      );
    });

    test('times out with the wrong pinned device key', () async {
      final c = channel(
        pinned: PinnedDeviceIdentity(
          publicKey: x25519PublicKey(_key(0x90)),
          keyId: identity.keyId,
        ),
      );
      await expectLater(
        c.connect(),
        throwsA(isA<SecureHandshakeTimeoutException>()),
      );
    });

    test('handshakes again after the session idled out', () async {
      final c = channel();
      await c.send(command(1));
      final first = c.session!.sessionId;
      clock.advance(const Duration(seconds: kSecureChannelIdleTimeoutSeconds));
      expect(c.session!.isExpired, isTrue);
      await c.send(command(2));
      await _settle();
      expect(device.handshakes, 2);
      expect(c.session!.sessionId, isNot(first));
      expect(device.received.map((m) => m.messageId.toInt()), [1, 2]);
    });

    test('handshakes again before the lifetime ends, keeping the old '
        'session meanwhile', () async {
      final c = channel();
      final answers = <DeviceToApp>[];
      c.messages.listen(answers.add);
      await c.send(command(1));
      final first = c.session!.sessionId;
      // Keep it from idling until the lifetime threshold. The keepalive past
      // it goes on the old session and starts the next one.
      final threshold = Duration(
        seconds: (kSecureChannelMaxSessionSeconds * kSecureRehandshakeAt)
            .ceil(),
      );
      var age = Duration.zero;
      while (age < threshold) {
        expect(device.handshakes, 1);
        clock.advance(const Duration(seconds: 200));
        age += const Duration(seconds: 200);
        await c.sendKeepalive();
      }
      await c.send(command(2));
      await _settle();
      expect(device.handshakes, 2);
      expect(c.session!.sessionId, isNot(first));
      // A late frame on the old session is still read.
      device.push(first, DeviceToApp(platformId: 9));
      await _settle();
      expect(answers.last.platformId, 9);
    });

    test('handshakes again when the device lost the session', () async {
      final c = channel();
      await c.send(command(1));
      final first = c.session!.sessionId;
      device.restart();
      await c.send(command(2)); // Answered with "unknown session".
      await _settle();
      expect(device.handshakes, 2);
      expect(c.session!.sessionId, isNot(first));
      await c.send(command(3));
      await _settle();
      expect(device.received.map((m) => m.messageId.toInt()), [1, 3]);
    });

    test('ignores an unknown session frame for another session', () async {
      final c = channel();
      await c.connect();
      device.inject(
        Uint8List.fromList([
          kSecureFrameTypeUnknownSession,
          ...FakeSecureDevice.sessionIdBytes(c.session!.sessionId ^ 1),
        ]),
      );
      await _settle();
      expect(device.handshakes, 1);
    });

    test('fails once disposed', () async {
      final c = channel();
      await c.dispose();
      await expectLater(
        c.send(command(1)),
        throwsA(isA<SecureChannelClosedException>()),
      );
    });
  });
}
