import 'dart:typed_data';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';

enum TransportType {
  /// Connected directly over BLE. Full access: basic + advanced state and commands.
  ble,

  /// Connected remotely over MQTT. Restricted: basic state and commands only.
  mqtt,

  /// Connected directly over the local network (LAN direct), through the
  /// secure channel. Full state and vehicle commands like BLE; system commands
  /// need Bluetooth.
  lan,

  /// Local stub/virtual transport used for UI development.
  /// Behaves like BLE — exposes full state and commands.
  stub,

  /// Debug HTTP transport that imitates BLE over a local HTTP server.
  /// Only available in debug builds. Full access: basic + advanced state and commands.
  http,

  /// No link at all: out of Bluetooth and LAN reach, with no relay to use.
  none,
}

/// How the user names a link: Bluetooth, or remote for any other path to the
/// car (the LAN, MQTT, later the relay). Only the connection log names the
/// actual transport.
enum LinkKind { bluetooth, remote }

extension TransportTypeLink on TransportType {
  /// What the user calls this link. The remote ones carry the basic state and
  /// basic commands only. The stub and HTTP debug transports behave like
  /// Bluetooth. Without a link the app shows what it would remotely.
  LinkKind get link => switch (this) {
    TransportType.mqtt ||
    TransportType.lan ||
    TransportType.none => LinkKind.remote,
    TransportType.ble ||
    TransportType.stub ||
    TransportType.http => LinkKind.bluetooth,
  };

  /// Whether system commands (phones, approval, validation, restart) go over
  /// this link. They need physical presence, so only Bluetooth carries them.
  bool get carriesSystemCommands => link == LinkKind.bluetooth;

  /// Whether this is a remote link: basic state and basic commands only. Also
  /// true without a link.
  bool get isRemote => link == LinkKind.remote;
}

/// Whether [message] goes over the remote links although it is a system
/// command: only `GetStateKeyCommand`, which the device answers any enrolled
/// phone over the secure channel (contracts `docs/sealed-state.md`).
bool carriedRemotely(AppToDevice message) =>
    message.hasSystemCommand() && message.systemCommand.hasGetStateKey();

/// Thrown by [CarTransport.send] when the message can't be sent, e.g. the
/// transport is offline or doesn't carry that kind of message.
class CarTransportException implements Exception {
  final String message;
  const CarTransportException(this.message);

  @override
  String toString() => message;
}

/// The link went down with a message on its way: the vehicle may or may not
/// have received it.
class CarLinkLostException extends CarTransportException {
  const CarLinkLostException()
    : super('The connection to the vehicle was lost.');
}

abstract class CarTransport {
  TransportType get transportType;

  Stream<DeviceToApp> get messages;

  Future<void> send(AppToDevice message);

  void dispose();
}

/// A transport that also reads the device's sealed retained state (the MQTT
/// relay): the raw frames, opened with the state key by the app.
abstract interface class SealedStateSource {
  Stream<Uint8List> get sealedStates;
}
