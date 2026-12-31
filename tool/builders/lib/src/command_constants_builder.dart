import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// Generates how long the app waits for a command's answer on each transport
/// (`[commands.response_timeout_ms]` in `transport.toml`, see the contracts'
/// `docs/commands.md`).
class CommandConstantsBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => const {
    'contracts/opencar/core/v1/transport.toml': [
      'lib/transport/command_constants.g.dart',
    ],
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final input = buildStep.inputId;
    final transport = TomlDocument.parse(
      await buildStep.readAsString(input),
    ).toMap();
    final timeouts = switch (transport['commands']) {
      {'response_timeout_ms': final Map<String, Object?> timeouts} => timeouts,
      _ => throw StateError(
        'Expected [commands.response_timeout_ms] to be a table.',
      ),
    };
    int timeout(String key) => switch (timeouts[key]) {
      final int value => value,
      _ => throw StateError(
        'Expected [commands.response_timeout_ms.$key] to be an int.',
      ),
    };

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: ${input.path} [commands]')
      ..writeln()
      ..writeln('const int kCommandResponseTimeoutBleMs = ${timeout('ble')};')
      ..writeln('const int kCommandResponseTimeoutLanMs = ${timeout('lan')};')
      ..writeln(
        'const int kCommandResponseTimeoutMqttMs = ${timeout('mqtt')};',
      );

    await buildStep.writeAsString(
      AssetId(input.package, 'lib/transport/command_constants.g.dart'),
      buffer.toString(),
    );
  }
}
