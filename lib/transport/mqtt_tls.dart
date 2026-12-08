import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/dart.dart';

/// The TLS context of the MQTT connection. With [caPem] it trusts only that
/// CA, the one the broker's certificate must chain to. With [pinned] it trusts
/// no authority at all: the connection checks the broker's key itself, with
/// [pinnedKeyCheck] as `onBadCertificate`. Otherwise it trusts the phone's
/// usual certificate authorities (a hosted broker with a public certificate).
/// With [clientCertPem] and [clientKeyPem] the app also presents its own
/// certificate (mTLS). All PEM.
///
/// Throws a [TlsException] when a PEM doesn't parse or the key doesn't match.
SecurityContext mqttSecurityContext({
  String caPem = '',
  bool pinned = false,
  String clientCertPem = '',
  String clientKeyPem = '',
}) {
  final context = SecurityContext(withTrustedRoots: caPem.isEmpty && !pinned);
  if (caPem.isNotEmpty) {
    context.setTrustedCertificatesBytes(utf8.encode(caPem));
  }
  if (clientCertPem.isNotEmpty) {
    context
      ..useCertificateChainBytes(utf8.encode(clientCertPem))
      ..usePrivateKeyBytes(utf8.encode(clientKeyPem));
  }
  return context;
}

/// The `onBadCertificate` of a connection to a broker whose key the user
/// accepted: the certificate is accepted when its public key's SHA-256 is
/// [pinnedKeySha256] (hex), whoever issued it and whatever name it has, like
/// the device does. Anything else is refused before the MQTT login is sent.
bool Function(Object? certificate) pinnedKeyCheck(String pinnedKeySha256) {
  final pin = pinnedKeySha256.toLowerCase();
  return (certificate) {
    if (certificate is! X509Certificate) return false;
    return certificatePublicKeySha256Hex(certificate.der) == pin;
  };
}

/// The DER of each PEM block labelled [label] in [pem], in order. Blocks that
/// don't decode are skipped.
List<Uint8List> pemBlocks(String pem, {String label = 'CERTIFICATE'}) {
  final block = RegExp(
    '-----BEGIN $label-----([A-Za-z0-9+/=\\s]*)-----END $label-----',
  );
  return [
    for (final match in block.allMatches(pem))
      if (_base64(match.group(1)!) case final der?) der,
  ];
}

/// The DER of the first private key in [pem] (PKCS#8, PKCS#1 or SEC1), or
/// null. An encrypted key isn't decoded: the device can't use it.
Uint8List? privateKeyDer(String pem) {
  final block = RegExp(
    '-----BEGIN ((?:RSA |EC )?PRIVATE KEY)-----([A-Za-z0-9+/=\\s]*)'
    r'-----END \1-----',
  ).firstMatch(pem);
  return block == null ? null : _base64(block.group(2)!);
}

Uint8List? _base64(String body) {
  try {
    final der = base64.decode(body.replaceAll(RegExp(r'\s'), ''));
    return der.isEmpty ? null : der;
  } on FormatException {
    return null;
  }
}

/// A DER element in a buffer: its tag, and where its value starts and ends.
typedef _Tlv = ({int tag, int start, int end});

_Tlv? _readTlv(Uint8List der, int offset, int limit) {
  if (offset + 2 > limit) return null;
  final tag = der[offset];
  // X.509 only uses one-byte tags.
  if (tag & 0x1f == 0x1f) return null;
  var length = der[offset + 1];
  var start = offset + 2;
  if (length & 0x80 != 0) {
    final count = length & 0x7f;
    if (count == 0 || count > 3 || start + count > limit) return null;
    length = 0;
    for (var i = 0; i < count; i++) {
      length = length << 8 | der[start + i];
    }
    start += count;
  }
  final end = start + length;
  if (end > limit) return null;
  return (tag: tag, start: start, end: end);
}

const _sequence = 0x30;
const _integer = 0x02;
const _version = 0xa0;

/// The DER of a certificate's SubjectPublicKeyInfo, or null when [der] isn't
/// an X.509 certificate.
Uint8List? certificateSpki(Uint8List der) {
  final certificate = _readTlv(der, 0, der.length);
  if (certificate == null || certificate.tag != _sequence) return null;
  final tbs = _readTlv(der, certificate.start, certificate.end);
  if (tbs == null || tbs.tag != _sequence) return null;
  var offset = tbs.start;
  var field = _readTlv(der, offset, tbs.end);
  if (field != null && field.tag == _version) {
    offset = field.end;
    field = _readTlv(der, offset, tbs.end);
  }
  // serialNumber, signature, issuer, validity, subject, then the key.
  const before = [_integer, _sequence, _sequence, _sequence, _sequence];
  for (final tag in before) {
    if (field == null || field.tag != tag) return null;
    offset = field.end;
    field = _readTlv(der, offset, tbs.end);
  }
  if (field == null || field.tag != _sequence) return null;
  return Uint8List.sublistView(der, offset, field.end);
}

/// The SHA-256 of a certificate's public key (its DER SubjectPublicKeyInfo),
/// in lowercase hex: what `MqttBrokerTrust.pinned_public_key_sha256` holds.
/// Null when [der] isn't an X.509 certificate.
String? certificatePublicKeySha256Hex(Uint8List der) {
  final spki = certificateSpki(der);
  return spki == null ? null : hex(sha256(spki));
}

Uint8List sha256(List<int> bytes) =>
    Uint8List.fromList(const DartSha256().hashSync(bytes).bytes);

/// Lowercase hex, without separators.
String hex(List<int> bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

/// [bytes] parsed from hex, or null.
Uint8List? fromHex(String text) {
  if (text.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(text)) {
    return null;
  }
  return Uint8List.fromList([
    for (var i = 0; i < text.length; i += 2)
      int.parse(text.substring(i, i + 2), radix: 16),
  ]);
}

/// A fingerprint as people compare them: uppercase hex pairs and colons, like
/// `openssl x509 -fingerprint -sha256`.
String colonFingerprint(List<int> bytes) => [
  for (final b in bytes) b.toRadixString(16).padLeft(2, '0').toUpperCase(),
].join(':');
