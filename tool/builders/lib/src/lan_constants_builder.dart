import 'dart:convert';

import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// Generates LAN direct's constants (`[lan]` in `transport.toml`, see the
/// contracts' `docs/lan.md`).
class LanConstantsBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => const {
    'contracts/opencar/core/v1/transport.toml': [
      'lib/transport/lan_constants.g.dart',
    ],
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final input = buildStep.inputId;
    final transport = TomlDocument.parse(
      await buildStep.readAsString(input),
    ).toMap();
    final lan = transport['lan'];
    if (lan is! Map<String, Object?>) {
      throw StateError('Expected [lan] to be a table.');
    }

    Map<String, Object?> table(String key) {
      final value = lan[key];
      if (value is Map<String, Object?>) return value;
      throw StateError('Expected [lan.$key] to be a table.');
    }

    T value<T>(Map<String, Object?> section, String path, String key) {
      final value = section[key];
      if (value is T) return value;
      throw StateError('Expected [$path.$key] to be a $T.');
    }

    final mdns = table('mdns');
    final udp = table('udp_discovery');
    final order = value<List<Object?>>(lan, 'lan', 'discovery_order');

    final ints = <String, int>{
      'kLanTcpPort': value<int>(lan, 'lan', 'tcp_port'),
      'kLanMaxClients': value<int>(lan, 'lan', 'max_clients'),
      'kLanProtocolVersion': value<int>(lan, 'lan', 'protocol_version'),
      'kLanConnectTimeoutMs': value<int>(lan, 'lan', 'connect_timeout_ms'),
      'kLanKeepaliveSeconds': value<int>(lan, 'lan', 'keepalive_seconds'),
      'kLanSystemStateRepeatMs': value<int>(
        lan,
        'lan',
        'system_state_repeat_ms',
      ),
      'kLanReceiveTimeoutMs': value<int>(lan, 'lan', 'receive_timeout_ms'),
      'kLanMdnsBrowseTimeoutMs': value<int>(
        mdns,
        'lan.mdns',
        'browse_timeout_ms',
      ),
      'kLanUdpDiscoveryPort': value<int>(udp, 'lan.udp_discovery', 'port'),
      'kLanProbeBytes': value<int>(udp, 'lan.udp_discovery', 'probe_bytes'),
      'kLanReplyBytes': value<int>(udp, 'lan.udp_discovery', 'reply_bytes'),
      'kLanProbeCount': value<int>(udp, 'lan.udp_discovery', 'probe_count'),
      'kLanProbeIntervalMs': value<int>(
        udp,
        'lan.udp_discovery',
        'probe_interval_ms',
      ),
      'kLanReplyTimeoutMs': value<int>(
        udp,
        'lan.udp_discovery',
        'reply_timeout_ms',
      ),
    };
    final strings = <String, String>{
      'kLanMdnsService': value<String>(mdns, 'lan.mdns', 'service'),
      'kLanMdnsTxtDeviceId': value<String>(
        mdns,
        'lan.mdns',
        'txt_key_device_id',
      ),
      'kLanMdnsTxtVersion': value<String>(mdns, 'lan.mdns', 'txt_key_version'),
      'kLanProbeMagic': value<String>(udp, 'lan.udp_discovery', 'probe_magic'),
      'kLanReplyMagic': value<String>(udp, 'lan.udp_discovery', 'reply_magic'),
    };

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: ${input.path} [lan]')
      ..writeln();
    for (final MapEntry(:key, :value) in ints.entries) {
      buffer.writeln('const int $key = $value;');
    }
    for (final MapEntry(:key, :value) in strings.entries) {
      buffer.writeln('const String $key = ${jsonEncode(value)};');
    }
    buffer.writeln(
      'const List<String> kLanDiscoveryOrder = '
      '${jsonEncode(order.cast<String>())};',
    );

    await buildStep.writeAsString(
      AssetId(input.package, 'lib/transport/lan_constants.g.dart'),
      buffer.toString(),
    );
  }
}
