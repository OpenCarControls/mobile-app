import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:math';

import 'package:fixnum/fixnum.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:protobuf/protobuf.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_summary_provider.dart';
import 'package:open_car_app/config/vehicle_state_cache_config.dart';
import 'package:open_car_app/models/vehicle_definition.dart';
import 'package:open_car_app/models/vehicle_summary.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/mqtt_relay_constants.g.dart';

class VehicleSnapshot {
  /// Decoded vehicle-specific basic state. Cast to the vehicle's BasicState
  /// type in the vehicle's own screen (e.g. `snapshot.basicState as BasicState`).
  final GeneratedMessage basicState;

  /// Decoded vehicle-specific advanced state. Cast in the vehicle's own screen.
  final GeneratedMessage advancedState;

  /// Core system state (firmware version, hardware type, uptime).
  /// Null until the first BLE state update is received.
  final SystemState? system;

  /// When this snapshot was last populated from a live device message.
  /// Null if only the persisted cache has been restored (no live update yet
  /// this session) — though the cached value itself carries the timestamp.
  final DateTime? lastUpdated;

  /// True once [advancedState] has been received over the current live
  /// transport session. Reset to false on every transport switch.
  ///
  /// Vehicle screens should gate their advanced state and advanced controls
  /// sections on this flag (in addition to checking the transport type)
  /// so that stale cached values are never shown or acted on before the
  /// firmware has sent a fresh update.
  final bool isAdvancedStateLive;

  /// True once ANY state has been received over the current live
  /// transport session. Reset to false on every transport switch.
  final bool isStateLive;

  /// Set when the device reported a `platform_id` that doesn't match the
  /// paired vehicle. Its messages are ignored until the user re-pairs.
  final int? mismatchedPlatformId;

  /// Since when the basic state is unchanged, as of [lastUpdated]
  /// (`VehicleState.basic_state_unchanged_ms`, see the contracts'
  /// `docs/state-freshness.md`). Null when the device didn't say.
  final DateTime? stateChangedAt;

  /// When the car last sent data, as of [lastUpdated]
  /// (`VehicleState.car_data_age_ms`). Null when the device didn't say.
  final DateTime? carDataAt;

  const VehicleSnapshot({
    required this.basicState,
    required this.advancedState,
    this.system,
    this.lastUpdated,
    this.isAdvancedStateLive = false,
    this.isStateLive = false,
    this.mismatchedPlatformId,
    this.stateChangedAt,
    this.carDataAt,
  });

  /// Whether the car was asleep (or its bus silent) when the state was
  /// last vouched for: it hadn't sent data for more than [kCarQuietAfter].
  /// The state is then what the car last reported before going quiet.
  bool get isCarAsleep {
    final updated = lastUpdated;
    final data = carDataAt;
    return updated != null &&
        data != null &&
        updated.difference(data) > kCarQuietAfter;
  }

  VehicleSnapshot copyWith({
    GeneratedMessage? basicState,
    GeneratedMessage? advancedState,
    SystemState? system,
    DateTime? lastUpdated,
    bool? isAdvancedStateLive,
    bool? isStateLive,
    int? mismatchedPlatformId,
  }) {
    return VehicleSnapshot(
      basicState: basicState ?? this.basicState,
      advancedState: advancedState ?? this.advancedState,
      system: system ?? this.system,
      lastUpdated: lastUpdated ?? this.lastUpdated,
      isAdvancedStateLive: isAdvancedStateLive ?? this.isAdvancedStateLive,
      isStateLive: isStateLive ?? this.isStateLive,
      mismatchedPlatformId: mismatchedPlatformId ?? this.mismatchedPlatformId,
      stateChangedAt: stateChangedAt,
      carDataAt: carDataAt,
    );
  }

