/// LAN direct (contracts `docs/lan.md`): the app connects to the device over
/// TCP on the local network and runs the secure channel on that connection,
/// with no server in between.
library;

import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:typed_data';

import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/secure/secure_frames.dart';
import 'package:open_car_app/secure/secure_session.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/lan_constants.g.dart';

/// Where the device listens on the LAN.
class LanAddress {
  const LanAddress(this.host, [this.port = kLanTcpPort]);

  final String host;
  final int port;

  /// Parses `ip:port` (`SystemState.lan_address`), or a bare host with the
  /// contract's port. Null for anything else.
  static LanAddress? tryParse(String? text) {
    final value = text?.trim() ?? '';
    if (value.isEmpty) return null;
    final colon = value.lastIndexOf(':');
    if (colon < 0) return LanAddress(value);
    final host = value.substring(0, colon);
    final port = int.tryParse(value.substring(colon + 1));
    if (host.isEmpty || port == null || port <= 0 || port > 0xFFFF) {
      return null;
    }
    return LanAddress(host, port);
  }

  @override
  String toString() => '$host:$port';

  @override
  bool operator ==(Object other) =>
      other is LanAddress && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);
}

/// Secure channel frames over a TCP socket, each prefixed with its length.
class SocketFramePipe implements SecureFramePipe {
  SocketFramePipe(this._socket) {
    _subscription = _socket.listen(
      _onChunk,
      onError: (Object _) => _close(),
      onDone: _close,
      cancelOnError: true,
    );
  }

  final Socket _socket;
  final _decoder = StreamFrameDecoder();
  final _frames = StreamController<Uint8List>.broadcast();
  final _closed = Completer<void>();
  late final StreamSubscription<Uint8List> _subscription;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  /// Completes when the connection closes, from either side.
  Future<void> get closed => _closed.future;

  bool get isClosed => _closed.isCompleted;

  @override
  Future<void> send(Uint8List frame) async {
    if (isClosed) throw const CarTransportException('The LAN link is down.');
    _socket.add(encodeStreamFrame(frame));
  }

  void _onChunk(Uint8List chunk) {
    for (final frame in _decoder.add(chunk)) {
      _frames.add(frame);
    }
  }

  void _close() {
    if (_closed.isCompleted) return;
    _closed.complete();
    unawaited(_frames.close());
  }

  /// Closes the connection.
  Future<void> close() async {
    _close();
    await _subscription.cancel();
    _socket.destroy();
  }
}

/// A connected LAN link to the device.
abstract interface class LanLink implements CarTransport {
  /// The address the link is connected to.
  LanAddress get address;

  /// Completes when the link drops (or is disposed).
  Future<void> get closed;
}

/// A [CarTransport] over the LAN: a connected socket with an established
/// secure channel session. Like MQTT, it is the remote tier: the device sends
/// the basic state only and accepts basic vehicle commands from a validated
/// phone; advanced and system commands need Bluetooth.
///
/// Made with [connect], which only returns once the handshake with the pinned
/// device key succeeded: whatever address it was given, that is what proves
/// it is the device. [closed] completes when the link drops, including when
/// nothing at all arrives from the device for the receive timeout (it repeats
/// its system state well within it), so a dead link is noticed long before
/// TCP would.
class LanCarTransport implements LanLink {
  LanCarTransport._(
    this.address,
    this._pipe,
    this._channel,
    this._keepalive,
    this._receiveTimeout,
  ) {
    _timer = Timer.periodic(_keepalive, (_) => _sendKeepaliveIfIdle());
    _channelMessages = _channel.messages.listen(_forward);
    _received = _pipe.frames.listen((_) => _armReceiveTimeout());
    _armReceiveTimeout();
    unawaited(
      _pipe.closed.then((_) {
        _receiveTimer?.cancel();
        return _messages.close();
      }),
    );
  }

  /// Connects to [address], then handshakes with [device] using [clientKey].
  /// Throws a [SocketException] or [TimeoutException] when the address doesn't
  /// answer, and [SecureHandshakeTimeoutException] when something answers but
  /// isn't the device (or doesn't know this phone's key).
  static Future<LanCarTransport> connect({
    required LanAddress address,
    required ClientKey clientKey,
    required PinnedDeviceIdentity device,
    Duration connectTimeout = const Duration(
      milliseconds: kLanConnectTimeoutMs,
    ),
    Duration handshakeTimeout = const Duration(
      milliseconds: kSecureChannelHandshakeTimeoutMs,
    ),
    Duration keepalive = const Duration(seconds: kLanKeepaliveSeconds),
    Duration receiveTimeout = const Duration(
      milliseconds: kLanReceiveTimeoutMs,
    ),
  }) async {
    final socket = await Socket.connect(
      address.host,
      address.port,
      timeout: connectTimeout,
    );
    socket.setOption(SocketOption.tcpNoDelay, true);
    final pipe = SocketFramePipe(socket);
    final channel = SecureChannel(
      pipe: pipe,
      clientKey: clientKey,
      device: device,
      handshakeTimeout: handshakeTimeout,
    );
    try {
      await channel.connect();
    } catch (_) {
      await channel.dispose();
      await pipe.close();
      rethrow;
    }
    return LanCarTransport._(
      address,
      pipe,
      channel,
      keepalive,
      receiveTimeout,
    );
  }

  @override
  final LanAddress address;

  final SocketFramePipe _pipe;
  final SecureChannel _channel;
  final Duration _keepalive;
  final Duration _receiveTimeout;
  final _messages = StreamController<DeviceToApp>.broadcast();
  late final StreamSubscription<DeviceToApp> _channelMessages;
  late final Timer _timer;
  late final StreamSubscription<Uint8List> _received;
  Timer? _receiveTimer;
  DateTime _lastSent = DateTime.now();
  bool _disposed = false;

  @override
  Future<void> get closed => _pipe.closed;

  @override
  TransportType get transportType => TransportType.lan;

  @override
  Stream<DeviceToApp> get messages => _messages.stream;

  @override
  Future<void> send(AppToDevice message) async {
    if (_disposed || _pipe.isClosed) {
      throw const CarTransportException('The LAN link is down.');
    }
    if (message.hasSystemCommand()) {
      throw const CarTransportException(
        'This needs a Bluetooth connection to the car.',
      );
    }
    _lastSent = DateTime.now();
    await _channel.send(message);
  }

  void _forward(DeviceToApp message) {
    if (!_messages.isClosed) _messages.add(message);
  }

  /// Restarts the wait for the next frame from the device.
  void _armReceiveTimeout() {
    _receiveTimer?.cancel();
    if (_disposed || _pipe.isClosed) return;
    _receiveTimer = Timer(_receiveTimeout, () {
      dev.log(
        'Nothing from $address for ${_receiveTimeout.inSeconds} s, closing',
        name: 'LanTransport',
      );
      unawaited(_pipe.close());
    });
  }

  void _sendKeepaliveIfIdle() {
    if (_disposed || _pipe.isClosed) return;
    if (DateTime.now().difference(_lastSent) < _keepalive * 0.9) return;
    _lastSent = DateTime.now();
    _channel.sendKeepalive().ignore();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer.cancel();
    _receiveTimer?.cancel();
    unawaited(_received.cancel());
    unawaited(_channelMessages.cancel());
    unawaited(_channel.dispose());
    unawaited(_pipe.close());
  }
}
