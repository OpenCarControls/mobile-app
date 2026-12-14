/// Checks a broker's TLS certificate before anything is sent to it, the way a
/// browser does: trusted by the phone's certificate authorities, or shown to
/// the user to accept (see "Trusting the broker" in `docs/mqtt-relay.md`).
library;

import 'dart:async';
import 'dart:io';

import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/transport/mqtt_tls.dart';

/// A broker's certificate, as shown to the user before trusting it.
class BrokerCertificate {
  const BrokerCertificate({
    required this.subject,
    required this.issuer,
    required this.notBefore,
    required this.notAfter,
    required this.sha256,
    required this.publicKeySha256,
  });

  /// From the certificate the broker presented. Null when it isn't an X.509
  /// certificate the app can read.
  static BrokerCertificate? of(X509Certificate certificate) {
    final der = certificate.der;
    final key = certificatePublicKeySha256Hex(der);
    if (key == null) return null;
    return BrokerCertificate(
      subject: certificate.subject,
      issuer: certificate.issuer,
      notBefore: certificate.startValidity,
      notAfter: certificate.endValidity,
      sha256: _sha256Hex(der),
      publicKeySha256: key,
    );
  }

  /// Its subject and issuer, as the platform writes them (`/CN=…`).
  final String subject;
  final String issuer;
  final DateTime notBefore;
  final DateTime notAfter;

  /// The SHA-256 of the whole certificate, in hex: the fingerprint people
  /// compare.
  final String sha256;

  /// The SHA-256 of its public key, in hex: what is pinned.
  final String publicKeySha256;

  /// The subject's common name, or the whole subject.
  String get name => _commonName(subject) ?? subject;
  String get issuerName => _commonName(issuer) ?? issuer;

  /// Whether it names itself as its issuer.
  bool get selfSigned => subject == issuer;

  static String? _commonName(String distinguishedName) =>
      RegExp(r'CN=([^/,]+)').firstMatch(distinguishedName)?.group(1)?.trim();
}

String _sha256Hex(List<int> bytes) => hex(sha256(bytes));

/// What checking a broker's certificate found.
sealed class BrokerCertificateCheck {
  const BrokerCertificateCheck();
}

/// The phone's certificate authorities trust it, for that host.
final class BrokerCertificateTrusted extends BrokerCertificateCheck {
  const BrokerCertificateTrusted();
}

/// The phone doesn't trust it: self-signed, from a private CA, or not naming
/// the host. The user can accept its key when [pinnable].
final class BrokerCertificateUntrusted extends BrokerCertificateCheck {
  const BrokerCertificateUntrusted(this.certificate, {this.pinnable = true});

  /// The broker's own certificate.
  final BrokerCertificate certificate;

  /// Whether the phone can trust its key alone. Not when the broker sends a
  /// chain the phone can't verify (a private CA's): the platform then shows
  /// the app the CA's certificate, not the broker's, so that CA has to be
  /// imported instead.
  final bool pinnable;
}

/// It couldn't be checked: the broker doesn't answer, or doesn't speak TLS.
final class BrokerCertificateCheckFailed extends BrokerCertificateCheck {
  const BrokerCertificateCheckFailed(this.message);

  final String message;
}

/// Checks the certificate of the broker at [address]: against the phone's
/// certificate authorities, or with a [caPem] (PEM) against that CA only. Faked
/// in tests.
typedef MqttCertificateProbe =
    Future<BrokerCertificateCheck> Function(
      MqttBrokerAddress address,
      String caPem,
    );

/// How long to wait for the broker's TLS handshake.
const brokerCertificateProbeTimeout = Duration(seconds: 15);

/// [MqttCertificateProbe] over a TLS handshake: it connects, reads the
/// certificate and closes. Nothing is sent after the handshake, so neither the
/// username nor the password reaches a broker that isn't trusted yet.
Future<BrokerCertificateCheck> probeBrokerCertificate(
  MqttBrokerAddress address,
  String caPem,
) async {
  final context = _contextFor(caPem);
  if (context == null) {
    return const BrokerCertificateCheckFailed(
      "The CA certificate can't be read.",
    );
  }
  // The first certificate the platform didn't trust: the broker's own when it
  // is self-signed or sent alone, else the top of the chain it sent.
  X509Certificate? flagged;
  try {
    final socket = await SecureSocket.connect(
      address.host,
      address.port,
      context: context,
      onBadCertificate: (certificate) {
        flagged ??= certificate;
        // Finish the handshake to read the broker's own certificate. The
        // socket is closed without sending anything.
        return true;
      },
      timeout: brokerCertificateProbeTimeout,
    ).timeout(brokerCertificateProbeTimeout);
    final peer = socket.peerCertificate;
    socket.destroy();
    final untrusted = flagged;
    if (untrusted == null) return const BrokerCertificateTrusted();
    final certificate = peer == null ? null : BrokerCertificate.of(peer);
    if (certificate == null) {
      return const BrokerCertificateCheckFailed(
        "The broker's certificate can't be read.",
      );
    }
    final flaggedKey = certificatePublicKeySha256Hex(untrusted.der);
    return BrokerCertificateUntrusted(
      certificate,
      pinnable: flaggedKey == certificate.publicKeySha256,
    );
  } on TlsException catch (e) {
    return BrokerCertificateCheckFailed(
      "The broker doesn't answer with TLS on port ${address.port} ($e).",
    );
  } on SocketException catch (e) {
    return BrokerCertificateCheckFailed(
      "Can't reach ${address.host}:${address.port} (${e.message}).",
    );
  } on TimeoutException {
    return BrokerCertificateCheckFailed(
      "${address.host}:${address.port} doesn't answer.",
    );
  } on Exception catch (e) {
    return BrokerCertificateCheckFailed(
      "Couldn't check the broker's certificate ($e).",
    );
  }
}

SecurityContext? _contextFor(String caPem) {
  try {
    return mqttSecurityContext(caPem: caPem);
  } on TlsException {
    return null;
  }
}

/// The pin to keep after checking a certificate: '' when the phone's
/// authorities trust it, the same pin when it is the key accepted before, and
/// null when the user has to decide.
String? pinAfterCheck(BrokerCertificateCheck check, String pinned) =>
    switch (check) {
      BrokerCertificateTrusted() => '',
      BrokerCertificateUntrusted(:final certificate, pinnable: true)
          when certificate.publicKeySha256 == pinned.toLowerCase() =>
        pinned,
      _ => null,
    };
