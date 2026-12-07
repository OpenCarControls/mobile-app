import 'dart:convert';

import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// Generates the MQTT relay's constants (`[mqtt]` in `transport.toml`, see the
/// contracts' `docs/mqtt-relay.md`).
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
    };
    final retain = value<bool>('retain');

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: ${input.path} [mqtt]')
      ..writeln();
    for (final MapEntry(:key, :value) in ints.entries) {
      buffer.writeln('const int $key = $value;');
    }
    buffer.writeln('const bool kMqttRelayRetain = $retain;');
    for (final MapEntry(:key, :value) in strings.entries) {
      buffer.writeln('const String $key = ${jsonEncode(value)};');
    }

    await buildStep.writeAsString(
      AssetId(input.package, 'lib/transport/mqtt_relay_constants.g.dart'),
      buffer.toString(),
    );
  }
}
