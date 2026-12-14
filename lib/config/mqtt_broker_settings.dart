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

/// A vehicle's broker settings, for this phone and the car's device. Only
/// [url] is required: a broker without a password or TLS works, because the
/// relay only carries end-to-end encrypted frames.
class MqttBrokerSettings {
  const MqttBrokerSettings({
    required this.url,
    this.username = '',
    this.password = '',
    this.caPem = '',
    this.pinnedKeySha256 = '',
    this.clientCertPem = '',
    this.clientKeyPem = '',
    this.separateDeviceLogin = false,
    this.deviceUsername = '',
    this.devicePassword = '',
    this.deviceClientCertPem = '',
    this.deviceClientKeyPem = '',
  });

  /// `mqtt://host[:port]` or `mqtts://host[:port]`.
  final String url;

  /// Empty for a broker without a password.
  final String username;
  final String password;

  /// With `mqtts://`, the CA the broker's certificate must chain to (PEM).
  final String caPem;

  /// With `mqtts://`, the SHA-256 of the broker's public key (hex) the user
  /// accepted, for a certificate the phone's authorities don't trust
  /// (self-signed). Neither the issuer nor the name is checked then: the key
  /// is.
  ///
  /// With neither [caPem] nor a pin, the phone trusts its usual certificate
  /// authorities, and the device the public roots its firmware ships with.
  final String pinnedKeySha256;

  /// With `mqtts://`, this phone's certificate and key (PEM), for a broker
  /// that asks for one (mTLS). Both or neither.
  final String clientCertPem;
  final String clientKeyPem;

  /// Whether the device logs in with its own [deviceUsername] and
  /// [devicePassword], for a broker whose access rules tell the phone and the
  /// device apart. Otherwise it uses the phone's.
  final bool separateDeviceLogin;
  final String deviceUsername;
  final String devicePassword;

  /// With `mqtts://`, the device's certificate and key (PEM) for mTLS. Both or
  /// neither.
  final String deviceClientCertPem;
  final String deviceClientKeyPem;

  MqttBrokerAddress? get address => MqttBrokerAddress.tryParse(url);

  /// How the broker's certificate is trusted.
  MqttBrokerTrustMode get trustMode {
    if (address?.tls != true) return MqttBrokerTrustMode.none;
    if (caPem.isNotEmpty) return MqttBrokerTrustMode.ca;
    if (pinnedKeySha256.isNotEmpty) return MqttBrokerTrustMode.pinnedKey;
    return MqttBrokerTrustMode.publicAuthorities;
  }

  /// The username and password the device logs in with.
  ({String username, String password}) get deviceLogin => separateDeviceLogin
      ? (username: deviceUsername, password: devicePassword)
      : (username: username, password: password);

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
    if (separateDeviceLogin &&
        devicePassword.isNotEmpty &&
        deviceUsername.isEmpty) {
      return "The device's password needs a username.";
    }
    if ((clientCertPem.isEmpty) != (clientKeyPem.isEmpty)) {
      return 'A client certificate needs its key, and a key its certificate.';
    }
    if ((deviceClientCertPem.isEmpty) != (deviceClientKeyPem.isEmpty)) {
      return "The device's certificate needs its key, and its key the "
          'certificate.';
    }
    final certificates = [
      caPem,
      pinnedKeySha256,
      clientCertPem,
      deviceClientCertPem,
    ];
    if (!address.tls && certificates.any((c) => c.isNotEmpty)) {
      return 'Certificates need TLS: use an mqtts:// address.';
    }
    if (caPem.isNotEmpty && pinnedKeySha256.isNotEmpty) {
      return "Trust either a CA or the broker's key, not both.";
    }
    if (pinnedKeySha256.isNotEmpty &&
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(pinnedKeySha256)) {
      return "The broker's trusted key can't be read. Save again to check "
          'its certificate.';
    }
    return null;
  }

  MqttBrokerSettings copyWith({String? pinnedKeySha256}) => MqttBrokerSettings(
    url: url,
    username: username,
    password: password,
    caPem: caPem,
    pinnedKeySha256: pinnedKeySha256 ?? this.pinnedKeySha256,
    clientCertPem: clientCertPem,
    clientKeyPem: clientKeyPem,
    separateDeviceLogin: separateDeviceLogin,
    deviceUsername: deviceUsername,
    devicePassword: devicePassword,
    deviceClientCertPem: deviceClientCertPem,
    deviceClientKeyPem: deviceClientKeyPem,
  );

  Map<String, Object> toJson() => {
    'url': url,
    if (username.isNotEmpty) 'username': username,
    if (password.isNotEmpty) 'password': password,
    if (caPem.isNotEmpty) 'caPem': caPem,
    if (pinnedKeySha256.isNotEmpty) 'pinnedKeySha256': pinnedKeySha256,
    if (clientCertPem.isNotEmpty) 'clientCertPem': clientCertPem,
    if (clientKeyPem.isNotEmpty) 'clientKeyPem': clientKeyPem,
    if (separateDeviceLogin) 'separateDeviceLogin': true,
    if (deviceUsername.isNotEmpty) 'deviceUsername': deviceUsername,
    if (devicePassword.isNotEmpty) 'devicePassword': devicePassword,
    if (deviceClientCertPem.isNotEmpty)
      'deviceClientCertPem': deviceClientCertPem,
    if (deviceClientKeyPem.isNotEmpty) 'deviceClientKeyPem': deviceClientKeyPem,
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
      pinnedKeySha256: text('pinnedKeySha256'),
      clientCertPem: text('clientCertPem'),
      clientKeyPem: text('clientKeyPem'),
      separateDeviceLogin: json['separateDeviceLogin'] == true,
      deviceUsername: text('deviceUsername'),
      devicePassword: text('devicePassword'),
      deviceClientCertPem: text('deviceClientCertPem'),
      deviceClientKeyPem: text('deviceClientKeyPem'),
    );
  }

  List<Object> get _fields => [
    url,
    username,
    password,
    caPem,
    pinnedKeySha256,
    clientCertPem,
    clientKeyPem,
    separateDeviceLogin,
    deviceUsername,
    devicePassword,
    deviceClientCertPem,
    deviceClientKeyPem,
  ];

  @override
  bool operator ==(Object other) =>
      other is MqttBrokerSettings && _sameFields(other._fields, _fields);

  @override
  int get hashCode => Object.hashAll(_fields);
}

bool _sameFields(List<Object> a, List<Object> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// How the broker's TLS certificate is trusted.
enum MqttBrokerTrustMode {
  /// `mqtt://`: no TLS.
  none,

  /// The phone's certificate authorities, and on the device the public roots
  /// its firmware ships with.
  publicAuthorities,

  /// A CA imported from a file.
  ca,

  /// The broker's public key, accepted by the user.
  pinnedKey,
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

  static String _pendingKey(String vehicleStorageKey) =>
      'mqtt_broker_device_pending.$vehicleStorageKey';

  /// Whether the car's device still has to get the settings saved here (or
  /// their removal): they are sent on the next Bluetooth connection.
  Future<bool> isDevicePending(String vehicleStorageKey) async =>
      await _store.read(_pendingKey(vehicleStorageKey)) == '1';

  Future<void> setDevicePending(String vehicleStorageKey, bool pending) =>
      pending
      ? _store.write(_pendingKey(vehicleStorageKey), '1')
      : _store.delete(_pendingKey(vehicleStorageKey));

  /// Deletes everything kept for the vehicle, when it is unpaired.
  Future<void> forget(String vehicleStorageKey) async {
    await delete(vehicleStorageKey);
    await setDevicePending(vehicleStorageKey, false);
  }
}
