/// The app's client key for the secure channel (see the contracts'
/// `docs/secure-channel.md`): one X25519 key pair per app install, made on
/// first use and kept in secure storage. Its public key is enrolled with each
/// vehicle over Bluetooth once the phone is validated in the car.
///
/// Pure Dart, without Flutter, so it can be used from a background isolate.
library;

import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Where secrets are kept: Android Keystore-backed storage in the app
/// ([FlutterSecretStore]), a map in tests. Never `SharedPreferences`.
abstract interface class SecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// The app's X25519 static key pair.
class ClientKey {
  const ClientKey({required this.privateKey, required this.publicKey});

  /// The 32-byte private key. Never leaves the phone.
  final List<int> privateKey;

  /// The 32-byte public key, enrolled with the device.
  final List<int> publicKey;
}

/// Loads the app's client key, making it on first use.
class ClientKeyStore {
  ClientKeyStore(this._store);

  /// The key under which the private key is stored, base64.
  static const storageKey = 'secure_channel_client_key';

  final SecretStore _store;
  Future<ClientKey>? _key;

  /// The client key, made and stored on first use. A stored key that can't be
  /// read is replaced: the vehicles then get the new one enrolled.
  Future<ClientKey> load() => _key ??= _loadOrCreate().catchError((Object e) {
    _key = null;
    throw e;
  });

  Future<ClientKey> _loadOrCreate() async {
    final algorithm = X25519();
    final stored = await _store.read(storageKey);
    if (stored != null) {
      try {
        final seed = base64Decode(stored);
        if (seed.length == 32) return await _fromSeed(algorithm, seed);
      } on FormatException {
        // Replaced below.
      }
    }
    final keyPair = await algorithm.newKeyPair();
    final seed = await keyPair.extractPrivateKeyBytes();
    await _store.write(storageKey, base64Encode(seed));
    return _fromSeed(algorithm, seed);
  }

  static Future<ClientKey> _fromSeed(X25519 algorithm, List<int> seed) async {
    final keyPair = await algorithm.newKeyPairFromSeed(seed);
    final publicKey = await keyPair.extractPublicKey();
    return ClientKey(
      privateKey: List.unmodifiable(seed),
      publicKey: List.unmodifiable(publicKey.bytes),
    );
  }
}
