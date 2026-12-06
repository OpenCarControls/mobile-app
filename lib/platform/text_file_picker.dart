import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A small text file the user picked.
class PickedTextFile {
  const PickedTextFile({required this.name, required this.text});

  /// The file's name, for display only. May be empty.
  final String name;
  final String text;
}

/// Why a file couldn't be picked, in words for the user.
class TextFilePickerException implements Exception {
  const TextFilePickerException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Opens the system file picker for one small text file, like a certificate
/// in PEM. Android only: `MainActivity` answers the channel, and the picker
/// gives the app access to that one file, with no storage permission.
class TextFilePicker {
  const TextFilePicker();

  static const _channel = MethodChannel('opencar/files');

  /// The picked file, or null when the user backed out.
  Future<PickedTextFile?> pick() async {
    try {
      final picked = await _channel.invokeMapMethod<String, String>(
        'pickTextFile',
      );
      if (picked == null) return null;
      return PickedTextFile(
        name: picked['name'] ?? '',
        text: picked['text'] ?? '',
      );
    } on PlatformException catch (e) {
      throw TextFilePickerException(switch (e.code) {
        'too_large' => 'That file is too large for a certificate or key.',
        'busy' => 'A file is already being picked.',
        _ => "Couldn't read the file: ${e.message ?? e.code}",
      });
    } on MissingPluginException {
      throw const TextFilePickerException(
        "This device can't open a file picker.",
      );
    }
  }
}

/// The picker screens use; tests override it.
final textFilePickerProvider = Provider<TextFilePicker>(
  (_) => const TextFilePicker(),
);
