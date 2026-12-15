import 'dart:convert';

import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// `lib/config/debug_server_config.g.dart`, from `[debug_server]` in
/// `config.toml` (or `config.toml.example` when there is none). Nothing about
/// the MQTT broker is compiled in: the user sets it per vehicle.
class DebugServerConfigBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => const {
    'config.toml.example': ['lib/config/debug_server_config.g.dart'],
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    // Always read the example file for defaults.
    final exampleId = buildStep.inputId;
    var source = await buildStep.readAsString(exampleId);

    // If a local config.toml exists, use it instead (developer / CI override).
    final overrideId = AssetId(exampleId.package, 'config.toml');
    if (await buildStep.canRead(overrideId)) {
      source = await buildStep.readAsString(overrideId);
    }

    final config = TomlDocument.parse(source).toMap();
    final debugServer = _map(config['debug_server'], 'debug_server');
    final debugHost = _string(debugServer['host'], 'debug_server.host');
    final debugPort = _int(debugServer['port'], 'debug_server.port');
    final debugPollingIntervalMs = _int(
      debugServer['polling_interval_ms'],
      'debug_server.polling_interval_ms',
    );

    final outputId = AssetId(
      exampleId.package,
      'lib/config/debug_server_config.g.dart',
    );

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: config.toml (or config.toml.example as fallback)')
      ..writeln()
      ..writeln('// Debug HTTP server (used only in debug builds).')
      ..writeln('const String kDebugServerHost = ${jsonEncode(debugHost)};')
      ..writeln('const int kDebugServerPort = $debugPort;')
      ..writeln(
        'const int kDebugServerPollingIntervalMs = $debugPollingIntervalMs;',
      );

    await buildStep.writeAsString(outputId, buffer.toString());
  }

  Map<String, Object?> _map(Object? value, String field) {
    if (value is Map<String, Object?>) return value;
    throw StateError('Expected [$field] to be a table.');
  }

  String _string(Object? value, String field) {
    if (value is String) return value;
    throw StateError('Expected [$field] to be a string.');
  }

  int _int(Object? value, String field) {
    if (value is int) return value;
    throw StateError('Expected [$field] to be an int.');
  }
}
