/// The secure channel's frames, the same bytes on every transport (see the
/// contracts' `docs/secure-channel.md`, "Frames"): a type byte, the session
/// ID, then what the type carries. Also the replay window and the length
/// framing of stream transports. Pure Dart.
library;

import 'dart:typed_data';

import 'package:open_car_app/secure/noise_ik.dart';
import 'package:open_car_app/secure/secure_channel_constants.g.dart';

const _headerBytes = 1 + kSecureChannelSessionIdBytes;
const _transportHeaderBytes = _headerBytes + kSecureChannelCounterBytes;

/// A parsed frame. [parseSecureFrame] returns null for anything malformed,
/// which is dropped without an answer.
sealed class SecureFrame {
  const SecureFrame(this.sessionId);

  /// The 4-byte session ID, as an unsigned big-endian integer.
  final int sessionId;
}

/// Type 1, client → device: Noise message 1.
class HandshakeInitFrame extends SecureFrame {
  const HandshakeInitFrame(super.sessionId, this.message);
  final Uint8List message;
}

/// Type 2, device → client: Noise message 2.
class HandshakeResponseFrame extends SecureFrame {
  const HandshakeResponseFrame(super.sessionId, this.message);
  final Uint8List message;
}

/// Type 3, both directions: the counter (the Noise nonce) and the ciphertext
/// with its tag.
class TransportFrame extends SecureFrame {
  const TransportFrame(super.sessionId, this.counter, this.ciphertext);
  final int counter;
  final Uint8List ciphertext;
}

/// Type 5, device → client: the device has no such session on this
/// connection. Not authenticated: only a hint to handshake again.
class UnknownSessionFrame extends SecureFrame {
  const UnknownSessionFrame(super.sessionId);
}

Uint8List _header(int type, int sessionId, int extra) {
  final frame = Uint8List(_headerBytes + extra);
  frame[0] = type;
  ByteData.sublistView(frame).setUint32(1, sessionId);
  return frame;
}

/// A handshake init frame carrying Noise [message1].
Uint8List encodeHandshakeInit(int sessionId, List<int> message1) =>
    _header(kSecureFrameTypeHandshakeInit, sessionId, message1.length)
      ..setAll(_headerBytes, message1);

/// A transport frame with [counter] and [ciphertext] (tag included).
Uint8List encodeTransport(int sessionId, int counter, List<int> ciphertext) {
  final frame = _header(
    kSecureFrameTypeTransport,
    sessionId,
    kSecureChannelCounterBytes + ciphertext.length,
  );
  ByteData.sublistView(frame).setUint64(_headerBytes, counter);
  return frame..setAll(_transportHeaderBytes, ciphertext);
}

/// [frame] parsed, or null when it is too short, has the wrong length for its
/// type, or a type the client doesn't take (including a handshake init, which
/// only the device receives).
SecureFrame? parseSecureFrame(List<int> frame) {
  if (frame.length < _headerBytes) return null;
  final bytes = frame is Uint8List ? frame : Uint8List.fromList(frame);
  final data = ByteData.sublistView(bytes);
  final sessionId = data.getUint32(1);
  final rest = bytes.sublist(_headerBytes);
  return switch (bytes[0]) {
    kSecureFrameTypeHandshakeResponse when rest.length == kNoiseMessage2Bytes =>
      HandshakeResponseFrame(sessionId, rest),
    kSecureFrameTypeTransport
        when rest.length >= kSecureChannelCounterBytes + kNoiseTagBytes &&
            rest.length <=
                kSecureChannelCounterBytes +
                    kSecureChannelMaxPlaintextBytes +
                    kNoiseTagBytes =>
      TransportFrame(
        sessionId,
        data.getUint64(_headerBytes),
        bytes.sublist(_transportHeaderBytes),
      ),
    kSecureFrameTypeUnknownSession when rest.isEmpty => UnknownSessionFrame(
      sessionId,
    ),
    _ => null,
  };
}

/// The receiver's sliding window over transport counters
/// (`replay_window`, as in WireGuard): it accepts a counter ahead of the
/// highest seen, or behind it within the window and not seen before. Check
/// with [mayAccept] before decrypting, and [accept] only once the frame
/// decrypted.
class ReplayWindow {
  int _highest = -1;
  final _seen = <int>{};

  /// Whether [counter] is new and within the window.
  bool mayAccept(int counter) {
    if (counter < 0) return false;
    if (counter > _highest) return true;
    if (_highest - counter >= kSecureChannelReplayWindow) return false;
    return !_seen.contains(counter);
  }

  /// Records [counter] as received.
  void accept(int counter) {
    if (!mayAccept(counter)) return;
    _seen.add(counter);
    if (counter > _highest) {
      _highest = counter;
      _seen.removeWhere((c) => _highest - c >= kSecureChannelReplayWindow);
    }
  }
}

/// [frame] with the 2-byte big-endian length prefix of stream transports.
Uint8List encodeStreamFrame(List<int> frame) {
  final max = (1 << (8 * kSecureChannelStreamLengthPrefixBytes)) - 1;
  if (frame.length > max) {
    throw ArgumentError.value(frame.length, 'frame', 'longer than $max bytes');
  }
  final out = Uint8List(kSecureChannelStreamLengthPrefixBytes + frame.length);
  ByteData.sublistView(out).setUint16(0, frame.length);
  return out..setAll(kSecureChannelStreamLengthPrefixBytes, frame);
}

/// Splits a byte stream (TCP) into frames, each prefixed with its 2-byte
/// big-endian length. Feed it the bytes as they arrive; it returns the frames
/// that are complete.
class StreamFrameDecoder {
  final _buffer = BytesBuilder();

  /// The frames completed by [chunk], in order.
  List<Uint8List> add(List<int> chunk) {
    _buffer.add(chunk);
    var bytes = _buffer.takeBytes();
    final frames = <Uint8List>[];
    var offset = 0;
    while (bytes.length - offset >= kSecureChannelStreamLengthPrefixBytes) {
      final length = ByteData.sublistView(bytes).getUint16(offset);
      final start = offset + kSecureChannelStreamLengthPrefixBytes;
      if (bytes.length - start < length) break;
      frames.add(bytes.sublist(start, start + length));
      offset = start + length;
    }
    if (offset < bytes.length) _buffer.add(bytes.sublist(offset));
    bytes = Uint8List(0);
    return frames;
  }
}
