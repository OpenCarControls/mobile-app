/// The MQTT relay (contracts `docs/mqtt-relay.md`): any MQTT broker carries
/// the secure channel's frames between the app and the device. The broker
/// only sees ciphertext, so it doesn't have to be trusted.
library;

import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io' show TlsException;
import 'dart:math' as math;

import 'package:fixnum/fixnum.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:mqtt5_client/mqtt5_client.dart';
import 'package:mqtt5_client/mqtt5_server_client.dart';
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/sealed_state.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';
import 'package:open_car_app/secure/secure_session.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/mqtt_relay_constants.g.dart';
import 'package:open_car_app/transport/mqtt_tls.dart';
import 'package:typed_data/typed_data.dart' as typed;

/// A relay topic from a contract template.
String mqttRelayTopic(
  String template, {
  required String deviceKeyId,
  required String clientKeyId,
}) => template
    .replaceAll('{device_key_id}', deviceKeyId)
    .replaceAll('{client_key_id}', clientKeyId);

/// The app's MQTT client ID for one connection: its client key ID and random
/// hex, new for each connection, so two installs or instances never take over
/// each other's broker session.
String mqttAppClientId(String clientKeyId, math.Random random) {
  final suffix = [
    for (var i = 0; i < kMqttRelayAppClientIdRandomBytes; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
  return kMqttRelayAppClientIdTemplate
      .replaceAll('{client_key_id}', clientKeyId)
      .replaceAll('{random}', suffix);
}

/// What the relay is doing, in terms the user can act on.
enum MqttRelayStatus {
  /// Connecting to the broker.
  connecting,

  /// Connected to the broker, waiting for the device's first answer.
  waitingForDevice,

  /// The secure channel with the device is up.
  connected,

  /// The broker can't be reached: wrong address, no network, broker down.
  brokerUnreachable,

  /// The broker refused the username and password, or this phone.
  brokerRefused,

  /// The TLS connection failed: the broker's certificate isn't trusted (or
  /// its key isn't the one the user accepted), or it refused this phone's
  /// certificate. Nothing was sent to the broker.
  brokerCertificateRejected,

  /// The certificates in the settings don't parse.
  certificatesInvalid,

  /// The device doesn't answer through the broker: it is offline or asleep,
  /// or it no longer knows this phone (removed, or the device was erased).
  deviceNotAnswering;

  /// Whether the user should see this as a problem.
  bool get isProblem => switch (this) {
    connecting || waitingForDevice || connected => false,
    _ => true,
  };

  /// What to tell the user.
  String get message => switch (this) {
    connecting => 'Connecting to the MQTT broker.',
    waitingForDevice => 'Connected to the broker, waiting for the car.',
    connected => 'Connected through the MQTT broker.',
    brokerUnreachable => _brokerUnreachable,
    brokerRefused => _brokerRefused,
    brokerCertificateRejected => _brokerCertificateRejected,
    certificatesInvalid => _certificatesInvalid,
    deviceNotAnswering => _deviceNotAnswering,
  };
}

const _brokerUnreachable =
    "Can't reach the MQTT broker. Check its address in Settings and your "
    'internet connection.';
const _brokerRefused =
    'The MQTT broker refused the connection. Check the username and password '
    'in Settings.';
const _brokerCertificateRejected =
    "The MQTT broker's certificate isn't trusted, or it changed since you "
    'accepted it. Open the broker settings and save them to check it again.';
const _certificatesInvalid =
    "The broker certificates in Settings can't be read. Paste them again in "
    'PEM format.';
const _deviceNotAnswering =
    "The car's device isn't answering through the broker. It may be offline "
    'or asleep. If it was reset or this phone was removed, connect over '
    'Bluetooth to set up remote access again.';

/// Why a broker connection failed.
enum MqttRelayConnectFailure { unreachable, refused, certificate, settings }

class MqttRelayConnectException implements Exception {
  const MqttRelayConnectException(this.failure, [this.detail = '']);

  final MqttRelayConnectFailure failure;
  final String detail;

  @override
  String toString() => 'MQTT connect failed (${failure.name}) $detail';
}

/// One message from the broker.
typedef MqttRelayMessage = ({String topic, Uint8List payload});

/// One connection to the broker. Made anew for each connection attempt, with
/// a new client ID. Faked in tests.
abstract interface class MqttRelayClient {
  /// Connects and subscribes to [topics]. Throws [MqttRelayConnectException].
  Future<void> connect(List<String> topics);

  /// Messages on the subscribed topics, retained ones included. An empty
  /// payload (a retained message being cleared) isn't one.
  Stream<MqttRelayMessage> get messages;

  /// Completes when the connection drops after [connect] succeeded.
  Future<void> get disconnected;

  /// Publishes [payload] on [topic] at the relay's QoS, never retained.
  /// Throws [CarTransportException] when not connected.
  void publish(String topic, Uint8List payload);

  void close();
}

/// Makes the client for one connection.
typedef MqttRelayClientFactory =
    MqttRelayClient Function(MqttBrokerSettings settings, String clientId);

/// [MqttRelayClient] on `mqtt5_client`.
class Mqtt5RelayClient implements MqttRelayClient {
  Mqtt5RelayClient(this._settings, this._clientId);

  final MqttBrokerSettings _settings;
  final String _clientId;
  MqttServerClient? _client;
  final _messages = StreamController<MqttRelayMessage>.broadcast();
  final _disconnected = Completer<void>();
  StreamSubscription<List<MqttReceivedMessage<MqttMessage>>>? _updates;
  bool _connected = false;

  /// How long to wait for the broker. Without it a wrong address is only
  /// given up after the system's TCP timeout, which takes minutes.
  static const connectTimeout = Duration(seconds: 15);

  static const _refusals = {
    MqttConnectReasonCode.badUsernameOrPassword,
    MqttConnectReasonCode.notAuthorized,
    MqttConnectReasonCode.banned,
    MqttConnectReasonCode.clientIdentifierNotValid,
  };

  @override
  Stream<MqttRelayMessage> get messages => _messages.stream;

  @override
  Future<void> get disconnected => _disconnected.future;

  @override
  Future<void> connect(List<String> topics) async {
    final address = _settings.address;
    if (address == null) {
      throw const MqttRelayConnectException(MqttRelayConnectFailure.settings);
    }
    final client = MqttServerClient.withPort(
      address.host,
      _clientId,
      address.port,
    );
    _client = client;
    client
      ..keepAlivePeriod = 30
      ..autoReconnect = false
      ..logging(on: false)
      ..onDisconnected = _onDisconnected;
    if (address.tls) {
      final pin = _settings.trustMode == MqttBrokerTrustMode.pinnedKey
          ? _settings.pinnedKeySha256
          : null;
      try {
        client
          ..secure = true
          ..securityContext = mqttSecurityContext(
            caPem: _settings.caPem,
            pinned: pin != null,
            clientCertPem: _settings.clientCertPem,
            clientKeyPem: _settings.clientKeyPem,
          );
        // A self-signed broker the user accepted: its key is checked, and a
        // changed key fails the handshake, before the login is sent.
        if (pin != null) client.onBadCertificate = pinnedKeyCheck(pin);
      } on TlsException catch (e) {
        throw MqttRelayConnectException(MqttRelayConnectFailure.settings, '$e');
      }
    }
    client.connectionMessage = MqttConnectMessage()
        .withClientIdentifier(_clientId)
        .startClean();

    try {
      final connecting = client.connect(
        _settings.username.isEmpty ? null : _settings.username,
        _settings.password.isEmpty ? null : _settings.password,
      );
      await connecting.timeout(
        connectTimeout,
        onTimeout: () {
          // It can't be cancelled: drop the connection if it still succeeds.
          connecting.then((_) => client.disconnect()).ignore();
          throw TimeoutException('No answer from the broker', connectTimeout);
        },
      );
    } on TlsException catch (e) {
      // Also a failed TLS handshake (HandshakeException).
      throw MqttRelayConnectException(
        MqttRelayConnectFailure.certificate,
        '$e',
      );
    } on Exception catch (e) {
      throw MqttRelayConnectException(_failureOf(client), '$e');
    }
    if (client.connectionStatus?.state != MqttConnectionState.connected) {
      throw MqttRelayConnectException(_failureOf(client));
    }
    _connected = true;
    _updates = client.updates?.listen(_onUpdates);
    for (final topic in topics) {
      client.subscribe(topic, MqttQos.atLeastOnce);
    }
  }

  MqttRelayConnectFailure _failureOf(MqttServerClient client) =>
      _refusals.contains(client.connectionStatus?.reasonCode)
      ? MqttRelayConnectFailure.refused
      : MqttRelayConnectFailure.unreachable;

  void _onUpdates(List<MqttReceivedMessage<MqttMessage>> updates) {
    for (final update in updates) {
      final payload = update.payload;
      if (payload is! MqttPublishMessage) continue;
      final bytes = payload.payload.message;
      if (bytes == null || bytes.isEmpty) continue;
      if (!_messages.isClosed) {
        final message = (
          topic: update.topic ?? '',
          payload: Uint8List.fromList(bytes),
        );
        _messages.add(message);
      }
    }
  }

  void _onDisconnected() {
    _connected = false;
    if (!_disconnected.isCompleted) _disconnected.complete();
  }

  @override
  void publish(String topic, Uint8List payload) {
    final client = _client;
    if (!_connected ||
        client == null ||
        client.connectionStatus?.state != MqttConnectionState.connected) {
      throw const CarTransportException('Not connected to the MQTT broker.');
    }
    client.publishMessage(
      topic,
      MqttQos.atLeastOnce,
      typed.Uint8Buffer()..addAll(payload),
      retain: kMqttRelayRetain,
    );
  }

  @override
  void close() {
    _connected = false;
    unawaited(_updates?.cancel());
    _client?.onDisconnected = null;
    _client?.disconnect();
    if (!_disconnected.isCompleted) _disconnected.complete();
    unawaited(_messages.close());
  }
}

/// Secure channel frames over the relay: published on this client's device
/// topic, received on its client topic.
class _RelayFramePipe implements SecureFramePipe {
  _RelayFramePipe(this._client, this._deviceTopic, String clientTopic) {
    _subscription = _client.messages
        .where((m) => m.topic == clientTopic)
        .listen((m) => _frames.add(m.payload));
  }

  final MqttRelayClient _client;
  final String _deviceTopic;
  final _frames = StreamController<Uint8List>.broadcast();
  late final StreamSubscription<MqttRelayMessage> _subscription;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Future<void> send(Uint8List frame) async =>
      _client.publish(_deviceTopic, frame);

  void close() {
    unawaited(_subscription.cancel());
    unawaited(_frames.close());
  }
}

/// A [CarTransport] through an MQTT broker: the secure channel, end to end
/// with the device. Like the LAN it is the remote tier: the device sends the
/// basic state, accepts basic vehicle commands from a validated phone and
/// refuses advanced ones; system commands need Bluetooth.
///
/// Keeps itself connected: reconnects to the broker with a growing delay,
/// handshakes on connect, sends a heartbeat through the session every
/// `heartbeat_seconds` while the app is in the foreground, and handshakes
/// again when nothing arrived from the device for `receive_timeout_ms`.
/// [status] says what it is doing.
///
/// It also subscribes to the device's state topic: [sealedStates] gives the
/// retained sealed state, the last-known state while the device is offline.
class MqttCarTransport
    with WidgetsBindingObserver
    implements CarTransport, SealedStateSource {
  MqttCarTransport({
    required this.settings,
    required Future<ClientKey> clientKey,
    required PinnedDeviceIdentity device,
    required int platformId,
    required List<int> sourceDeviceId,
    MqttRelayClientFactory? clientFactory,
    math.Random? random,
    Duration heartbeat = const Duration(seconds: kMqttRelayHeartbeatSeconds),
    Duration receiveTimeout = const Duration(
      milliseconds: kMqttRelayReceiveTimeoutMs,
    ),
    Duration handshakeTimeout = const Duration(
      milliseconds: kSecureChannelHandshakeTimeoutMs,
    ),
    bool observeLifecycle = true,
  }) : _clientKey = clientKey,
       _device = device,
       _platformId = platformId,
       _sourceDeviceId = sourceDeviceId,
       _clientFactory = clientFactory ?? Mqtt5RelayClient.new,
       _random = random ?? math.Random.secure(),
       _heartbeat = heartbeat,
       _receiveTimeout = receiveTimeout,
       _handshakeTimeout = handshakeTimeout,
       _observeLifecycle = observeLifecycle {
    if (_observeLifecycle) WidgetsBinding.instance.addObserver(this);
    unawaited(_run());
  }

  /// The broker this transport connects to.
  final MqttBrokerSettings settings;

  final Future<ClientKey> _clientKey;
  final PinnedDeviceIdentity _device;
  final int _platformId;
  final List<int> _sourceDeviceId;
  final MqttRelayClientFactory _clientFactory;
  final math.Random _random;
  final Duration _heartbeat;
  final Duration _receiveTimeout;
  final Duration _handshakeTimeout;
  final bool _observeLifecycle;

  final _messages = StreamController<DeviceToApp>.broadcast();
  final _sealedStates = StreamController<Uint8List>.broadcast();
  final _status = ValueNotifier(MqttRelayStatus.connecting);
  final _stopped = Completer<void>();

  MqttRelayClient? _client;
  _RelayFramePipe? _pipe;
  SecureChannel? _channel;
  StreamSubscription<DeviceToApp>? _channelMessages;
  StreamSubscription<Uint8List>? _frames;
  StreamSubscription<MqttRelayMessage>? _stateMessages;
  Timer? _heartbeatTimer;
  Timer? _receiveTimer;
  Timer? _backgroundTimer;
  Timer? _retryTimer;
  Completer<void>? _retryWait;
  bool _foreground = true;
  bool _disposed = false;

  /// Heartbeat IDs start at 2^32 so they never collide with command IDs.
  Int64 _heartbeatMessageId = Int64.ONE << 32;

  /// How long the app stays connected to the device in the background before
  /// it stops its heartbeat. The device then sends state less often.
  static const backgroundHeartbeatGrace = Duration(seconds: 30);

  /// What the relay is doing.
  ValueListenable<MqttRelayStatus> get status => _status;

  @override
  TransportType get transportType => TransportType.mqtt;

  @override
  Stream<DeviceToApp> get messages => _messages.stream;

  @override
  Stream<Uint8List> get sealedStates => _sealedStates.stream;

  @override
  Future<void> send(AppToDevice message) async {
    if (message.hasSystemCommand() && !carriedRemotely(message)) {
      throw const CarTransportException(
        'This needs a Bluetooth connection to the car.',
      );
    }
    final channel = _channel;
    if (_disposed || channel == null) {
      throw CarTransportException(_status.value.message);
    }
    try {
      await channel.send(message);
    } on SecureHandshakeTimeoutException {
      _setStatus(MqttRelayStatus.deviceNotAnswering);
      throw CarTransportException(MqttRelayStatus.deviceNotAnswering.message);
    } on SecureChannelClosedException {
      throw CarTransportException(_status.value.message);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _backgroundTimer?.cancel();
      _backgroundTimer = null;
      if (!_foreground) {
        _foreground = true;
        _startHeartbeat();
      }
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _backgroundTimer ??= Timer(backgroundHeartbeatGrace, () {
        _backgroundTimer = null;
        _foreground = false;
        _heartbeatTimer?.cancel();
        _heartbeatTimer = null;
      });
    }
  }

  Future<void> _run() async {
    final ClientKey key;
    final String clientKeyId;
    try {
      key = await _clientKey;
      clientKeyId = await deviceKeyIdOf(key.publicKey);
    } catch (e) {
      dev.log('No client key: $e', name: 'MqttTransport');
      return;
    }
    final deviceTopic = mqttRelayTopic(
      kMqttRelayDeviceTopicTemplate,
      deviceKeyId: _device.keyId,
      clientKeyId: clientKeyId,
    );
    final clientTopic = mqttRelayTopic(
      kMqttRelayClientTopicTemplate,
      deviceKeyId: _device.keyId,
      clientKeyId: clientKeyId,
    );
    final stateTopic = sealedStateTopic(_device.keyId);

    var attempt = 0;
    while (!_disposed) {
      // A retry keeps showing why the last attempt failed, until one succeeds.
      if (!_status.value.isProblem) _setStatus(MqttRelayStatus.connecting);
      final client = _clientFactory(
        settings,
        mqttAppClientId(clientKeyId, _random),
      );
      _client = client;
      try {
        await client.connect([clientTopic, stateTopic]);
      } on MqttRelayConnectException catch (e) {
        client.close();
        _client = null;
        if (_disposed) return;
        dev.log('$e', name: 'MqttTransport');
        _setStatus(switch (e.failure) {
          MqttRelayConnectFailure.unreachable =>
            MqttRelayStatus.brokerUnreachable,
          MqttRelayConnectFailure.refused => MqttRelayStatus.brokerRefused,
          MqttRelayConnectFailure.certificate =>
            MqttRelayStatus.brokerCertificateRejected,
          MqttRelayConnectFailure.settings =>
            MqttRelayStatus.certificatesInvalid,
        });
        // Settings that don't parse won't get better by retrying.
        if (e.failure == MqttRelayConnectFailure.settings) return;
        await _wait(_retryDelay(attempt++));
        continue;
      }
      if (_disposed) {
        client.close();
        return;
      }
      attempt = 0;
      dev.log('Connected to the broker', name: 'MqttTransport');
      _setStatus(MqttRelayStatus.waitingForDevice);
      final pipe = _RelayFramePipe(client, deviceTopic, clientTopic);
      _pipe = pipe;
      _stateMessages = client.messages
          .where((m) => m.topic == stateTopic)
          .listen((m) {
            if (!_sealedStates.isClosed) _sealedStates.add(m.payload);
          });
      _frames = pipe.frames.listen((_) => _armReceiveTimeout());
      _openChannel(key);
      _startHeartbeat();
      _armReceiveTimeout();

      await Future.any([client.disconnected, _stopped.future]);
      _closeConnection();
      if (_disposed) return;
      dev.log('Broker connection lost', name: 'MqttTransport');
      await _wait(_retryDelay(attempt++));
    }
  }

  /// Opens a new secure channel on the current pipe. Its first message
  /// (the heartbeat) handshakes.
  void _openChannel(ClientKey key) {
    final pipe = _pipe;
    if (pipe == null) return;
    unawaited(_channelMessages?.cancel());
    unawaited(_channel?.dispose());
    final channel = SecureChannel(
      pipe: pipe,
      clientKey: key,
      device: _device,
      handshakeTimeout: _handshakeTimeout,
    );
    _channel = channel;
    _channelMessages = channel.messages.listen((message) {
      _setStatus(MqttRelayStatus.connected);
      if (!_messages.isClosed) _messages.add(message);
    });
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    if (!_foreground || _channel == null) return;
    _heartbeatTimer = Timer.periodic(_heartbeat, (_) => _sendHeartbeat());
    _sendHeartbeat();
  }

  void _sendHeartbeat() {
    final channel = _channel;
    if (_disposed || channel == null) return;
    final message = AppToDevice()
      ..messageId = _heartbeatMessageId++
      ..platformId = _platformId
      ..sourceDeviceId = _sourceDeviceId
      ..heartbeat = true;
    channel.send(message).catchError((Object e) {
      if (e is SecureHandshakeTimeoutException && channel == _channel) {
        _setStatus(MqttRelayStatus.deviceNotAnswering);
      }
    });
  }

  /// Restarts the wait for the next frame from the device. When it runs out,
  /// the session is taken for lost: a new channel handshakes again.
  void _armReceiveTimeout() {
    _receiveTimer?.cancel();
    if (_disposed || _pipe == null) return;
    _receiveTimer = Timer(_receiveTimeout, () async {
      if (_disposed || _pipe == null) return;
      dev.log(
        'Nothing from the device for ${_receiveTimeout.inSeconds} s',
        name: 'MqttTransport',
      );
      _setStatus(MqttRelayStatus.deviceNotAnswering);
      _openChannel(await _clientKey);
      _startHeartbeat();
      _armReceiveTimeout();
    });
  }

  void _closeConnection() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _receiveTimer?.cancel();
    _receiveTimer = null;
    unawaited(_frames?.cancel());
    _frames = null;
    unawaited(_stateMessages?.cancel());
    _stateMessages = null;
    unawaited(_channelMessages?.cancel());
    _channelMessages = null;
    unawaited(_channel?.dispose());
    _channel = null;
    _pipe?.close();
    _pipe = null;
    _client?.close();
    _client = null;
  }

  static Duration _retryDelay(int attempt) =>
      Duration(seconds: math.min(30, 1 << math.min(attempt, 5)));

  Future<void> _wait(Duration delay) {
    final wait = Completer<void>();
    _retryWait = wait;
    _retryTimer = Timer(delay, () {
      if (!wait.isCompleted) wait.complete();
    });
    return wait.future;
  }

  void _setStatus(MqttRelayStatus status) {
    if (_disposed) return;
    _status.value = status;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_observeLifecycle) WidgetsBinding.instance.removeObserver(this);
    _backgroundTimer?.cancel();
    _retryTimer?.cancel();
    final wait = _retryWait;
    if (wait != null && !wait.isCompleted) wait.complete();
    if (!_stopped.isCompleted) _stopped.complete();
    _closeConnection();
    // [_status] stays usable: listeners may still remove themselves.
    unawaited(_messages.close());
    unawaited(_sealedStates.close());
  }
}
