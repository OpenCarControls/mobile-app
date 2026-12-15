/// The sealed retained state (contracts `docs/sealed-state.md`): the device's
/// last basic state, encrypted with the state key that every enrolled phone
/// can fetch, kept by the broker as the retained message on the state topic.
/// The broker sees only ciphertext.
///
/// Pure Dart, without Flutter, so the background check can use it.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart' as pb;
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/transport/mqtt_relay_constants.g.dart';

const _headerBytes = 1 + kSealedStateEpochBytes;
const _minFrameBytes =
    _headerBytes + kSealedStateNonceBytes + kSealedStateTagBytes;

const _aead = DartXchacha20.poly1305Aead();

/// The device's state key and its epoch. A new one replaces it whenever a
/// phone is removed from the device.
class SealedStateKey {
  const SealedStateKey({required this.epoch, required this.key});

  final int epoch;

  /// The 32-byte XChaCha20-Poly1305 key.
  final List<int> key;

  /// The key in a `StateKey` system command result, or null when it isn't
  /// well formed.
  static SealedStateKey? fromProto(pb.StateKey proto) {
    if (proto.key.length != kSealedStateKeyBytes || proto.epoch == 0) {
      return null;
    }
    return SealedStateKey(
      epoch: proto.epoch,
      key: List.unmodifiable(proto.key),
    );
  }

  Map<String, Object?> toJson() => {'epoch': epoch, 'key': base64Encode(key)};

  static SealedStateKey? fromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final epoch = json['epoch'];
    final key = json['key'];
    if (epoch is! int || key is! String) return null;
    try {
      final bytes = base64Decode(key);
      if (bytes.length != kSealedStateKeyBytes) return null;
      return SealedStateKey(epoch: epoch, key: bytes);
    } on FormatException {
      return null;
    }
  }
}

/// The state key of each vehicle, in secure storage.
class StateKeyStore {
  const StateKeyStore(this._store);

  final SecretStore _store;

  static String _key(String vehicleStorageKey) =>
      'sealed_state_key_$vehicleStorageKey';

  Future<SealedStateKey?> load(String vehicleStorageKey) async {
    final raw = await _store.read(_key(vehicleStorageKey));
    if (raw == null) return null;
    try {
      return SealedStateKey.fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  Future<void> save(String vehicleStorageKey, SealedStateKey key) =>
      _store.write(_key(vehicleStorageKey), jsonEncode(key.toJson()));

  Future<void> delete(String vehicleStorageKey) =>
      _store.delete(_key(vehicleStorageKey));
}

/// The state topic of the device with [deviceKeyId].
String sealedStateTopic(String deviceKeyId) =>
    kMqttStateTopicTemplate.replaceAll('{device_key_id}', deviceKeyId);

/// The epoch of the state key a sealed state frame was sealed with, or null
/// when [frame] isn't one.
int? sealedStateEpoch(List<int> frame) {
  if (frame.length < _minFrameBytes ||
      frame[0] != kSecureFrameTypeSealedState) {
    return null;
  }
  return ByteData.sublistView(
    Uint8List.fromList(frame.sublist(1, 5)),
  ).getUint32(0);
}

/// Opens a sealed state frame of the device with [deviceKeyId]: its
/// plaintext, or null when it isn't one sealed with [key] for that device.
Future<Uint8List?> openSealedStateFrame(
  List<int> frame,
  SealedStateKey key,
  String deviceKeyId,
) async {
  if (sealedStateEpoch(frame) != key.epoch) return null;
  final nonceEnd = _headerBytes + kSealedStateNonceBytes;
  final tagStart = frame.length - kSealedStateTagBytes;
  if (tagStart - nonceEnd > kSealedStateMaxPlaintextBytes) return null;
  final box = SecretBox(
    frame.sublist(nonceEnd, tagStart),
    nonce: frame.sublist(_headerBytes, nonceEnd),
    mac: Mac(frame.sublist(tagStart)),
  );
  try {
    final plaintext = await _aead.decrypt(
      box,
      secretKey: SecretKey(key.key),
      aad: [...frame.sublist(0, _headerBytes), ...ascii.encode(deviceKeyId)],
    );
    return Uint8List.fromList(plaintext);
  } on SecretBoxAuthenticationError {
    return null;
  }
}

/// What reading a sealed state gave.
sealed class SealedStateRead {
  const SealedStateRead();
}

/// The device's state, and when the device took it.
class SealedStateOpened extends SealedStateRead {
  const SealedStateOpened(this.message, this.takenAt);

  /// The `DeviceToApp` the device sealed: a basic state update.
  final DeviceToApp message;

  /// The device's wall clock when it took the state.
  final DateTime takenAt;
}

/// Sealed with a state key the app doesn't have (none yet, or the device
/// rotated it): fetch the key from the device when it is reachable.
class SealedStateUnknownKey extends SealedStateRead {
  const SealedStateUnknownKey(this.epoch);

  final int epoch;
}

/// Not a sealed state of this device, damaged, without a time, or from the
/// future: ignored.
class SealedStateRejected extends SealedStateRead {
  const SealedStateRejected(this.reason);

  final String reason;

  @override
  String toString() => reason;
}

/// Reads a retained [frame] of the device with [deviceKeyId], with the state
/// key the app has for it ([key], null when none). A state more than
/// `max_clock_skew_seconds` ahead of [now] is rejected: a wrong device clock
/// must not keep newer states from replacing it.
Future<SealedStateRead> readSealedState(
  List<int> frame, {
  required SealedStateKey? key,
  required String deviceKeyId,
  required DateTime now,
}) async {
  final epoch = sealedStateEpoch(frame);
  if (epoch == null) return const SealedStateRejected('not a sealed state');
  if (key == null || key.epoch != epoch) return SealedStateUnknownKey(epoch);
  final plaintext = await openSealedStateFrame(frame, key, deviceKeyId);
  if (plaintext == null) {
    return const SealedStateRejected("doesn't open with the state key");
  }
  final DeviceToApp message;
  try {
    message = DeviceToApp.fromBuffer(plaintext);
  } on Exception {
    return const SealedStateRejected("isn't a DeviceToApp");
  }
  if (!message.hasWallClockMs() || !message.hasStateUpdate()) {
    return const SealedStateRejected('has no state or no time');
  }
  final takenAt = DateTime.fromMillisecondsSinceEpoch(
    message.wallClockMs.toInt(),
    isUtc: true,
  );
  if (takenAt.isAfter(
    now.add(const Duration(seconds: kSealedStateMaxClockSkewSeconds)),
  )) {
    return const SealedStateRejected('from the future');
  }
  return SealedStateOpened(message, takenAt);
}
