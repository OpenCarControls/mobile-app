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
}

/// How the user names a link: Bluetooth, the local Wi-Fi, or remote.
enum LinkKind { bluetooth, wifi, remote }

extension TransportTypeLink on TransportType {
  /// What the user calls this link. The stub and HTTP debug transports behave
  /// like Bluetooth.
  LinkKind get link => switch (this) {
    TransportType.mqtt => LinkKind.remote,
    TransportType.lan => LinkKind.wifi,
    TransportType.ble ||
    TransportType.stub ||
    TransportType.http => LinkKind.bluetooth,
  };

  /// Whether system commands (phones, approval, validation, restart) go over
  /// this link. They need physical presence, so only Bluetooth carries them.
  bool get carriesSystemCommands => link == LinkKind.bluetooth;
}

/// Thrown by [CarTransport.send] when the message can't be sent, e.g. the
/// transport is offline or doesn't carry that kind of message.
class CarTransportException implements Exception {
  final String message;
  const CarTransportException(this.message);

  @override
  String toString() => message;
}

abstract class CarTransport {
  TransportType get transportType;

  Stream<DeviceToApp> get messages;

  Future<void> send(AppToDevice message);

  void dispose();
}
