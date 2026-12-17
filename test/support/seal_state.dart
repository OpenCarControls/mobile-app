import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';
import 'package:fixnum/fixnum.dart';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/secure/sealed_state.dart';

/// Seals [basicStateBytes] like the device: a retained state frame of the
/// device with [deviceKeyId], taken at [takenAt], with the state's ages.
Future<List<int>> sealState({
  required int platformId,
  required List<int> basicStateBytes,
  required DateTime takenAt,
  required SealedStateKey key,
  required String deviceKeyId,
  Duration? unchangedFor,
  Duration? carDataAge,
}) async {
  final plaintext = DeviceToApp(
    platformId: platformId,
    stateUpdate: StateUpdate(
      vehicleState: VehicleState(
        basicStateBytes: basicStateBytes,
        basicStateUnchangedMs: unchangedFor == null
            ? null
            : Int64(unchangedFor.inMilliseconds),
        carDataAgeMs: carDataAge == null
            ? null
            : Int64(carDataAge.inMilliseconds),
      ),
    ),
    wallClockMs: Int64(takenAt.millisecondsSinceEpoch),
  ).writeToBuffer();
  final header = [
    4,
    ...(ByteData(4)..setUint32(0, key.epoch)).buffer.asUint8List(),
  ];
  final nonce = List.generate(24, (i) => i);
  final box = await const DartXchacha20.poly1305Aead().encrypt(
    plaintext,
    secretKey: SecretKey(key.key),
    nonce: nonce,
    aad: [...header, ...ascii.encode(deviceKeyId)],
  );
  return [...header, ...nonce, ...box.cipherText, ...box.mac.bytes];
}
