import 'dart:async';
import 'dart:typed_data';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/secure/noise_ik.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/secure/secure_frames.dart';
import 'package:open_car_app/secure/secure_session.dart';

/// The device's side of the secure channel, enough to test the client: the
/// IK responder, its sessions, and an echo of each message as a
/// `CommandResponse` with the same `message_id`.
class FakeSecureDevice implements SecureFramePipe {
  FakeSecureDevice({
    required this.staticPrivate,
    required this.keyId,
    required this.enrolledClients,
  });

  final List<int> staticPrivate;
  final String keyId;

  /// The client static public keys the device answers.
  final List<List<int>> enrolledClients;

  /// Whether the device answers at all (false: like an unknown key).
  bool answering = true;

  /// Frames the client sent, in order.
  final sentByClient = <Uint8List>[];

  /// Messages the device decrypted.
  final received = <AppToDevice>[];

  final _sessions = <int, _DeviceSession>{};
  final _toClient = StreamController<Uint8List>.broadcast();
  int _ephemeralSeed = 1;

  List<int> get staticPublic => x25519PublicKey(staticPrivate);

  int get handshakes =>
      sentByClient.where((f) => f[0] == kSecureFrameTypeHandshakeInit).length;

  /// Forgets every session, like a restart.
  void restart() => _sessions.clear();

  /// Sends [message] to the client on [sessionId].
  void push(int sessionId, DeviceToApp message) {
    final session = _sessions[sessionId]!;
    _toClient.add(session.seal(sessionId, message.writeToBuffer()));
  }

  /// Sends raw bytes to the client.
  void inject(Uint8List frame) => _toClient.add(frame);

  @override
  Stream<Uint8List> get frames => _toClient.stream;

  @override
  Future<void> send(Uint8List frame) async {
    sentByClient.add(frame);
    if (!answering) return;
    final bytes = Uint8List.fromList(frame);
    final sessionId = ByteData.sublistView(bytes).getUint32(1);
    switch (bytes[0]) {
      case kSecureFrameTypeHandshakeInit:
        _respond(sessionId, bytes.sublist(5));
      case kSecureFrameTypeTransport:
        final session = _sessions[sessionId];
        if (session == null) {
          scheduleMicrotask(
            () => _toClient.add(
              Uint8List.fromList([
                kSecureFrameTypeUnknownSession,
                ...bytes.sublist(1, 5),
              ]),
            ),
          );
          return;
        }
        final counter = ByteData.sublistView(bytes).getUint64(5);
        final plaintext = session.receive.decrypt(counter, bytes.sublist(13));
        if (plaintext.isEmpty) return;
        final message = AppToDevice.fromBuffer(plaintext);
        received.add(message);
        final answer = DeviceToApp(
          commandResponse: CommandResponse(
            messageId: message.messageId,
            success: true,
          ),
        );
        scheduleMicrotask(
          () => _toClient.add(session.seal(sessionId, answer.writeToBuffer())),
        );
    }
  }

  void _respond(int sessionId, Uint8List message1) {
    final ephemeral = List<int>.generate(
      32,
      (i) => (i + _ephemeralSeed) & 0xff,
    );
    _ephemeralSeed++;
    final state = NoiseSymmetricState(kSecureChannelProtocol)
      ..mixHash(secureChannelPrologue(keyId))
      ..mixHash(staticPublic);
    final re = message1.sublist(0, 32);
    state
      ..mixHash(re)
      ..mixKey(x25519(staticPrivate, re));
    final Uint8List rs;
    try {
      rs = state.decryptAndHash(message1.sublist(32, 80));
      state.mixKey(x25519(staticPrivate, rs));
      state.decryptAndHash(message1.sublist(80));
    } on NoiseException {
      return; // Another device's key, or a wrong prologue: silent.
    }
    if (!enrolledClients.any((k) => _same(k, rs))) return; // Unknown: silent.
    final out = BytesBuilder();
    final e = x25519PublicKey(ephemeral);
    state.mixHash(e);
    out.add(e);
    state
      ..mixKey(x25519(ephemeral, re))
      ..mixKey(x25519(ephemeral, rs));
    out.add(state.encryptAndHash(const []));
    final (c1, c2) = state.split();
    _sessions[sessionId] = _DeviceSession(receive: c1, send: c2);
    final frame = Uint8List.fromList([
      kSecureFrameTypeHandshakeResponse,
      ...sessionIdBytes(sessionId),
      ...out.takeBytes(),
    ]);
    scheduleMicrotask(() => _toClient.add(frame));
  }

  static List<int> sessionIdBytes(int id) =>
      (ByteData(4)..setUint32(0, id)).buffer.asUint8List();

  static bool _same(List<int> a, List<int> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);

  void dispose() => _toClient.close();
}

class _DeviceSession {
  _DeviceSession({required this.receive, required this.send});
  final NoiseCipher receive;
  final NoiseCipher send;
  int sent = 0;

  Uint8List seal(int sessionId, List<int> plaintext) {
    final counter = sent++;
    return encodeTransport(
      sessionId,
      counter,
      send.encrypt(counter, plaintext),
    );
  }
}