  /// This snapshot with [stateChangedAt] and [carDataAt] replaced, null
  /// included.
  VehicleSnapshot withFreshness({
    required DateTime? stateChangedAt,
    required DateTime? carDataAt,
  }) => VehicleSnapshot(
    basicState: basicState,
    advancedState: advancedState,
    system: system,
    lastUpdated: lastUpdated,
    isAdvancedStateLive: isAdvancedStateLive,
    isStateLive: isStateLive,
    mismatchedPlatformId: mismatchedPlatformId,
    stateChangedAt: stateChangedAt,
    carDataAt: carDataAt,
  );
}

/// A car that hasn't sent data for longer than this is asleep, or its bus
/// silent: an awake car sends many frames a second, and the device reports a
/// state at least every 5 s.
const kCarQuietAfter = Duration(seconds: 15);

/// When the basic state in [vehicle] last changed, and when the car last sent
/// data, from its ages counted back from [at] (the time of its message).
({DateTime? stateChangedAt, DateTime? carDataAt}) freshnessOf(
  VehicleState vehicle,
  DateTime at,
) => (
  stateChangedAt: vehicle.hasBasicStateUnchangedMs()
      ? at.subtract(
          Duration(milliseconds: vehicle.basicStateUnchangedMs.toInt()),
        )
      : null,
  carDataAt: vehicle.hasCarDataAgeMs()
      ? at.subtract(Duration(milliseconds: vehicle.carDataAgeMs.toInt()))
      : null,
);

/// The device answered a command with a failure. `toString` gives its reason,
/// so this can be shown as it is.
class CommandRejectedException implements Exception {
  final CommandResponse response;
  const CommandRejectedException(this.response);

  /// The device's reason.
  String get message => response.errorMessage.isNotEmpty
      ? response.errorMessage
      : 'Command failed';

  /// The sending phone must be validated in the car first: a vehicle command,
  /// or once a phone is validated for this car, the approval, restarting the
  /// device or removing a validated phone.
  bool get needsValidation =>
      response.statusCode ==
      CommandStatusCode.COMMAND_STATUS_CODE_REJECTED_NOT_VALIDATED;

  /// The phone's session after a wrong code, with the attempts left.
  PhoneValidationSession? get validationSession {
    final result = response.systemResult;
    return result.hasValidationSession() ? result.validationSession : null;
  }

  /// Why a validation command was refused, for any reason but a wrong code.
  PhoneValidationRefusal? get validationRefusal {
    final result = response.systemResult;
    return result.hasValidationRefusal() ? result.validationRefusal : null;
  }

  @override
  String toString() => message;
}

/// How long the vehicle state stays live without an update from the device,
/// except over the MQTT relay ([stateLivenessTimeout]).
const kStateLivenessTimeout = Duration(seconds: 30);

/// How long the vehicle state and the command availability stay live over
/// [transport] without an update from the device. Over the MQTT relay the
/// device repeats them every 30 s only, so they last as long as the session
/// does without a frame.
Duration stateLivenessTimeout(TransportType transport) =>
    transport == TransportType.mqtt
    ? const Duration(milliseconds: kMqttRelayReceiveTimeoutMs)
    : kStateLivenessTimeout;

/// How long a refusal can take to come back from the device.
const _refusalWait = Duration(seconds: 3);

class VehicleStateNotifier extends Notifier<VehicleSnapshot> {
  StreamSubscription<DeviceToApp>? _subscription;
  Timer? _livenessTimer;
  // Random start so IDs aren't reused across app restarts (a late response
  // to a previous session's command must not complete a new one). Stays well
  // below 2^32, which is where MQTT heartbeat IDs start.
  int _nextMessageId = Random().nextInt(1 << 31);
  final _pendingCommands = <Int64, Completer<CommandResponse>>{};
  // Cached across rebuilds so teardown races (vehicle → null before
  // this notifier is disposed) don't crash build().
  VehicleDefinition? _vehicle;
  // Keys this vehicle's cached state; cached for the same reason.
  String? _vehicleKey;
  // Preserved across transport switches so the UI doesn't flash blank
  // while waiting for the first state update on the new transport.
  VehicleSnapshot? _lastSnapshot;
  // Used to discard async cache loads that complete after a vehicle change.
  int _buildGeneration = 0;

