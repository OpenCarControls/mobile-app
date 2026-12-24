import 'dart:async';
import 'dart:collection';
import 'dart:developer' as dev;
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:open_car_app/firmware/firmware_update_constants.g.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/firmware.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/device_identity.dart' show sameBytes;

/// Reads a downloaded package and checks that it is whole. Throws a
/// [FormatException] otherwise. The signature is for the device to check: it
/// doesn't trust the app for that.
Future<(FirmwarePackage, FirmwareManifest)> readFirmwarePackage(
  List<int> bytes,
) async {
  final FirmwarePackage package;
  final FirmwareManifest manifest;
  try {
    package = FirmwarePackage.fromBuffer(bytes);
    manifest = FirmwareManifest.fromBuffer(package.signedManifest.manifest);
  } on Exception {
    throw const FormatException('Not a firmware package.');
  }
  final hash = await Sha256().hash(package.image);
  if (package.image.isEmpty ||
      manifest.imageSize != package.image.length ||
      !sameBytes(manifest.imageSha256, hash.bytes)) {
    throw const FormatException('The firmware package is damaged.');
  }
  return (package, manifest);
}

/// Why the device refused a step of the update, if it gave a reason.
FirmwareRefusalReason? firmwareRefusalOf(Object error) {
  if (error is! CommandRejectedException) return null;
  final result = error.response.systemResult;
  return result.hasFirmwareRefusal() ? result.firmwareRefusal.reason : null;
}

/// The device made no headway: every way to go on was tried.
class FirmwareTransferStalledException implements Exception {
  const FirmwareTransferStalledException();
}

/// The user gave the update up.
class FirmwareTransferCancelledException implements Exception {
  const FirmwareTransferCancelledException();
}

/// Sends a package to the device: see "The transfer" in the contracts'
/// `docs/firmware-update.md`. It goes on from where the device is after a lost
/// piece or a lost connection.
class FirmwareTransfer {
  FirmwareTransfer({
    required this.package,
    required this.allowPlatformChange,
    required this.send,
    required this.waitForDevice,
    required this.onProgress,
  });

  final FirmwarePackage package;

  /// The user moves the device to another car.
  final bool allowPlatformChange;

  /// Sends a command and completes with the device's answer, or throws
  /// ([CommandRejectedException], [TimeoutException], or the link's error).
  final Future<CommandResponse> Function(SystemCommand, Duration timeout) send;

  /// Completes once the device is connected, or throws when it doesn't come
  /// back.
  final Future<void> Function() waitForDevice;

  /// Called with the part of the image the device has stored, from 0 to 1.
  final void Function(double) onProgress;

  /// Times in a row that starting again may lead nowhere.
  static const _maxStalls = 5;
  static const _answerTimeout = Duration(
    milliseconds: kFirmwareAnswerTimeoutMs,
  );

  bool _cancelled = false;

  /// Stops sending. [run] throws a [FirmwareTransferCancelledException].
  void cancel() => _cancelled = true;

  /// Sends the image, then has the device install it. Completes when the
  /// device is about to restart into it.
  Future<void> run() async {
    var stored = -1;
    var stalls = 0;
    void headway(int offset) {
      if (offset <= stored) return;
      stored = offset;
      stalls = 0;
    }

    while (true) {
      _checkCancelled();
      try {
        final from = await _start();
        headway(from);
        await _sendFrom(from, onStored: headway);
        break;
      } catch (e) {
        if (!_canGoOn(e)) rethrow;
        dev.log('Going on after: $e', name: 'FirmwareTransfer');
        if (++stalls > _maxStalls) {
          throw const FirmwareTransferStalledException();
        }
      }
      await waitForDevice();
    }
    _checkCancelled();
    await _finish();
  }

  void _checkCancelled() {
    if (_cancelled) throw const FirmwareTransferCancelledException();
  }

  /// Whether starting again can help: a lost piece, answer or connection, or
  /// a device that restarted meanwhile. A refusal for any other reason stays.
  static bool _canGoOn(Object error) {
    if (error is FirmwareTransferCancelledException) return false;
    if (error is! CommandRejectedException) return error is Exception;
    return switch (firmwareRefusalOf(error)) {
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_WRONG_OFFSET ||
      FirmwareRefusalReason.FIRMWARE_REFUSAL_REASON_NOT_STARTED => true,
      _ => false,
    };
  }

  /// Starts the update or takes it up again. Returns where to go on from.
  Future<int> _start() async {
    final response = await send(
      SystemCommand(
        startFirmwareUpdate: StartFirmwareUpdateCommand(
          signedManifest: package.signedManifest,
          allowPlatformChange: allowPlatformChange,
        ),
      ),
      _answerTimeout,
    );
    return response.systemResult.firmwareUpdate.nextOffset;
  }

  Future<void> _sendFrom(
    int offset, {
    required void Function(int) onStored,
  }) async {
    final image = package.image;
    final waiting = Queue<Future<CommandResponse>>();
    onProgress(offset / image.length);
    try {
      while (offset < image.length || waiting.isNotEmpty) {
        _checkCancelled();
        while (offset < image.length &&
            waiting.length < kFirmwareMaxDataInFlight) {
          final end = min(offset + kFirmwareMaxDataBytes, image.length);
          final answer = send(
            SystemCommand(
              firmwareData: FirmwareDataCommand(
                offset: offset,
                data: image.sublist(offset, end),
              ),
            ),
            _answerTimeout,
          );
          // One that fails while another is waited for isn't an uncaught error.
          answer.ignore();
          waiting.add(answer);
          offset = end;
        }
        final answer = await waiting.removeFirst();
        final stored = answer.systemResult.firmwareUpdate.nextOffset;
        onStored(stored);
        onProgress(stored / image.length);
      }
    } finally {
      // What is still under way must not mix with a new start.
      await Future.wait([
        for (final answer in waiting)
          answer.then<void>((_) {}, onError: (Object _) {}),
      ]);
    }
  }

  Future<void> _finish() async {
    try {
      await send(
        SystemCommand(finishFirmwareUpdate: FinishFirmwareUpdateCommand()),
        const Duration(milliseconds: kFirmwareFinishTimeoutMs),
      );
    } on CommandRejectedException {
      rethrow;
    } on Exception catch (e) {
      // The answer can get lost in the restart. What the device runs next
      // tells.
      dev.log('No answer to the finish: $e', name: 'FirmwareTransfer');
    }
  }
}
