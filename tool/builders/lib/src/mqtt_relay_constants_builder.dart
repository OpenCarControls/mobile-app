import 'dart:convert';

import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// Generates the MQTT relay's constants (`[mqtt]` in `transport.toml`, see the
/// contracts' `docs/mqtt-relay.md`), with the limits of the broker settings
/// the app sends the device (`[mqtt.broker_settings]`) and the sealed retained
/// state (`[sealed_state]`, the contracts' `docs/sealed-state.md`).
class MqttRelayConstantsBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => const {
    'contracts/opencar/core/v1/transport.toml': [
      'lib/transport/mqtt_relay_constants.g.dart',
    ],
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final input = buildStep.inputId;
    final transport = TomlDocument.parse(
      await buildStep.readAsString(input),
    ).toMap();
    final mqtt = transport['mqtt'];
    if (mqtt is! Map<String, Object?>) {
      throw StateError('Expected [mqtt] to be a table.');
    }

    T value<T>(String key) {
      final value = mqtt[key];
      if (value is T) return value;
      throw StateError('Expected [mqtt.$key] to be a $T.');
    }

    final ints = <String, int>{
      'kMqttRelayQos': value<int>('qos'),
      'kMqttRelayAppClientIdRandomBytes': value<int>(
        'app_client_id_random_bytes',
      ),
      'kMqttRelayHeartbeatSeconds': value<int>('heartbeat_seconds'),
      'kMqttRelayReceiveTimeoutMs': value<int>('receive_timeout_ms'),
    };
    final strings = <String, String>{
      'kMqttRelayDeviceTopicTemplate': value<String>('device_topic_template'),
      'kMqttRelayClientTopicTemplate': value<String>('client_topic_template'),
      'kMqttRelayAppClientIdTemplate': value<String>('app_client_id_template'),
      'kMqttStateTopicTemplate': value<String>('state_topic_template'),
    };
    final retain = value<bool>('retain');
    final stateQos = value<int>('state_qos');

    final sealed = transport['sealed_state'];
    if (sealed is! Map<String, Object?>) {
      throw StateError('Expected [sealed_state] to be a table.');
    }
    int sealedInt(String key) => switch (sealed[key]) {
      final int value => value,
      _ => throw StateError('Expected [sealed_state.$key] to be an int.'),
    };
    if (sealed['aead'] != 'XChaCha20-Poly1305') {
      throw StateError('The app only opens XChaCha20-Poly1305 sealed states.');
    }
    final sealedInts = <String, int>{
      'kSealedStateKeyBytes': sealedInt('key_bytes'),
      'kSealedStateEpochBytes': sealedInt('epoch_bytes'),
      'kSealedStateNonceBytes': sealedInt('nonce_bytes'),
      'kSealedStateTagBytes': sealedInt('tag_bytes'),
      'kSealedStateMaxPlaintextBytes': sealedInt('max_plaintext_bytes'),
      'kSealedStateMinIntervalSeconds': sealedInt('min_interval_seconds'),
      'kSealedStateRefreshSeconds': sealedInt('refresh_seconds'),
      'kSealedStateMaxClockSkewSeconds': sealedInt('max_clock_skew_seconds'),
    };

    final broker = mqtt['broker_settings'];
    if (broker is! Map<String, Object?>) {
      throw StateError('Expected [mqtt.broker_settings] to be a table.');
    }
    int limit(String key) => switch (broker[key]) {
      final int value => value,
      _ => throw StateError(
        'Expected [mqtt.broker_settings.$key] to be an int.',
      ),
    };
    final brokerInts = <String, int>{
      'kMqttBrokerMaxUrlBytes': limit('max_url_bytes'),
      'kMqttBrokerMaxUsernameBytes': limit('max_username_bytes'),
      'kMqttBrokerMaxPasswordBytes': limit('max_password_bytes'),
      'kMqttBrokerMaxCaCertificateBytes': limit('max_ca_certificate_bytes'),
      'kMqttBrokerMaxClientCertificateBytes': limit(
        'max_client_certificate_bytes',
      ),
      'kMqttBrokerMaxClientPrivateKeyBytes': limit(
        'max_client_private_key_bytes',
      ),
      'kMqttBrokerPinnedPublicKeyBytes': limit('pinned_public_key_bytes'),
    };
    final roots = broker['public_roots'];
    if (roots is! List || roots.any((root) => root is! String)) {
      throw StateError(
        'Expected [mqtt.broker_settings.public_roots] to be a list of strings.',
      );
    }

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: ${input.path} [mqtt]')
      ..writeln();
    for (final MapEntry(:key, :value) in ints.entries) {
      buffer.writeln('const int $key = $value;');
    }
    buffer
      ..writeln('const bool kMqttRelayRetain = $retain;')
      ..writeln('const int kMqttStateQos = $stateQos;');
    for (final MapEntry(:key, :value) in strings.entries) {
      buffer.writeln('const String $key = ${jsonEncode(value)};');
    }
    buffer
      ..writeln()
      ..writeln('// [mqtt.broker_settings]');
    for (final MapEntry(:key, :value) in brokerInts.entries) {
      buffer.writeln('const int $key = $value;');
    }
    buffer
      ..writeln(
        'const List<String> kMqttBrokerPublicRoots = ${jsonEncode(roots)};',
      )
      ..writeln()
      ..writeln('// [sealed_state]');
    for (final MapEntry(:key, :value) in sealedInts.entries) {
      buffer.writeln('const int $key = $value;');
    }

    await buildStep.writeAsString(
      AssetId(input.package, 'lib/transport/mqtt_relay_constants.g.dart'),
      buffer.toString(),
    );
  }
}
