import 'dart:convert';
import 'dart:io';

/// The TLS context of the MQTT connection. With [caPem] it trusts only that
/// CA, the one the broker's certificate must chain to; without it, the
/// phone's usual certificate authorities (a hosted broker with a public
/// certificate). With [clientCertPem] and [clientKeyPem] the app also
/// presents its own certificate (mTLS). All PEM.
///
/// Throws a [TlsException] when a PEM doesn't parse or the key doesn't match.
SecurityContext mqttSecurityContext({
  String caPem = '',
  String clientCertPem = '',
  String clientKeyPem = '',
}) {
  final context = SecurityContext(withTrustedRoots: caPem.isEmpty);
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
