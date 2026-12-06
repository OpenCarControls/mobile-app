import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:open_car_app/secure/client_key.dart';

/// [SecretStore] on `flutter_secure_storage`: on Android, values encrypted by a
/// key in the Android Keystore. X25519 isn't a Keystore key type, so the client
/// key is stored encrypted rather than held by the Keystore itself.
class FlutterSecretStore implements SecretStore {
  const FlutterSecretStore([this._storage = const FlutterSecureStorage()]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}
