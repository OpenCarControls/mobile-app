/// The broker settings as the car's device takes them over Bluetooth
/// (`SetMqttBrokerCommand`, `SetMqttClientCertificateCommand`), and what the
/// device reports back (`SystemState.mqtt_broker`). Pure Dart.
library;

import 'dart:convert';

import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/transport/mqtt_relay_constants.g.dart';
import 'package:open_car_app/transport/mqtt_tls.dart';

/// The commands that give the device [settings]: the broker, then with
/// `mqtts://` its client certificate (empty when it has none, which removes
/// one set before).
typedef MqttBrokerDeviceCommands = ({
  SetMqttBrokerCommand broker,
  SetMqttClientCertificateCommand? certificate,
});

/// The device's commands for some settings, or why it can't take them.
typedef MqttBrokerDevicePlan = ({
  MqttBrokerDeviceCommands? commands,
  String? problem,
});

/// Builds the device's commands for [settings], or says in words why the
/// device can't take them.
MqttBrokerDevicePlan mqttBrokerDeviceCommands(MqttBrokerSettings settings) {
  MqttBrokerDevicePlan refuse(String problem) =>
      (commands: null, problem: problem);

  final problem = settings.problem;
  if (problem != null) return refuse(problem);
  final login = settings.deviceLogin;
  if (_utf8Length(settings.url) > kMqttBrokerMaxUrlBytes) {
    return refuse("The broker's address is too long for the device.");
  }
  if (_utf8Length(login.username) > kMqttBrokerMaxUsernameBytes ||
      _utf8Length(login.password) > kMqttBrokerMaxPasswordBytes) {
    return refuse(
      'The username or password is too long for the device (at most '
      '$kMqttBrokerMaxUsernameBytes bytes).',
    );
  }

  final broker = SetMqttBrokerCommand(
    url: settings.url,
    username: login.username,
    // Always set: the app knows the password, so the device never keeps an
    // old one.
    password: login.password,
  );
  switch (settings.trustMode) {
    case MqttBrokerTrustMode.none:
      return (commands: (broker: broker, certificate: null), problem: null);
    case MqttBrokerTrustMode.publicAuthorities:
      broker.trust = MqttBrokerTrust(publicRoots: MqttPublicRoots());
    case MqttBrokerTrustMode.ca:
      final ca = pemBlocks(settings.caPem);
      if (ca.isEmpty) return refuse("The CA certificate can't be read.");
      // The CA the broker's chain ends at: the last one in the file.
      if (ca.last.length > kMqttBrokerMaxCaCertificateBytes) {
        return refuse(
          'The CA certificate is too large for the device (at most '
          '$kMqttBrokerMaxCaCertificateBytes bytes).',
        );
      }
      broker.trust = MqttBrokerTrust(caCertificateDer: ca.last);
    case MqttBrokerTrustMode.pinnedKey:
      final pin = fromHex(settings.pinnedKeySha256);
      if (pin == null || pin.length != kMqttBrokerPinnedPublicKeyBytes) {
        return refuse("The broker's trusted key can't be read.");
      }
      broker.trust = MqttBrokerTrust(pinnedPublicKeySha256: pin);
  }

  final certificate = SetMqttClientCertificateCommand();
  if (settings.deviceClientCertPem.isNotEmpty) {
    final certificates = pemBlocks(settings.deviceClientCertPem);
    final key = privateKeyDer(settings.deviceClientKeyPem);
    if (certificates.isEmpty) {
      return refuse("The device's certificate can't be read.");
    }
    if (key == null) {
      return refuse(
        "The device's key can't be read. It must be a PEM private key "
        'without a password.',
      );
    }
    if (certificates.first.length > kMqttBrokerMaxClientCertificateBytes ||
        key.length > kMqttBrokerMaxClientPrivateKeyBytes) {
      return refuse("The device's certificate or key is too large for it.");
    }
    certificate
      ..certificateDer = certificates.first
      ..privateKeyDer = key;
  }
  return (commands: (broker: broker, certificate: certificate), problem: null);
}

int _utf8Length(String text) => utf8.encode(text).length;

