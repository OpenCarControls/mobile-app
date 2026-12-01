/// The device's identity for the secure channel: its X25519 static public key
/// and key ID, which the app pins per paired vehicle (see the contracts'
/// `docs/secure-channel.md`). Pure Dart.
library;

import 'package:cryptography/cryptography.dart';

import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';

/// Bytes of the device key ID, before hex (`secure_channel.key_id_bytes`).
const kDeviceKeyIdBytes = 10;

/// The device key ID of [publicKey]: the lowercase hex of the first
/// [kDeviceKeyIdBytes] bytes of its BLAKE2s-256 hash.
Future<String> deviceKeyIdOf(List<int> publicKey) async {
  final hash = await Blake2s().hash(publicKey);
  return hash.bytes
      .take(kDeviceKeyIdBytes)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

/// A device identity the app pins, or one a device reported.
class PinnedDeviceIdentity {
  const PinnedDeviceIdentity({required this.publicKey, required this.keyId});

  /// The device's 32-byte X25519 public key.
  final List<int> publicKey;

  /// The device key ID, as the device reported it.
  final String keyId;

  /// The identity a device reported, or null when it isn't a well-formed one:
  /// a 32-byte key whose key ID matches it.
  static Future<PinnedDeviceIdentity?> fromReport(
    DeviceIdentity identity,
  ) async {
    if (identity.publicKey.length != 32) return null;
    final keyId = await deviceKeyIdOf(identity.publicKey);
    if (keyId != identity.keyId) return null;
    return PinnedDeviceIdentity(
      publicKey: List.unmodifiable(identity.publicKey),
      keyId: keyId,
    );
  }

  bool sameKeyAs(PinnedDeviceIdentity other) =>
      sameBytes(publicKey, other.publicKey);
}

/// Whether [a] and [b] hold the same bytes.
bool sameBytes(List<int>? a, List<int>? b) {
  if (a == null || b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
