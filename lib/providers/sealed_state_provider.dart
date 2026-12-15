/// The sealed retained state in the app (contracts `docs/sealed-state.md`):
/// keeps each vehicle's state key current, and shows the retained state as
/// the last-known state while the car isn't reachable live.
library;

import 'dart:async';
import 'dart:developer' as dev;
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/sealed_state.dart';
import 'package:open_car_app/transport/car_transport.dart';

/// Where each vehicle's state key is kept.
final stateKeyStoreProvider = Provider<StateKeyStore>(
  (ref) => StateKeyStore(ref.watch(secretStoreProvider)),
);

/// The clock the retained state is checked against. Faked in tests.
final sealedStateClockProvider = Provider<DateTime Function()>(
  (_) => DateTime.now,
);

/// Keeps the current vehicle's state key and reads its retained state.
///
/// - Fetches the key (`GetStateKeyCommand`) whenever the device, on any live
///   link, reports a `state_key_epoch` other than the stored key's: after the
///   phone's key is enrolled, and after the device rotated its key because a
///   phone was removed. Over Bluetooth it waits until this phone's key is
///   enrolled (the device refuses the others), and asks again once it is:
///   pairing again after a rotation doesn't change the epoch it reports.
/// - Opens each retained state the transport passes on ([SealedStateSource])
///   and hands it to [VehicleStateNotifier.applyLastKnownState]. One sealed
///   with an unknown key is kept, and read again once the key is fetched.
///
/// Its state is the stored key, null when there is none. Listened to from the
/// start by `AppEntryRouter`.
class SealedStateNotifier extends Notifier<SealedStateKey?> {
  int _generation = 0;
  bool _fetching = false;
  bool _fetchAgain = false;
  Uint8List? _unopened;

  @override
  SealedStateKey? build() {
    final generation = ++_generation;
    _fetching = false;
    _fetchAgain = false;
    _unopened = null;
    final vehicleKey = ref.watch(
      pairedVehicleProvider.select((v) => v?.storageKey),
    );
    if (vehicleKey == null) return null;
    final transport = ref.watch(carTransportProvider);

    unawaited(_load(vehicleKey, generation));

    ref.listen(
      vehicleStateProvider.select(
        (s) => s.isStateLive ? s.system?.stateKeyEpoch : null,
      ),
      (_, epoch) {
        if (epoch != null && epoch != 0) {
          unawaited(_ensureKey(vehicleKey, epoch, generation));
        }
      },
      fireImmediately: true,
    );

    // Over Bluetooth the device answers only once this phone's key is
    // enrolled, which doesn't change the epoch it reports.
    ref.listen(clientKeyEnrollmentProvider, (_, enrollment) {
      if (enrollment != ClientKeyEnrollment.enrolled) return;
      final snapshot = ref.read(vehicleStateProvider);
      final epoch = snapshot.isStateLive
          ? snapshot.system?.stateKeyEpoch
          : null;
      if (epoch != null && epoch != 0) {
        unawaited(_ensureKey(vehicleKey, epoch, generation));
      }
    });

    if (transport is SealedStateSource) {
      final source = transport as SealedStateSource;
      final subscription = source.sealedStates.listen(
        (frame) => unawaited(_read(frame, generation)),
      );
      ref.onDispose(subscription.cancel);
    }
    return null;
  }

  Future<void> _load(String vehicleKey, int generation) async {
    final key = await ref.read(stateKeyStoreProvider).load(vehicleKey);
    if (generation != _generation || key == null) return;
    // A key fetched meanwhile is as new or newer.
    if (state == null) state = key;
    final unopened = _unopened;
    if (unopened != null) await _read(unopened, generation);
  }

  /// Whether the device would answer this phone now: over Bluetooth only
  /// once its key is enrolled. A session on the LAN or the relay proves it.
  bool get _mayAsk {
    final type = ref.read(transportTypeProvider);
    return !type.carriesSystemCommands ||
        ref.read(clientKeyEnrollmentProvider) == ClientKeyEnrollment.enrolled;
  }

  Future<void> _ensureKey(String vehicleKey, int epoch, int generation) async {
    if (generation != _generation || !_mayAsk) return;
    if (_fetching) {
      // Asked again (enrolled meanwhile) while a request is out.
      _fetchAgain = true;
      return;
    }
    final stored =
        state ?? await ref.read(stateKeyStoreProvider).load(vehicleKey);
    if (generation != _generation || stored?.epoch == epoch) return;
    _fetching = true;
    try {
      final response = await ref
          .read(vehicleStateProvider.notifier)
          .sendSystemCommand(SystemCommand(getStateKey: GetStateKeyCommand()));
      if (generation != _generation) return;
      final key = SealedStateKey.fromProto(response.systemResult.stateKey);
      if (key == null) return;
      await ref.read(stateKeyStoreProvider).save(vehicleKey, key);
      if (generation != _generation) return;
      dev.log('State key epoch ${key.epoch} stored', name: 'SealedState');
      state = key;
      final unopened = _unopened;
      if (unopened != null) await _read(unopened, generation);
    } catch (e) {
      // Tried again on the device's next system state.
      dev.log('State key not fetched: $e', name: 'SealedState');
    } finally {
      if (generation == _generation) {
        _fetching = false;
        if (_fetchAgain) {
          _fetchAgain = false;
          final current = ref.read(vehicleStateProvider).system?.stateKeyEpoch;
          if (current != null && current != 0 && state?.epoch != current) {
            unawaited(_ensureKey(vehicleKey, current, generation));
          }
        }
      }
    }
  }

  Future<void> _read(Uint8List frame, int generation) async {
    final deviceKeyId = ref.read(pairedVehicleProvider)?.deviceKeyId;
    if (deviceKeyId == null) return;
    final read = await readSealedState(
      frame,
      key: state,
      deviceKeyId: deviceKeyId,
      now: ref.read(sealedStateClockProvider)(),
    );
    if (generation != _generation) return;
    switch (read) {
      case SealedStateOpened(:final message, :final takenAt):
        _unopened = null;
        ref
            .read(vehicleStateProvider.notifier)
            .applyLastKnownState(message, takenAt);
      case SealedStateUnknownKey():
        // Opened once the key for its epoch is fetched.
        _unopened = frame;
      case SealedStateRejected(:final reason):
        dev.log('Retained state ignored: $reason', name: 'SealedState');
    }
  }
}

final sealedStateProvider =
    NotifierProvider<SealedStateNotifier, SealedStateKey?>(
      SealedStateNotifier.new,
    );