final _setOverBle = MqttBrokerSource.MQTT_BROKER_SOURCE_SET_OVER_BLE;
final _noTls = MqttBrokerTrustKind.MQTT_BROKER_TRUST_KIND_NONE;
final _publicRoots = MqttBrokerTrustKind.MQTT_BROKER_TRUST_KIND_PUBLIC_ROOTS;
final _caCert = MqttBrokerTrustKind.MQTT_BROKER_TRUST_KIND_CA_CERTIFICATE;
final _pinnedKey = MqttBrokerTrustKind.MQTT_BROKER_TRUST_KIND_PINNED_PUBLIC_KEY;

/// Whether the device already has [settings], as far as its report shows (it
/// never reports the password). Null [settings]: whether it has none set over
/// Bluetooth.
bool deviceHasMqttBroker(MqttBrokerState state, MqttBrokerSettings? settings) {
  if (settings == null) return state.source != _setOverBle;
  final login = settings.deviceLogin;
  if (state.source != _setOverBle ||
      state.url != settings.url ||
      state.username != login.username ||
      state.passwordSet != login.password.isNotEmpty) {
    return false;
  }
  final kind = state.trustKind;
  final fingerprint = hex(state.trustFingerprint);
  switch (settings.trustMode) {
    case MqttBrokerTrustMode.none:
      return kind == _noTls;
    case MqttBrokerTrustMode.publicAuthorities:
      return kind == _publicRoots;
    case MqttBrokerTrustMode.ca:
      final ca = pemBlocks(settings.caPem);
      return kind == _caCert &&
          ca.isNotEmpty &&
          fingerprint == hex(sha256(ca.last));
    case MqttBrokerTrustMode.pinnedKey:
      return kind == _pinnedKey && fingerprint == settings.pinnedKeySha256;
  }
}

/// Whether the device reaches its broker, and why not, in words for the user.
String mqttBrokerConnectionText(MqttBrokerState state) {
  if (state.source == MqttBrokerSource.MQTT_BROKER_SOURCE_NONE) {
    return 'No broker set: the device has no remote access.';
  }
  switch (state.connection) {
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_NOT_CONFIGURED:
      return 'No broker set: the device has no remote access.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_NO_NETWORK:
      return 'No network: the device has neither Wi-Fi nor LTE.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_CONNECTING:
      return 'Connecting to the broker.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_CONNECTED:
      return 'Connected to the broker.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_UNREACHABLE:
      return "Can't reach the broker. Check its address and the device's "
          'network.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_CERTIFICATE_NOT_TRUSTED:
      return "The device doesn't trust the broker's certificate.";
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_TLS_FAILED:
      return 'The secure connection failed: no cipher in common, or the '
          'broker wants a client certificate.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_OUT_OF_MEMORY:
      return 'The device ran out of memory for the secure connection. It '
          'tries again, and restarts if that keeps failing.';
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_LOGIN_REFUSED:
      return "The broker refused the device's username and password.";
    case MqttBrokerConnection.MQTT_BROKER_CONNECTION_REFUSED:
      return 'The broker refused the device. Check its access rules.';
    default:
      return 'Not reported yet.';
  }
}

/// Why the device refused broker settings, in words for the user.
String mqttBrokerRefusalText(MqttBrokerRefusalReason reason) {
  switch (reason) {
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_INVALID_URL:
      return "The device can't use this address. It takes a host name or an "
          'IPv4 address.';
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_TLS_REQUIRED:
      return 'The device uses LTE, so it needs an MQTTS (TLS) broker.';
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_TLS_NOT_SUPPORTED:
      return "The device's firmware was built without TLS. Use an MQTT "
          'broker.';
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_INVALID_TRUST:
      return "The device refused how the broker's certificate is trusted.";
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_INVALID_CERTIFICATE:
      return "The device can't read the CA or its own certificate.";
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_INVALID_PINNED_KEY:
      return "The device refused the broker's trusted key.";
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_INVALID_PRIVATE_KEY:
      return "The device can't use its key: it doesn't parse or doesn't "
          'match its certificate.';
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_NO_TLS_BROKER:
      return 'A client certificate needs an MQTTS (TLS) broker.';
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_INVALID_LOGIN:
      return 'The username or password is too long for the device.';
    case MqttBrokerRefusalReason.MQTT_BROKER_REFUSAL_REASON_STORAGE_FAILED:
      return "The device couldn't store the settings. It keeps the old ones.";
    default:
      return 'The device refused the broker settings.';
  }
}