  @override
  VehicleSnapshot build() {
    final latestVehicle = ref.read(selectedVehicleProvider);
    final latestKey = ref.watch(
      pairedVehicleProvider.select((c) => c?.storageKey),
    );
    // Discard stale cache when the current vehicle changes, even to another
    // of the same platform.
    if (latestVehicle != null &&
        (latestVehicle.platformName != _vehicle?.platformName ||
            (latestKey != null && latestKey != _vehicleKey))) {
      _lastSnapshot = null;
    }
    if (latestVehicle != null) _vehicle = latestVehicle;
    final vehicle = _vehicle!;
    final vehicleKey = _vehicleKey = latestKey ?? vehicle.platformName;
    final transport = ref.watch(carTransportProvider);

    _subscription = transport.messages.listen(_onMessage);
    ref.onDispose(() {
      _subscription?.cancel();
      _livenessTimer?.cancel();
      for (final completer in _pendingCommands.values) {
        if (!completer.isCompleted) {
          completer.completeError(
            const CarTransportException(
              'The connection to the vehicle was lost.',
            ),
          );
        }
      }
      _pendingCommands.clear();
    });

    // On cold start (no in-memory cache yet) kick off an async restore
    // from SharedPreferences. A generation counter ensures a late-arriving
    // load from a previous vehicle doesn't overwrite a newer one.
    final generation = ++_buildGeneration;
    if (_lastSnapshot == null) {
      _loadCachedState(vehicle, vehicleKey, generation);
    }

    // Restore the last known state on transport switches so the UI doesn't
    // flash blank while waiting for the first update on the new transport.
    // Fall back to empty defaults only on the very first build.
    // isAdvancedStateLive is always reset to false: the cached advanced state
    // must not be shown until the firmware confirms it over the new transport.
    final base =
        _lastSnapshot ??
        VehicleSnapshot(
          basicState: vehicle.decodeBasicState(const []),
          advancedState: vehicle.decodeAdvancedState(const []),
        );
    return base.copyWith(isAdvancedStateLive: false, isStateLive: false);
  }

