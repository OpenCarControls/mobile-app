/// The initiator side of `Noise_IK_25519_ChaChaPoly_BLAKE2s` (Noise
/// specification revision 34), as the secure channel uses it: the client
/// starts, both handshake payloads are empty, transport messages use empty
/// associated data and explicit nonces. See the contracts'
/// `docs/secure-channel.md`.
///
/// Pure Dart and synchronous, on the `cryptography` package's Dart
/// implementations, so it runs the same in tests, the app and a background
/// isolate.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'package:open_car_app/secure/secure_channel_constants.g.dart';

const _dhLen = 32;
const _hashLen = 32;
const _blockLen = 64;
const _tagLen = 16;

/// Length of the Noise handshake message 1 (`e, es, s, ss`, empty payload).
const kNoiseMessage1Bytes = _dhLen + (_dhLen + _tagLen) + _tagLen;

/// Length of the Noise handshake message 2 (`e, ee, se`, empty payload).
const kNoiseMessage2Bytes = _dhLen + _tagLen;

/// Length of the authentication tag on each transport message.
const kNoiseTagBytes = _tagLen;

/// A handshake or transport message that isn't valid: wrong length, a tag
/// that doesn't verify, or a key that gives no shared secret.
class NoiseException implements Exception {
  const NoiseException(this.message);
  final String message;

  @override
  String toString() => 'NoiseException: $message';
}

final _blake2s = const DartBlake2s();
final _x25519 = const DartX25519();
final _aead = const DartChacha20.poly1305Aead();

Uint8List _hash(List<int> data) =>
    Uint8List.fromList(_blake2s.hashSync(data).bytes);

Uint8List _hmac(List<int> key, List<int> data) {
  final block = Uint8List(_blockLen)..setAll(0, key);
  final inner = BytesBuilder(copy: false)
    ..add([for (final b in block) b ^ 0x36])
    ..add(data);
  final outer = BytesBuilder(copy: false)
    ..add([for (final b in block) b ^ 0x5c])
    ..add(_hash(inner.takeBytes()));
  return _hash(outer.takeBytes());
}

/// Noise `HKDF` with two outputs.
(Uint8List, Uint8List) _hkdf(List<int> chainingKey, List<int> ikm) {
  final temp = _hmac(chainingKey, ikm);
  final out1 = _hmac(temp, const [1]);
  final out2 = _hmac(temp, [...out1, 2]);
  return (out1, out2);
}

/// The X25519 public key of [privateKey] (32 bytes, clamped as X25519 does).
Uint8List x25519PublicKey(List<int> privateKey) =>
    _dh(privateKey, [9, ...List.filled(31, 0)], checkContributory: false);

/// X25519 of [privateKey] and [publicKey]. Throws [NoiseException] for a
/// low-order public key, which gives no shared secret.
Uint8List x25519(List<int> privateKey, List<int> publicKey) =>
    _dh(privateKey, publicKey);

Uint8List _dh(
  List<int> privateKey,
  List<int> publicKey, {
  bool checkContributory = true,
}) {
  if (privateKey.length != _dhLen || publicKey.length != _dhLen) {
    throw const NoiseException('X25519 keys are 32 bytes');
  }
  final shared = _x25519.sharedSecretSync(
    keyPairData: SimpleKeyPairData(
      privateKey,
      // Not used by the computation.
      publicKey: SimplePublicKey(publicKey, type: KeyPairType.x25519),
      type: KeyPairType.x25519,
    ),
    remotePublicKey: SimplePublicKey(publicKey, type: KeyPairType.x25519),
  );
  final bytes = Uint8List.fromList((shared as SecretKeyData).bytes);
  // A low-order public key gives an all-zero secret: refuse it, like the
  // device does.
  if (checkContributory && bytes.every((b) => b == 0)) {
    throw const NoiseException('non-contributory key');
  }
  return bytes;
}

/// The ChaCha20-Poly1305 nonce for Noise counter [n]: 4 zero bytes, then [n]
/// as a 64-bit little-endian integer.
Uint8List _nonce(int n) {
  final nonce = Uint8List(12);
  ByteData.sublistView(nonce).setUint64(4, n, Endian.little);
  return nonce;
}

/// One direction of a Noise session: a key, with the nonce given by the
/// caller (the frame's explicit counter).
class NoiseCipher {
  NoiseCipher(List<int> key) : _key = SecretKeyData(List.unmodifiable(key));

  final SecretKeyData _key;

  /// [plaintext] encrypted with nonce [n], followed by its 16-byte tag.
  Uint8List encrypt(int n, List<int> plaintext, [List<int> ad = const []]) {
    final box = _aead.encryptSync(
      plaintext,
      secretKey: _key,
      nonce: _nonce(n),
      aad: ad,
    );
    return Uint8List.fromList([...box.cipherText, ...box.mac.bytes]);
  }

  /// The plaintext of [ciphertext] (with its tag) under nonce [n]. Throws
  /// [NoiseException] when the tag doesn't verify.
  Uint8List decrypt(int n, List<int> ciphertext, [List<int> ad = const []]) {
    if (ciphertext.length < _tagLen) {
      throw const NoiseException('ciphertext shorter than its tag');
    }
    final split = ciphertext.length - _tagLen;
    try {
      return Uint8List.fromList(
        _aead.decryptSync(
          SecretBox(
            ciphertext.sublist(0, split),
            nonce: _nonce(n),
            mac: Mac(ciphertext.sublist(split)),
          ),
          secretKey: _key,
          aad: ad,
        ),
      );
    } on SecretBoxAuthenticationError {
      throw const NoiseException('authentication failed');
    }
  }
}

