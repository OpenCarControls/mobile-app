/// The client side of the secure channel (contracts `docs/secure-channel.md`):
/// a handshake, the session it gives, and [SecureChannel], which keeps a
/// session up over any transport that moves frames. Pure Dart, without
/// Flutter, so it can run in a background isolate.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/noise_ik.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/secure/secure_frames.dart';

/// The current time; replaced in tests.
typedef SecureClock = DateTime Function();

/// The share of a session's lifetime or message count after which the client
/// handshakes again, so the new session is up before the device ends the old
/// one.
const kSecureRehandshakeAt = 0.9;

/// One handshake in flight: [initFrame] goes to the device, and [finish] reads
/// its answer.
class SecureHandshake {
  SecureHandshake._(this.sessionId, this.initFrame, this._initiator);

  /// Starts a handshake with [device] using the client's static private key
  /// [clientPrivateKey]. The session ID and ephemeral key are random unless
  /// given (the test vectors).
  factory SecureHandshake.start({
    required List<int> clientPrivateKey,
    required PinnedDeviceIdentity device,
    Random? random,
    int? sessionId,
    List<int>? ephemeralPrivateKey,
  }) {
    final rng = random ?? Random.secure();
    final id = sessionId ?? rng.nextInt(1 << 32);
    final ephemeral =
        ephemeralPrivateKey ?? List<int>.generate(32, (_) => rng.nextInt(256));
    final (initiator, message1) = NoiseIkInitiator.start(
      prologue: secureChannelPrologue(device.keyId),
      clientStatic: clientPrivateKey,
      clientEphemeral: ephemeral,
      deviceStatic: device.publicKey,
    );
    return SecureHandshake._(id, encodeHandshakeInit(id, message1), initiator);
  }

  /// The session ID the client picked for this handshake.
  final int sessionId;

  /// The handshake init frame to send.
  final Uint8List initFrame;

  final NoiseIkInitiator _initiator;

  /// The session [response] opens. Throws [NoiseException] when it isn't the
  /// device's answer to [initFrame].
  SecureSession finish(HandshakeResponseFrame response, {SecureClock? clock}) {
    if (response.sessionId != sessionId) {
      throw const NoiseException('response for another session');
    }
    final keys = _initiator.finish(response.message);
    return SecureSession._(sessionId, keys, clock ?? DateTime.now);
  }
}

/// What [SecureSession.open] found in a transport frame.
sealed class SecureIncoming {
  const SecureIncoming();
}

/// A message from the device.
class SecureMessage extends SecureIncoming {
  const SecureMessage(this.message);
  final DeviceToApp message;
}

/// An empty frame: a keepalive, which carries no message.
class SecureKeepalive extends SecureIncoming {
  const SecureKeepalive();
}

/// A frame to drop without an answer: a replay, a counter outside the window,
/// a tag that doesn't verify, a message that doesn't decode, or a session
/// that has ended.
class SecureDropped extends SecureIncoming {
  const SecureDropped(this.reason);
  final String reason;
}

/// An established session: seals messages to the device and opens its
/// answers. It ends after `idle_timeout_seconds` without a valid frame either
/// way, `max_session_seconds` after the handshake, or `max_session_messages`
/// frames in one direction; [shouldRehandshake] says when to start the next
/// one.
class SecureSession {
  SecureSession._(this.sessionId, NoiseTransportKeys keys, this._clock)
    : _send = keys.send,
      _receive = keys.receive,
      handshakeHash = keys.handshakeHash,
      _started = _clock(),
      _lastActivity = _clock();

  final int sessionId;

  /// The Noise handshake hash, the same on the device.
  final Uint8List handshakeHash;

  final NoiseCipher _send;
  final NoiseCipher _receive;
  final SecureClock _clock;
  final DateTime _started;
  DateTime _lastActivity;
  final _window = ReplayWindow();
  int _sent = 0;
  int _received = 0;

  /// Frames sealed so far.
  int get sentCount => _sent;

  /// Whether the device has ended, or is about to end, this session.
  bool get isExpired {
    final now = _clock();
    return now.difference(_lastActivity).inSeconds >=
            kSecureChannelIdleTimeoutSeconds ||
        now.difference(_started).inSeconds >= kSecureChannelMaxSessionSeconds ||
        _sent >= kSecureChannelMaxSessionMessages ||
        _received >= kSecureChannelMaxSessionMessages;
  }

