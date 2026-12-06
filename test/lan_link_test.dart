import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/models/connection_activity.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/providers/ble_connection_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/lan_link_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/screens/dashboard/dashboard_screen.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/lan_discovery.dart';
import 'package:open_car_app/transport/lan_transport.dart';

const _keyId = '9b4174fd65e9e12b71a9';

final _config = PairedVehicleConfig(
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: '00:11:22:33:44:55',
  transportPreference: TransportPreference.ble,
  devicePublicKey: List.generate(32, (i) => i + 1),
  deviceKeyId: _keyId,
  enrolledClientKey: const [9, 9, 9],
);

class _MemoryStore implements SecretStore {
  final values = <String, String>{};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _FakeLink implements LanLink {
  _FakeLink(this.address);

  @override
  final LanAddress address;
  final _closed = Completer<void>();
  bool disposed = false;

  void drop() => _closed.complete();

  @override
  Future<void> get closed => _closed.future;

  @override
  TransportType get transportType => TransportType.lan;

  @override
  Stream<DeviceToApp> get messages => const Stream.empty();

  @override
  Future<void> send(AppToDevice message) async {}

  @override
  void dispose() => disposed = true;
}

class _FakeAccess extends LanAccess {
  _FakeAccess({this.found = const [], this.reachable = const {}});

  /// What mDNS finds.
  final List<LanAddress> found;

  /// The addresses where the device answers.
  final Set<LanAddress> reachable;

  bool network = true;
  final attempts = <LanAddress>[];
  final _onResume = <void Function()>[];

  void resume() {
    for (final callback in [..._onResume]) {
      callback();
    }
  }

  @override
  void Function() watchResume(void Function() onResume) {
    _onResume.add(onResume);
    return () => _onResume.remove(onResume);
  }

  final links = <_FakeLink>[];
  PinnedDeviceIdentity? device;

  @override
  bool get supported => true;

  @override
  Future<bool> onLocalNetwork() async => network;

  @override
  LanDiscoverySource get mdns => KnownAddresses(found);

  @override
  LanDiscoverySource get udpProbe => const KnownAddresses([]);

  @override
  Future<LanLink> connect(
    LanAddress address,
    ClientKey clientKey,
    PinnedDeviceIdentity device,
  ) async {
    attempts.add(address);
    this.device = device;
    if (!reachable.contains(address)) {
      throw const SocketException('refused');
    }
    final link = _FakeLink(address);
    links.add(link);
    return link;
  }
}

class _FakeBle extends BleConnectionNotifier {
  _FakeBle([this.initial = const BleDisconnected()]);

  final BleConnectionState initial;

  @override
  BleConnectionState build() => initial;

  void set(BleConnectionState next) => state = next;
}

ProviderContainer _container(
  _FakeAccess access, {
  PairedVehicleConfig? config,
  BleConnectionState ble = const BleDisconnected(),
}) {
  final container = ProviderContainer(
    overrides: [
      initialPairedVehiclesProvider.overrideWithValue(
        PairedVehicles.of(config ?? _config),
      ),
      lanAccessProvider.overrideWithValue(access),
      secretStoreProvider.overrideWithValue(_MemoryStore()),
      bleConnectionProvider.overrideWith(() => _FakeBle(ble)),
    ],
  );
  addTearDown(container.dispose);
  container.listen(lanLinkProvider, (_, _) {});
  return container;
}

/// Lets the search (key load, discovery, connect) settle.
Future<void> _settle() async {
  for (var i = 0; i < 20; i++) {
    await pumpEventQueue();
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  const manual = LanAddress('10.0.0.5');
  const fromMdns = LanAddress('192.168.1.20', 4800);
  const lastKnown = LanAddress('192.168.1.30');

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('lanDiscoverySources', () {
    test('the contract order', () async {
      final sources = lanDiscoverySources(
        manual: null,
        lastKnown: lastKnown,
        mdns: const KnownAddresses([fromMdns]),
        udpProbe: const KnownAddresses([]),
      );
      final found = [for (final s in sources) ...await s.find(_keyId)];
      expect(found, [fromMdns, lastKnown]);
    });

    test('only the manual address when there is one', () async {
      final sources = lanDiscoverySources(
        manual: manual,
        lastKnown: lastKnown,
        mdns: const KnownAddresses([fromMdns]),
        udpProbe: const KnownAddresses([]),
      );
      final found = [for (final s in sources) ...await s.find(_keyId)];
      expect(found, [manual]);
    });

    test('leaves out what is unknown', () {
      final sources = lanDiscoverySources(
        manual: null,
        lastKnown: null,
        mdns: const KnownAddresses([]),
        udpProbe: const KnownAddresses([]),
      );
      expect(sources, hasLength(2));
    });

    test('searches less often while nothing answers', () {
      expect(lanRetryDelay(0), lessThan(lanRetryDelay(1)));
      expect(lanRetryDelay(100), lanRetryDelay(4));
    });
  });

  group('lanLinkProvider', () {
    test('connects to the manual address, with the pinned key', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {manual});
      final container = _container(
        access,
        config: _config.copyWith(manualLanAddress: manual.toString()),
      );
      await _settle();

      expect(access.attempts, [manual]);
      expect(container.read(lanLinkProvider)?.address, manual);
      expect(access.device?.keyId, _keyId);
      expect(access.device?.publicKey, _config.devicePublicKey);
      // Remembered for the next search.
      expect(
        container.read(pairedVehicleProvider)?.lanAddress,
        manual.toString(),
      );
    });

    test('a wrong manual address stays wrong', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {fromMdns});
      final container = _container(
        access,
        config: _config.copyWith(manualLanAddress: manual.toString()),
      );
      await _settle();

      expect(access.attempts, [manual]);
      expect(container.read(lanLinkProvider), isNull);
    });