/// Noise `SymmetricState`, with its `CipherState` folded in. Public so tests
/// can build the device's side of the handshake.
class NoiseSymmetricState {
  NoiseSymmetricState(String protocolName) {
    final name = ascii.encode(protocolName);
    _h = name.length <= _hashLen
        ? (Uint8List(_hashLen)..setAll(0, name))
        : _hash(name);
    _ck = Uint8List.fromList(_h);
  }

  late Uint8List _ck;
  late Uint8List _h;
  NoiseCipher? _cipher;
  int _n = 0;

  void mixHash(List<int> data) => _h = _hash([..._h, ...data]);

  void mixKey(List<int> ikm) {
    final (ck, key) = _hkdf(_ck, ikm);
    _ck = ck;
    _cipher = NoiseCipher(key);
    _n = 0;
  }

  Uint8List encryptAndHash(List<int> plaintext) {
    final cipher = _cipher;
    final out = cipher == null
        ? Uint8List.fromList(plaintext)
        : cipher.encrypt(_n++, plaintext, _h);
    mixHash(out);
    return out;
  }

  Uint8List decryptAndHash(List<int> ciphertext) {
    final cipher = _cipher;
    final out = cipher == null
        ? Uint8List.fromList(ciphertext)
        : cipher.decrypt(_n++, ciphertext, _h);
    mixHash(ciphertext);
    return out;
  }

  /// The handshake hash `h`.
  Uint8List get handshakeHash => Uint8List.fromList(_h);

  (NoiseCipher, NoiseCipher) split() {
    final (k1, k2) = _hkdf(_ck, const []);
    return (NoiseCipher(k1), NoiseCipher(k2));
  }
}

/// The keys of a finished handshake.
class NoiseTransportKeys {
  const NoiseTransportKeys({
    required this.send,
    required this.receive,
    required this.handshakeHash,
  });

  /// Encrypts client → device.
  final NoiseCipher send;

  /// Decrypts device → client.
  final NoiseCipher receive;

  /// The handshake hash `h`, the same on both sides.
  final Uint8List handshakeHash;
}

/// The secure channel's prologue for the device with [deviceKeyId]: the
/// `prologue_label`, a 0x00 byte, then the key ID in ASCII.
Uint8List secureChannelPrologue(String deviceKeyId) => Uint8List.fromList([
  ...ascii.encode(kSecureChannelPrologueLabel),
  0,
  ...ascii.encode(deviceKeyId),
]);

/// The client side of one IK handshake. [start] writes message 1, [finish]
/// reads message 2 and gives the transport keys. Single use.
class NoiseIkInitiator {
  NoiseIkInitiator._(this._state, this._staticPrivate, this._ephemeralPrivate);

  final NoiseSymmetricState _state;
  final List<int> _staticPrivate;
  final List<int> _ephemeralPrivate;
  bool _finished = false;

  /// Starts a handshake with the device whose static public key is
  /// [deviceStatic], from the client's static private key [clientStatic] and
  /// a fresh ephemeral private key [clientEphemeral] (random, except in the
  /// test vectors). Returns the initiator and message 1.
  static (NoiseIkInitiator, Uint8List) start({
    required List<int> prologue,
    required List<int> clientStatic,
    required List<int> clientEphemeral,
    required List<int> deviceStatic,
  }) {
    if (deviceStatic.length != _dhLen) {
      throw const NoiseException('the device key is 32 bytes');
    }
    final state = NoiseSymmetricState(kSecureChannelProtocol)
      ..mixHash(prologue)
      // Pre-message: <- s
      ..mixHash(deviceStatic);
    final initiator = NoiseIkInitiator._(state, clientStatic, clientEphemeral);
    final out = BytesBuilder(copy: false);
    // -> e
    final ephemeralPublic = x25519PublicKey(clientEphemeral);
    state.mixHash(ephemeralPublic);
    out.add(ephemeralPublic);
    // es
    state.mixKey(_dh(clientEphemeral, deviceStatic));
    // s
    out.add(state.encryptAndHash(x25519PublicKey(clientStatic)));
    // ss
    state.mixKey(_dh(clientStatic, deviceStatic));
    // Empty payload.
    out.add(state.encryptAndHash(const []));
    return (initiator, out.takeBytes());
  }

  /// Reads message 2 and returns the transport keys. Throws
  /// [NoiseException] when it isn't the device's answer to message 1.
  NoiseTransportKeys finish(List<int> message2) {
    if (_finished) throw StateError('handshake already finished');
    if (message2.length != kNoiseMessage2Bytes) {
      throw const NoiseException('message 2 has the wrong length');
    }
    final state = _state;
    // <- e
    final deviceEphemeral = message2.sublist(0, _dhLen);
    state.mixHash(deviceEphemeral);
    // ee
    state.mixKey(_dh(_ephemeralPrivate, deviceEphemeral));
    // se
    state.mixKey(_dh(_staticPrivate, deviceEphemeral));
    // Empty payload: only the tag.
    final payload = state.decryptAndHash(message2.sublist(_dhLen));
    if (payload.isNotEmpty) {
      throw const NoiseException('unexpected handshake payload');
    }
    _finished = true;
    final (send, receive) = state.split();
    return NoiseTransportKeys(
      send: send,
      receive: receive,
      handshakeHash: state.handshakeHash,
    );
  }
}
