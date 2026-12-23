import 'dart:convert';

import 'package:build/build.dart';
import 'package:toml/toml.dart';

/// Generates the firmware update's constants (`[firmware_update]` in
/// `transport.toml`, see the contracts' `docs/firmware-update.md`).
class FirmwareUpdateConstantsBuilder implements Builder {
  @override
  Map<String, List<String>> get buildExtensions => const {
    'contracts/opencar/core/v1/transport.toml': [
      'lib/firmware/firmware_update_constants.g.dart',
    ],
  };

  @override
  Future<void> build(BuildStep buildStep) async {
    final input = buildStep.inputId;
    final transport = TomlDocument.parse(
      await buildStep.readAsString(input),
    ).toMap();
    final section = transport['firmware_update'];
    if (section is! Map<String, Object?>) {
      throw StateError('Expected [firmware_update] to be a table.');
    }

    T value<T>(String key) => switch (section[key]) {
      final T value => value,
      _ => throw StateError('Expected [firmware_update.$key] to be a $T.'),
    };

    final buffer = StringBuffer()
      ..writeln('// GENERATED CODE - DO NOT MODIFY BY HAND.')
      ..writeln('// Source: ${input.path} [firmware_update]')
      ..writeln()
      ..writeln(
        'const int kFirmwareMaxDataBytes = ${value<int>('max_data_bytes')};',
      )
      ..writeln(
        'const int kFirmwareMaxDataInFlight = '
        '${value<int>('max_data_in_flight')};',
      )
      ..writeln(
        'const int kFirmwareAnswerTimeoutMs = '
        '${value<int>('answer_timeout_ms')};',
      )
      ..writeln(
        'const int kFirmwareFinishTimeoutMs = '
        '${value<int>('finish_timeout_ms')};',
      )
      ..writeln(
        'const String kFirmwarePackageExtension = '
        '${jsonEncode(value<String>('package_extension'))};',
      );

    await buildStep.writeAsString(
      AssetId(input.package, 'lib/firmware/firmware_update_constants.g.dart'),
      buffer.toString(),
    );
  }
}