  void _onMessage(DeviceToApp msg) {
    if (msg.hasCommandResponse()) {
      final response = msg.commandResponse;
      final completer = _pendingCommands.remove(response.messageId);
      if (completer != null && !completer.isCompleted) {
        if (!response.success) {
          completer.completeError(CommandRejectedException(response));
        } else {
          completer.complete(response);
        }
      }
    }

    final vehicle = _vehicle!;
    if (msg.platformId != 0 && msg.platformId != vehicle.platformId) {
      if (state.mismatchedPlatformId != msg.platformId) {
        dev.log(
          'Platform ID mismatch: expected ${vehicle.platformId}, '
          'got ${msg.platformId}. Ignoring device messages.',
          name: 'VehicleState',
        );
        state = state.copyWith(mismatchedPlatformId: msg.platformId);
      }
      return;
    }

    if (!msg.hasStateUpdate()) return;

    _livenessTimer?.cancel();
    final timeout = stateLivenessTimeout(ref.read(transportTypeProvider));
    _livenessTimer = Timer(timeout, () {
      if (state.isStateLive || state.isAdvancedStateLive) {
        state = state.copyWith(isStateLive: false, isAdvancedStateLive: false);
      }
    });

    if (kDebugMode) {
      final u = msg.stateUpdate;
      final fields = [
        if (u.hasVehicleState() && u.vehicleState.basicStateBytes.isNotEmpty)
          'basicState',
        if (u.hasVehicleState() && u.vehicleState.advancedStateBytes.isNotEmpty)
          'advancedState',
        if (u.hasSystemState()) 'system',
      ];
      dev.log(
        'State update received: ${fields.isEmpty ? '(no known fields)' : fields.join(', ')}',
        name: 'VehicleState',
      );
    }

    final update = msg.stateUpdate;
    var current = state;
    final receivedAt = DateTime.now();

    if (update.hasVehicleState()) {
      final vs = update.vehicleState;

      if (vs.basicStateBytes.isNotEmpty) {
        // Decode once; merge into a fresh copy of the current state.
        final merged = vehicle.decodeBasicState(const [])
          ..mergeFromMessage(current.basicState)
          ..mergeFromBuffer(vs.basicStateBytes);
        // Dated by when it arrived, not by the device's clock, which may be
        // wrong or unknown: a live link's delay is small next to these ages.
        final freshness = freshnessOf(vs, receivedAt);
        current = current
            .copyWith(basicState: merged)
            .withFreshness(
              stateChangedAt: freshness.stateChangedAt,
              carDataAt: freshness.carDataAt,
            );
      }

      if (vs.advancedStateBytes.isNotEmpty) {
        final merged = vehicle.decodeAdvancedState(const [])
          ..mergeFromMessage(current.advancedState)
          ..mergeFromBuffer(vs.advancedStateBytes);
        current = current.copyWith(
          advancedState: merged,
          isAdvancedStateLive: true,
        );
      }
    }

    if (update.hasSystemState()) {
      final merged = SystemState()
        ..mergeFromMessage(current.system ?? SystemState())
        ..mergeFromMessage(update.systemState);
      current = current.copyWith(system: merged);
      _rememberLanAddress(update.systemState);
    }

    current = current.copyWith(lastUpdated: receivedAt, isStateLive: true);
    // Persist isAdvancedStateLive=false so a restored cache never starts live.
    _lastSnapshot = current;
    state = current;

    if (kDebugMode) {
      dev.log(
        'Updated State JSON:\nbasicState=${jsonEncode(current.basicState.toProto3Json())}\nadvancedState=${jsonEncode(current.advancedState.toProto3Json())}',
        name: 'VehicleState',
      );
    }

    final vehicleKey = _vehicleKey!;
    ref
        .read(vehicleSummariesProvider.notifier)
        .update(vehicleKey, _summaryOf(vehicle, current));
    _saveCachedState(current, vehicle, vehicleKey);
  }

  /// Shows the device's sealed retained state ([message], taken at [takenAt]
  /// by the device's clock) while no live state arrives: merges its basic
  /// state into the cached one, and dates the snapshot by it. Ignored while
  /// the state is live and when the cache is already as new.
  void applyLastKnownState(DeviceToApp message, DateTime takenAt) {
    final vehicle = _vehicle;
    final vehicleKey = _vehicleKey;
    if (vehicle == null || vehicleKey == null || state.isStateLive) return;
    if (message.platformId != vehicle.platformId) return;
    final last = state.lastUpdated;
    if (last != null && !takenAt.isAfter(last)) return;
    final update = message.stateUpdate;
    if (!update.hasVehicleState() ||
        update.vehicleState.basicStateBytes.isEmpty) {
      return;
    }
    final merged = vehicle.decodeBasicState(const [])
      ..mergeFromMessage(state.basicState)
      ..mergeFromBuffer(update.vehicleState.basicStateBytes);
    final freshness = freshnessOf(update.vehicleState, takenAt.toLocal());
    final current = state
        .copyWith(basicState: merged, lastUpdated: takenAt.toLocal())
        .withFreshness(
          stateChangedAt: freshness.stateChangedAt,
          carDataAt: freshness.carDataAt,
        );
    _lastSnapshot = current;
    state = current;
    ref
        .read(vehicleSummariesProvider.notifier)
        .update(vehicleKey, _summaryOf(vehicle, current));
    _saveCachedState(current, vehicle, vehicleKey);
  }

  /// Keeps the device's LAN address, to find it on the LAN again. Only a
  /// hint (the handshake proves the device), taken from the local links.
  void _rememberLanAddress(SystemState system) {
    if (!system.hasLanAddress() || system.lanAddress.isEmpty) return;
    if (ref.read(transportTypeProvider) == TransportType.mqtt) return;
    unawaited(
      ref
          .read(pairedVehiclesProvider.notifier)
          .setLanAddress(system.lanAddress),
    );
  }

