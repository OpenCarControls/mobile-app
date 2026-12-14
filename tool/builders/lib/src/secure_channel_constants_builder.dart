import 'dart:convert';

import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// Generates the secure channel constants (`[secure_channel]` in
/// `transport.toml`, see the contracts' `docs/secure-channel.md`). They don't
/// depend on the vehicle, so they get their own file.
class SecureChannelConstantsBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => const {
    'contracts/opencar/core/v1/transport.toml': [
      'lib/secure/secure_channel_constants.g.dart',
    ],
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final input = buildStep.inputId;
    final transport = TomlDocument.parse(
      await buildStep.readAsString(input),
    ).toMap();
    final section = transport['secure_channel'];
    if (section is! Map<String, Object?>) {
      throw StateError('Expected [secure_channel] to be a table.');
    }

    String string(String key) {
      final value = section[key];
      if (value is String) return value;
      throw StateError('Expected [secure_channel.$key] to be a string.');
    }

    int integer(String key) {
      final value = section[key];
      if (value is int) return value;
      throw StateError('Expected [secure_channel.$key] to be an int.');
    }

    // TOML key -> Dart name, in the order they are written.
    const ints = {
      'key_id_bytes': 'kSecureChannelKeyIdBytes',
      'frame_type_handshake_init': 'kSecureFrameTypeHandshakeInit',
      'frame_type_handshake_response': 'kSecureFrameTypeHandshakeResponse',
      'frame_type_transport': 'kSecureFrameTypeTransport',
      'frame_type_sealed_state': 'kSecureFrameTypeSealedState',
      'frame_type_unknown_session': 'kSecureFrameTypeUnknownSession',
      'session_id_bytes': 'kSecureChannelSessionIdBytes',
      'counter_bytes': 'kSecureChannelCounterBytes',
      'replay_window': 'kSecureChannelReplayWindow',
      'max_plaintext_bytes': 'kSecureChannelMaxPlaintextBytes',
      'stream_length_prefix_bytes': 'kSecureChannelStreamLengthPrefixBytes',
      'max_sessions': 'kSecureChannelMaxSessions',
      'max_sessions_per_client': 'kSecureChannelMaxSessionsPerClient',
      'idle_timeout_seconds': 'kSecureChannelIdleTimeoutSeconds',
      'max_session_seconds': 'kSecureChannelMaxSessionSeconds',
      'max_session_messages': 'kSecureChannelMaxSessionMessages',
      'handshake_timeout_ms': 'kSecureChannelHandshakeTimeoutMs',
      'max_client_label_bytes': 'kSecureChannelMaxClientLabelBytes',
    };

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: ${input.path} [secure_channel]')
      ..writeln()
      ..writeln(
        'const String kSecureChannelProtocol = '
        '${jsonEncode(string('protocol'))};',
      )
      ..writeln(
        'const String kSecureChannelPrologueLabel = '
        '${jsonEncode(string('prologue_label'))};',
      );
    for (final MapEntry(key: key, value: name) in ints.entries) {
      buffer.writeln('const int $name = ${integer(key)};');
    }

    await buildStep.writeAsString(
      AssetId(input.package, 'lib/secure/secure_channel_constants.g.dart'),
      buffer.toString(),
    );
  }
}