    test('falls back to the last known address', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {lastKnown});
      final container = _container(
        access,
        config: _config.copyWith(lanAddress: lastKnown.toString()),
      );
      await _settle();

      expect(access.attempts, [fromMdns, lastKnown]);
      expect(container.read(lanLinkProvider)?.address, lastKnown);
    });

    test('becomes the transport while Bluetooth is not ready', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {fromMdns});
      final container = _container(access);
      container.listen(carTransportProvider, (_, _) {});
      await _settle();

      expect(container.read(carTransportProvider), access.links.single);
      expect(container.read(transportTypeProvider), TransportType.lan);
    });

    test('lets go of the link when Bluetooth is ready', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {fromMdns});
      final container = _container(access);
      await _settle();
      expect(container.read(lanLinkProvider), isNotNull);

      (container.read(bleConnectionProvider.notifier) as _FakeBle).set(
        const BleReady('ble', attMtu: 185),
      );
      await _settle();

      expect(container.read(lanLinkProvider), isNull);
      expect(access.links.single.disposed, isTrue);
      expect(access.attempts, hasLength(1));
    });

    test('does not search without an enrolled key or a LAN', () async {
      final notEnrolled = _FakeAccess(found: [fromMdns], reachable: {fromMdns});
      _container(
        notEnrolled,
        config: _config.copyWith(clearEnrolledClientKey: true),
      );
      final offline = _FakeAccess(found: [fromMdns], reachable: {fromMdns})
        ..network = false;
      final container = _container(offline);
      await _settle();

      expect(notEnrolled.attempts, isEmpty);
      expect(offline.attempts, isEmpty);
      expect(container.read(lanLinkProvider), isNull);
    });

    test('searches right away when the app resumes', () async {
      final reachable = <LanAddress>{};
      final access = _FakeAccess(found: [fromMdns], reachable: reachable);
      final container = _container(access);
      await _settle();
      expect(access.attempts, [fromMdns]);

      // The phone is back on the car's network before the next retry.
      reachable.add(fromMdns);
      access.resume();
      await _settle();
      expect(access.attempts, [fromMdns, fromMdns]);
      expect(container.read(lanLinkProvider), access.links.single);

      // Nothing to do with a link up.
      access.resume();
      await _settle();
      expect(access.attempts, hasLength(2));
    });

    test('waits a moment while Bluetooth is connecting', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {fromMdns});
      final container = _container(access, ble: const BleConnecting('ble'));
      await _settle();
      expect(access.attempts, isEmpty);

      await Future<void>.delayed(lanBluetoothGrace);
      await _settle();
      expect(container.read(lanLinkProvider), access.links.single);
    });

    test('searches again after the link drops', () async {
      final access = _FakeAccess(found: [fromMdns], reachable: {fromMdns});
      final container = _container(access);
      await _settle();
      access.links.single.drop();
      await _settle();

      expect(container.read(lanLinkProvider), isNull);
      expect(access.links.single.disposed, isTrue);

      await Future<void>.delayed(lanRetryDelay(0));
      await _settle();
      expect(access.links, hasLength(2));
      expect(container.read(lanLinkProvider), access.links.last);
    });
  });

  group('the Wi-Fi link in the app', () {
    test('is a remote link with the remote dashboard', () {
      expect(TransportType.lan.link, LinkKind.remote);
      expect(TransportType.lan.isRemote, isTrue);
      expect(TransportType.lan.carriesSystemCommands, isFalse);
      expect(TransportType.ble.carriesSystemCommands, isTrue);
      expect(dashboardTierFor(TransportType.lan), DashboardTier.remote);
    });

    test('its losses end the connection in the log', () {
      final time = DateTime(2026, 12, 5);
      final lost = ConnectionChangeEntry(time, ConnectionChange.wifiLost);
      expect(lost.title, 'Wi-Fi link lost');
      expect(lost.detail, 'Switched to remote');
      expect(connectedSince([lost]), isNull);
      final connected = ConnectionChangeEntry(
        time,
        ConnectionChange.wifiConnected,
      );
      expect(connected.title, 'Wi-Fi connected');
      expect(connectedSince([connected]), time);
    });
  });
}