  Future<void> _loadCachedState(
    VehicleDefinition vehicle,
    String vehicleKey,
    int generation,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$kVehicleStateCachePrefix$vehicleKey');
      if (raw == null) return;
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final basicState = vehicle.decodeBasicState(
        base64Decode(json['basicStateBytes'] as String),
      );
      final advancedState = vehicle.decodeAdvancedState(
        base64Decode(json['advancedStateBytes'] as String),
      );
      final systemBytesRaw = json['systemStateBytes'] as String?;
      final system = systemBytesRaw != null
          ? (SystemState()..mergeFromBuffer(base64Decode(systemBytesRaw)))
          : null;
      final lastUpdated = DateTime.tryParse(
        (json['lastUpdated'] as String?) ?? '',
      );
      final stateChangedAt = DateTime.tryParse(
        (json['stateChangedAt'] as String?) ?? '',
      );
      final carDataAt = DateTime.tryParse((json['carDataAt'] as String?) ?? '');
      // Only apply if the provider is still alive, no live update arrived
      // first and the vehicle hasn't changed.
      if (!ref.mounted ||
          _lastSnapshot != null ||
          _buildGeneration != generation) {
        return;
      }
      _lastSnapshot = VehicleSnapshot(
        basicState: basicState,
        advancedState: advancedState,
        system: system,
        lastUpdated: lastUpdated,
        stateChangedAt: stateChangedAt,
        carDataAt: carDataAt,
      );
      state = _lastSnapshot!;
    } catch (e) {
      dev.log('Failed to restore cached state: $e', name: 'VehicleState');
    }
  }

  Future<void> _saveCachedState(
    VehicleSnapshot snapshot,
    VehicleDefinition vehicle,
    String vehicleKey,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final summary = _summaryOf(vehicle, snapshot);
      final json = <String, dynamic>{
        'basicStateBytes': base64Encode(snapshot.basicState.writeToBuffer()),
        'advancedStateBytes': base64Encode(
          snapshot.advancedState.writeToBuffer(),
        ),
        if (snapshot.system != null)
          'systemStateBytes': base64Encode(snapshot.system!.writeToBuffer()),
        if (snapshot.lastUpdated != null)
          'lastUpdated': snapshot.lastUpdated!.toUtc().toIso8601String(),
        if (snapshot.stateChangedAt != null)
          'stateChangedAt': snapshot.stateChangedAt!.toUtc().toIso8601String(),
        if (snapshot.carDataAt != null)
          'carDataAt': snapshot.carDataAt!.toUtc().toIso8601String(),
        ...summary.toCacheJson(),
      };
      await prefs.setString(
        '$kVehicleStateCachePrefix$vehicleKey',
        jsonEncode(json),
      );
    } catch (e) {
      dev.log('Failed to persist state cache: $e', name: 'VehicleState');
    }
  }

  /// Send a serialised basic command for the active vehicle.
  /// The caller (vehicle-specific screen) is responsible for serialising the
  /// vehicle's own proto command type: `myCommand.writeToBuffer()`.
  Future<CommandResponse> sendBasicCommand(List<int> commandBytes) async {
    final messageId = Int64(_nextMessageId++);
    final completer = Completer<CommandResponse>();
    _pendingCommands[messageId] = completer;

    try {
      await _send(
        AppToDevice(
          messageId: messageId,
          platformId: vehicle.platformId,
          basicCommandBytes: commandBytes,
        ),
      );
    } catch (e) {
      _pendingCommands.remove(messageId);
      rethrow;
    }

    return completer.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        _pendingCommands.remove(messageId);
        throw TimeoutException('Command timed out');
      },
    );
  }

  /// Send a serialised advanced command for the active vehicle.
  /// Only meaningful over BLE; the BLE transport sends all envelope types.
  Future<CommandResponse> sendAdvancedCommand(List<int> commandBytes) async {
    final messageId = Int64(_nextMessageId++);
    final completer = Completer<CommandResponse>();
    _pendingCommands[messageId] = completer;

    try {
      await _send(
        AppToDevice(
          messageId: messageId,
          platformId: vehicle.platformId,
          advancedCommandBytes: commandBytes,
        ),
      );
    } catch (e) {
      _pendingCommands.remove(messageId);
      rethrow;
    }

    return completer.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        _pendingCommands.remove(messageId);
        throw TimeoutException('Command timed out');
      },
    );
  }

  /// Send a system command (e.g. the CAN read-write approval). BLE only: the
  /// firmware drops system commands from MQTT and the LAN, so this throws
  /// [CarTransportException] instead of waiting for the timeout. The one
  /// exception is the state key request, which the remote links carry too.
  Future<CommandResponse> sendSystemCommand(
    SystemCommand command, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!ref.read(transportTypeProvider).carriesSystemCommands &&
        !command.hasGetStateKey()) {
      throw const CarTransportException(
        'This needs a Bluetooth connection to the vehicle.',
      );
    }
    final messageId = Int64(_nextMessageId++);
    final completer = Completer<CommandResponse>();
    _pendingCommands[messageId] = completer;

    try {
      await _send(
        AppToDevice(
          messageId: messageId,
          platformId: vehicle.platformId,
          systemCommand: command,
        ),
      );
    } catch (e) {
      _pendingCommands.remove(messageId);
      rethrow;
    }

    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pendingCommands.remove(messageId);
        throw TimeoutException('Command timed out');
      },
    );
  }

  /// Sends a system command the device only answers to refuse: removing a
  /// phone. Throws if it is refused or can't be sent; completes once a refusal
  /// would have arrived.
  Future<void> sendUnansweredSystemCommand(SystemCommand command) =>
      sendSystemCommand(
        command,
      ).timeout(_refusalWait, onTimeout: CommandResponse.new);

  Future<void> _send(AppToDevice envelope) {
    final transportType = ref.read(transportTypeProvider);
    if (transportType == TransportType.ble ||
        transportType == TransportType.http) {
      envelope.sourceDeviceId = ref.read(bleSourceDeviceIdProvider);
    }
    if (kDebugMode) {
      final kind = envelope.hasBasicCommandBytes()
          ? 'basic'
          : envelope.hasSystemCommand()
          ? 'system'
          : 'advanced';
      dev.log(
        'Sending $kind command (msgId: ${envelope.messageId}) via $transportType',
        name: 'VehicleState',
      );
    }
    return ref.read(carTransportProvider).send(envelope);
  }

  VehicleDefinition get vehicle => _vehicle!;

  /// Debug only: replaces the basic state locally (no device involved) to
  /// exercise the UI and 3D animations. [basicState] must be the vehicle's own
  /// BasicState type. The next live update overwrites it.
  void debugOverrideBasicState(GeneratedMessage basicState) {
    assert(kDebugMode, 'debugOverrideBasicState is debug-only');
    state = state.copyWith(basicState: basicState);
    _saveCachedState(state, vehicle, _vehicleKey!);
  }

  /// What the vehicle lists show of [snapshot]: its first energy store.
  VehicleSummary _summaryOf(
    VehicleDefinition vehicle,
    VehicleSnapshot snapshot,
  ) {
    final energy = vehicle.energy.firstOrNull;
    return VehicleSummary(
      levelPercent: energy?.levelPercent(snapshot),
      rangeKm: energy?.rangeKm(snapshot),
      distanceUnit: vehicle.units(snapshot).distance,
      lastUpdated: snapshot.lastUpdated,
    );
  }
}

final vehicleStateProvider =
    NotifierProvider<VehicleStateNotifier, VehicleSnapshot>(
      VehicleStateNotifier.new,
    );
