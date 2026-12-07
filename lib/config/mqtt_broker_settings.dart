/// The MQTT broker a vehicle's relay goes through (see `docs/mqtt-relay.md`),
/// set by the user per vehicle in Settings and kept in secure storage. Pure
/// Dart.
library;

import 'dart:convert';

import 'package:open_car_app/secure/client_key.dart';

/// Where the broker listens, from a URL like `mqtts://broker.example.com`.
class MqttBrokerAddress {
  const MqttBrokerAddress({
    required this.host,
    required this.port,
    required this.tls,
  });

  final String host;
  final int port;

  /// Whether the connection uses TLS (`mqtts://`).
  final bool tls;

  /// The default port of plain MQTT and of MQTT over TLS.
  static const plainPort = 1883;
  static const tlsPort = 8883;

  /// Parses `mqtt://host[:port]` or `mqtts://host[:port]`. A bare
  /// `host[:port]` is plain MQTT. Null for anything else, including a path or
  /// credentials in the URL.
  static MqttBrokerAddress? tryParse(String text) {
    final value = text.trim();
    if (value.isEmpty) return null;
    final withScheme = value.contains('://') ? value : 'mqtt://$value';
    final uri = Uri.tryParse(withScheme);
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      return null;
    }
    if (uri.path.isNotEmpty && uri.path != '/') return null;
    final tls = switch (uri.scheme) {
      'mqtt' => false,
      'mqtts' => true,
      _ => null,
    };
    if (tls == null) return null;
    final port = uri.hasPort ? uri.port : (tls ? tlsPort : plainPort);
    if (port <= 0 || port > 0xFFFF) return null;
    return MqttBrokerAddress(host: uri.host, port: port, tls: tls);
  }

  @override
  String toString() => '${tls ? 'mqtts' : 'mqtt'}://$host:$port';
}

/// A vehicle's broker settings. Only [url] is required: a broker without a
/// password or TLS works, because the relay only carries end-to-end
/// encrypted frames.
class MqttBrokerSettings {
  const MqttBrokerSettings({
    required this.url,
    this.username = '',
    this.password = '',
    this.caPem = '',
    this.clientCertPem = '',
    this.clientKeyPem = '',
  });

  /// `mqtt://host[:port]` or `mqtts://host[:port]`.
  final String url;

  /// Empty for a broker without a password.
  final String username;
  final String password;

  /// With `mqtts://`, the CA the broker's certificate must chain to (PEM).
  /// Empty trusts the phone's usual certificate authorities, as for a hosted
  /// broker with a public certificate.
  final String caPem;

  /// With `mqtts://`, this phone's certificate and key (PEM), for a broker
  /// that asks for one (mTLS). Both or neither.
  final String clientCertPem;
  final String clientKeyPem;

  MqttBrokerAddress? get address => MqttBrokerAddress.tryParse(url);

  /// What is wrong with these settings, in words for the user, or null.
  String? get problem {
    final address = this.address;
    if (address == null) {
      return 'Enter the broker as mqtt://host or mqtts://host, with an '
          'optional :port.';
    }
    if (password.isNotEmpty && username.isEmpty) {
      return 'A password needs a username.';
    }
    if ((clientCertPem.isEmpty) != (clientKeyPem.isEmpty)) {
      return 'A client certificate needs its key, and a key its certificate.';
    }
    if (!address.tls && (caPem.isNotEmpty || clientCertPem.isNotEmpty)) {
      return 'Certificates need TLS: use an mqtts:// address.';
    }
    return null;
  }

  Map<String, String> toJson() => {
    'url': url,
    if (username.isNotEmpty) 'username': username,
    if (password.isNotEmpty) 'password': password,
    if (caPem.isNotEmpty) 'caPem': caPem,
    if (clientCertPem.isNotEmpty) 'clientCertPem': clientCertPem,
    if (clientKeyPem.isNotEmpty) 'clientKeyPem': clientKeyPem,
  };

  static MqttBrokerSettings? fromJson(Object? json) {
    if (json is! Map<String, Object?>) return null;
    final url = json['url'];
    if (url is! String) return null;
    String text(String key) => switch (json[key]) {
      final String value => value,
      _ => '',
    };
    return MqttBrokerSettings(
      url: url,
      username: text('username'),
      password: text('password'),
      caPem: text('caPem'),
      clientCertPem: text('clientCertPem'),
      clientKeyPem: text('clientKeyPem'),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is MqttBrokerSettings &&
      other.url == url &&
      other.username == username &&
      other.password == password &&
      other.caPem == caPem &&
      other.clientCertPem == clientCertPem &&
      other.clientKeyPem == clientKeyPem;

  @override
  int get hashCode =>
      Object.hash(url, username, password, caPem, clientCertPem, clientKeyPem);
}

/// Keeps each vehicle's [MqttBrokerSettings] in the [SecretStore], since
/// they hold the broker's password and maybe a private key. Never in
/// `SharedPreferences`.
class MqttBrokerStore {
  const MqttBrokerStore(this._store);

  final SecretStore _store;

  static String _key(String vehicleStorageKey) =>
      'mqtt_broker.$vehicleStorageKey';

  /// The vehicle's settings, or null when none are stored or they can't be
  /// read.
  Future<MqttBrokerSettings?> load(String vehicleStorageKey) async {
    final raw = await _store.read(_key(vehicleStorageKey));
    if (raw == null || raw.isEmpty) return null;
    try {
      return MqttBrokerSettings.fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  Future<void> save(String vehicleStorageKey, MqttBrokerSettings settings) =>
      _store.write(_key(vehicleStorageKey), jsonEncode(settings.toJson()));

  Future<void> delete(String vehicleStorageKey) =>
      _store.delete(_key(vehicleStorageKey));
}