  /// Whether the client should handshake again, keeping this session until
  /// the new one is up: past [kSecureRehandshakeAt] of the lifetime or of the
  /// message count, or expired.
  bool get shouldRehandshake {
    final age = _clock().difference(_started).inSeconds;
    final maxMessages =
        (kSecureChannelMaxSessionMessages * kSecureRehandshakeAt).floor();
    return isExpired ||
        age >= kSecureChannelMaxSessionSeconds * kSecureRehandshakeAt ||
        _sent >= maxMessages ||
        _received >= maxMessages;
  }

  /// A transport frame carrying [message].
  Uint8List seal(AppToDevice message) => _seal(message.writeToBuffer());

  /// An empty transport frame, which keeps the session from idling.
  Uint8List sealKeepalive() => _seal(const []);

  Uint8List _seal(List<int> plaintext) {
    if (plaintext.length > kSecureChannelMaxPlaintextBytes) {
      throw ArgumentError.value(
        plaintext.length,
        'message',
        'longer than $kSecureChannelMaxPlaintextBytes bytes',
      );
    }
    if (isExpired) throw StateError('the session has ended');
    final counter = _sent++;
    _lastActivity = _clock();
    return encodeTransport(
      sessionId,
      counter,
      _send.encrypt(counter, plaintext),
    );
  }

  /// What [frame], received for this session, carries.
  SecureIncoming open(TransportFrame frame) {
    if (frame.sessionId != sessionId) {
      return const SecureDropped('another session');
    }
    if (isExpired) return const SecureDropped('session ended');
    if (!_window.mayAccept(frame.counter)) {
      return const SecureDropped('replayed or outside the window');
    }
    final Uint8List plaintext;
    try {
      plaintext = _receive.decrypt(frame.counter, frame.ciphertext);
    } on NoiseException {
      return const SecureDropped('authentication failed');
    }
    _window.accept(frame.counter);
    _received++;
    _lastActivity = _clock();
    if (plaintext.isEmpty) return const SecureKeepalive();
    try {
      return SecureMessage(DeviceToApp.fromBuffer(plaintext));
    } on Exception {
      return const SecureDropped('not a DeviceToApp');
    }
  }
}

/// Moves frames between the app and the device: one frame per message on a
/// message transport (MQTT), length-prefixed on a stream ([encodeStreamFrame],
/// [StreamFrameDecoder]).
abstract interface class SecureFramePipe {
  /// The frames received from the device.
  Stream<Uint8List> get frames;

  /// Sends [frame] to the device.
  Future<void> send(Uint8List frame);
}

/// The device didn't answer the handshake within `handshake_timeout_ms`. It
/// stays silent for a client key it doesn't know: this phone was removed, or
/// the device was erased. Connecting over Bluetooth enrolls the key again.
class SecureHandshakeTimeoutException implements Exception {
  const SecureHandshakeTimeoutException();

  @override
  String toString() =>
      "The device didn't answer. Connect to it over Bluetooth to set up "
      'remote access again.';
}

/// The channel was disposed.
class SecureChannelClosedException implements Exception {
  const SecureChannelClosedException();

  @override
  String toString() => 'The secure channel is closed.';
}

/// Keeps a secure session with one device over [SecureFramePipe]: handshakes
/// on first use, after the session ended or when the device no longer knows
/// it, and ahead of the lifetime and message limits, keeping the old session
/// until the new one is up. Messages from either session come out of
/// [messages].
class SecureChannel {
  SecureChannel({
    required SecureFramePipe pipe,
    required ClientKey clientKey,
    required PinnedDeviceIdentity device,
    Duration handshakeTimeout = const Duration(
      milliseconds: kSecureChannelHandshakeTimeoutMs,
    ),
    SecureClock? clock,
    Random? random,
  }) : _pipe = pipe,
       _clientKey = clientKey,
       _device = device,
       _handshakeTimeout = handshakeTimeout,
       _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure() {
    _subscription = pipe.frames.listen(_onFrame);
  }

