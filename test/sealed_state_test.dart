import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart' as pb;
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/sealed_state.dart';

/// The contract's test vectors, from the `contracts/` checkout.
final Map<String, Object?> _vectors =
    jsonDecode(
          File('contracts/docs/sealed-state-vectors.json').readAsStringSync(),
        )
        as Map<String, Object?>;

List<int> _hex(Object? value) {
  final text = value! as String;
  return [
    for (var i = 0; i < text.length; i += 2)
      int.parse(text.substring(i, i + 2), radix: 16),
  ];
}

final _deviceKeyId = _vectors['device_key_id']! as String;
final _sealed = (_vectors['sealed']! as List).cast<Map<String, Object?>>();
final _rejected = (_vectors['rejected']! as List).cast<Map<String, Object?>>();
SealedStateKey _key([int? epoch]) => SealedStateKey(
  epoch: epoch ?? _sealed.first['epoch']! as int,
  key: _hex(_vectors['state_key']),
);

class _MemoryStore implements SecretStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async => values[key] = value;

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  group('contract vectors', () {
    test('every sealed frame opens to its plaintext', () async {
      for (final vector in _sealed) {
        final frame = _hex(vector['frame']);
        expect(sealedStateEpoch(frame), vector['epoch']);
        expect(
          await openSealedStateFrame(frame, _key(), _deviceKeyId),
          _hex(vector['plaintext']),
          reason: vector['description'] as String?,
        );
      }
    });

    test('no rejected frame opens', () async {
      for (final vector in _rejected) {
        final frame = _hex(vector['frame']);
        final deviceKeyId = vector['device_key_id'] as String? ?? _deviceKeyId;
        expect(
          await openSealedStateFrame(frame, _key(), deviceKeyId),
          isNull,
          reason: vector['description'] as String?,
        );
      }
    });

    test('the basic frame reads as its state and time', () async {
      final vector = _sealed.first;
      final read = await readSealedState(
        _hex(vector['frame']),
        key: _key(),
        deviceKeyId: _deviceKeyId,
        now: DateTime.utc(2026, 12, 14),
      );
      expect(read, isA<SealedStateOpened>());
      final opened = read as SealedStateOpened;
      expect(opened.message.platformId, vector['platform_id']);
      expect(
        opened.message.stateUpdate.vehicleState.basicStateBytes,
        _hex(vector['basic_state_bytes']),
      );
      expect(opened.takenAt.millisecondsSinceEpoch, vector['wall_clock_ms']);
    });
  });

  group('readSealedState', () {
    final frame = _hex(_sealed.first['frame']);
    final takenAt = DateTime.fromMillisecondsSinceEpoch(
      _sealed.first['wall_clock_ms']! as int,
      isUtc: true,
    );

    test('asks for the key when it has none or another epoch', () async {
      for (final key in [null, _key(2)]) {
        final read = await readSealedState(
          frame,
          key: key,
          deviceKeyId: _deviceKeyId,
          now: takenAt,
        );
        expect(read, isA<SealedStateUnknownKey>());
        expect((read as SealedStateUnknownKey).epoch, 3);
      }
    });

    test('rejects a state from more than 5 minutes ahead', () async {
      final read = await readSealedState(
        frame,
        key: _key(),
        deviceKeyId: _deviceKeyId,
        now: takenAt.subtract(const Duration(minutes: 6)),
      );
      expect(read, isA<SealedStateRejected>());
      final close = await readSealedState(
        frame,
        key: _key(),
        deviceKeyId: _deviceKeyId,
        now: takenAt.subtract(const Duration(minutes: 4)),
      );
      expect(close, isA<SealedStateOpened>());
    });

    test('rejects a frame without a state', () async {
      final read = await readSealedState(
        _hex(_sealed[1]['frame']),
        key: _key(),
        deviceKeyId: _deviceKeyId,
        now: takenAt,
      );
      expect(read, isA<SealedStateRejected>());
    });

    test('rejects what is not a sealed state', () async {
      final read = await readSealedState(
        [3, ...frame.skip(1)],
        key: _key(),
        deviceKeyId: _deviceKeyId,
        now: takenAt,
      );
      expect(read, isA<SealedStateRejected>());
    });
  });

  test('the device key ID names the state topic', () {
    expect(
      sealedStateTopic(_deviceKeyId),
      'opencar/1e1c177be4a37ca2c0ea/state',
    );
  });

  group('SealedStateKey', () {
    test('a malformed key from the device is refused', () {
      expect(
        SealedStateKey.fromProto(pb.StateKey(key: [1, 2], epoch: 1)),
        isNull,
      );
      expect(
        SealedStateKey.fromProto(
          pb.StateKey(key: List.filled(32, 1), epoch: 0),
        ),
        isNull,
      );
      expect(
        SealedStateKey.fromProto(
          pb.StateKey(key: List.filled(32, 1), epoch: 4),
        )?.epoch,
        4,
      );
    });

    test('is kept per vehicle', () async {
      final store = StateKeyStore(_MemoryStore());
      await store.save('a', _key());
      expect((await store.load('a'))?.key, _key().key);
      expect(await store.load('b'), isNull);
      await store.delete('a');
      expect(await store.load('a'), isNull);
    });
  });
}