  final SecureFramePipe _pipe;
  final ClientKey _clientKey;
  final PinnedDeviceIdentity _device;
  final Duration _handshakeTimeout;
  final SecureClock _clock;
  final Random _random;
  late final StreamSubscription<Uint8List> _subscription;
  final _messages = StreamController<DeviceToApp>.broadcast();

  SecureSession? _current;
  SecureSession? _previous;
  SecureHandshake? _pending;
  Completer<SecureSession>? _pendingResult;
  bool _closed = false;

  /// Messages from the device, from every session.
  Stream<DeviceToApp> get messages => _messages.stream;

  /// The session in use, if one is up.
  SecureSession? get session => _current;

  /// Makes sure a session is up, handshaking if needed. Throws
  /// [SecureHandshakeTimeoutException] when the device doesn't answer.
  Future<void> connect() async {
    await _usableSession();
  }

  /// Sends [message] to the device on the current session.
  Future<void> send(AppToDevice message) async {
    final session = await _usableSession();
    await _pipe.send(session.seal(message));
    _maybeRehandshake(session);
  }

  /// Sends a keepalive, so the session doesn't idle out.
  Future<void> sendKeepalive() async {
    final session = await _usableSession();
    await _pipe.send(session.sealKeepalive());
    _maybeRehandshake(session);
  }

  /// Stops listening to the pipe. Pending and later calls fail with
  /// [SecureChannelClosedException].
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _pendingResult?.completeError(const SecureChannelClosedException());
    _pendingResult?.future.ignore();
    _pending = null;
    _pendingResult = null;
    await _subscription.cancel();
    await _messages.close();
  }

  Future<SecureSession> _usableSession() async {
    if (_closed) throw const SecureChannelClosedException();
    final current = _current;
    if (current != null && !current.isExpired) return current;
    return _handshake();
  }

  void _maybeRehandshake(SecureSession session) {
    if (session == _current && session.shouldRehandshake) {
      // The old session carries on meanwhile; a failure leaves it in use.
      _handshake().ignore();
    }
  }

  /// The in-flight handshake's result, or a new handshake.
  Future<SecureSession> _handshake() {
    final inFlight = _pendingResult;
    if (inFlight != null) return inFlight.future;
    final handshake = SecureHandshake.start(
      clientPrivateKey: _clientKey.privateKey,
      device: _device,
      random: _random,
    );
    final result = Completer<SecureSession>();
    _pending = handshake;
    _pendingResult = result;
    final timer = Timer(_handshakeTimeout, () {
      if (_pendingResult != result) return;
      _pending = null;
      _pendingResult = null;
      result.completeError(const SecureHandshakeTimeoutException());
    });
    _pipe.send(handshake.initFrame).catchError((Object error) {
      if (_pendingResult != result) return;
      timer.cancel();
      _pending = null;
      _pendingResult = null;
      result.completeError(error);
    });
    return result.future.whenComplete(timer.cancel);
  }

  void _onFrame(Uint8List bytes) {
    if (_closed) return;
    switch (parseSecureFrame(bytes)) {
      case HandshakeResponseFrame frame:
        _onHandshakeResponse(frame);
      case TransportFrame frame:
        final session = [_current, _previous].firstWhere(
          (s) => s?.sessionId == frame.sessionId,
          orElse: () => null,
        );
        if (session == null) return;
        if (session.open(frame) case SecureMessage(:final message)) {
          _messages.add(message);
        }
      case UnknownSessionFrame frame:
        // Only a hint, not authenticated: handshake again, keeping the
        // current session until the new one is up.
        if (frame.sessionId == _current?.sessionId) _handshake().ignore();
      case HandshakeInitFrame() || null:
        return;
    }
  }

  void _onHandshakeResponse(HandshakeResponseFrame frame) {
    final handshake = _pending;
    final result = _pendingResult;
    if (handshake == null || result == null) return;
    if (frame.sessionId != handshake.sessionId) return;
    final SecureSession session;
    try {
      session = handshake.finish(frame, clock: _clock);
    } on NoiseException {
      // Not the device's answer (another device's key, a forged frame): drop
      // it and keep waiting until the timeout.
      return;
    }
    _pending = null;
    _pendingResult = null;
    _previous = _current;
    _current = session;
    result.complete(session);
  }
}
