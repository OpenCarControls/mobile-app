import 'dart:async';
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_car_app/providers/ble_connection_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/transport/lan_constants.g.dart';
import 'package:open_car_app/transport/lan_discovery.dart';
import 'package:open_car_app/transport/lan_transport.dart';

/// How the app reaches the device on the LAN. Overridden in tests.
class LanAccess {
  const LanAccess();

  /// Whether this platform tries the LAN at all (the phone apps).
  bool get supported => Platform.isAndroid || Platform.isIOS;

  /// Whether the phone is on a local network (Wi-Fi), not only mobile data.
  Future<bool> onLocalNetwork() async =>
      (await localNetworkAddresses()).isNotEmpty;

  LanDiscoverySource get mdns => const MdnsDiscovery();

  LanDiscoverySource get udpProbe => const UdpProbeDiscovery();

  /// Calls [onResume] each time the app comes back to the foreground, until
  /// the returned function is called.
  void Function() watchResume(void Function() onResume) {
    final listener = AppLifecycleListener(onResume: onResume);
    return listener.dispose;
  }

  /// Connects to [address] and handshakes with [device].
  Future<LanLink> connect(
    LanAddress address,
    ClientKey clientKey,
    PinnedDeviceIdentity device,
  ) => LanCarTransport.connect(
    address: address,
    clientKey: clientKey,
    device: device,
  );
}

final lanAccessProvider = Provider<LanAccess>((_) => const LanAccess());

/// Where to look for the device: only the address the user entered when there
/// is one (a wrong one stays wrong, it is never worked around), else the
/// contract's discovery order (mDNS, the UDP probe, the last address the
/// device reported or answered on).
List<LanDiscoverySource> lanDiscoverySources({
  required LanAddress? manual,
  required LanAddress? lastKnown,
  required LanDiscoverySource mdns,
  required LanDiscoverySource udpProbe,
}) {
  if (manual != null) {
    final only = KnownAddresses([manual]);
    return [only];
  }
  final last = lastKnown == null ? null : KnownAddresses([lastKnown]);
  final sources = <LanDiscoverySource>[];
  for (final step in kLanDiscoveryOrder) {
    final source = switch (step) {
      'mdns' => mdns,
      'udp_probe' => udpProbe,
      'last_known_address' => last,
      _ => null,
    };
    if (source != null) sources.add(source);
  }
  return sources;
}

/// How long to wait before the next search after [attempt] searches in a row
/// found nothing (counted from 0).
Duration lanRetryDelay(int attempt) =>
    _retryDelays[min(attempt, _retryDelays.length - 1)];

/// How long the first search waits while Bluetooth is still connecting.
const lanBluetoothGrace = Duration(seconds: 3);

const _retryDelays = [
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(seconds: 60),
];

/// The LAN link to the current vehicle's device, or null while there is none.
///
/// Searches for the device and connects when Bluetooth isn't ready, the app
/// has pinned the device identity and enrolled its client key, and the phone
/// is on a local network. Searches again with a growing delay when nothing
/// answers, soon after the link drops, and right away when the app comes back
/// to the foreground. The first search waits [lanBluetoothGrace] while
/// Bluetooth is connecting (when the app starts, or right after Bluetooth
/// dropped), so a car in Bluetooth range isn't reached over the LAN first.
/// Owns the link: it is disposed here when Bluetooth comes back, the vehicle
/// changes or the link drops, never by [carTransportProvider].
class LanLinkNotifier extends Notifier<LanLink?> {
  /// Bumped on every rebuild and disposal, so a search that outlived its
  /// conditions drops its result.
  int _generation = 0;
  Timer? _retry;
  LanLink? _link;
  bool _searching = false;

  @override
  LanLink? build() {
    final generation = ++_generation;
    _searching = false;
    ref.onDispose(() {
      _generation++;
      _retry?.cancel();
      _retry = null;
      _link?.dispose();
      _link = null;
    });
    final access = ref.watch(lanAccessProvider);
    final (id, keyId, enrolled, _) = ref.watch(
      pairedVehicleProvider.select(
        (v) => (
          v?.id,
          v?.deviceKeyId,
          v?.enrolledClientKey != null,
          v?.manualLanAddress,
        ),
      ),
    );
    final bleReady = ref.watch(
      bleConnectionProvider.select((s) => s is BleReady),
    );
    // The manual address is watched so that setting it searches again.
    if (!access.supported || bleReady) return null;
    if (id == null || keyId == null || !enrolled) return null;
    final stopWatching = access.watchResume(() => _searchNow(generation));
    ref.onDispose(stopWatching);
    if (ref.read(bleConnectionProvider) is BleConnecting) {
      _retry = Timer(lanBluetoothGrace, () {
        if (!_stale(generation)) unawaited(_search(generation, 0));
      });
    } else {
      unawaited(_search(generation, 0));
    }
    return null;
  }

  /// Searches right away when there is no link and no search running (the
  /// app came back to the foreground, maybe on another network).
  void _searchNow(int generation) {
    if (_stale(generation) || _link != null || _searching) return;
    _retry?.cancel();
    _retry = null;
    unawaited(_search(generation, 0));
  }

  bool _stale(int generation) => generation != _generation;

  Future<void> _search(int generation, int attempt) async {
    LanLink? link;
    _searching = true;
    try {
      link = await _find(generation);
    } catch (e) {
      dev.log('LAN search failed: $e', name: 'LanLink');
    } finally {
      if (!_stale(generation)) _searching = false;
    }
    if (_stale(generation)) {
      link?.dispose();
      return;
    }
    if (link == null) {
      _scheduleSearch(generation, attempt);
      return;
    }
    final connected = link;
    _link = connected;
    state = connected;
    dev.log('Connected over the LAN (${connected.address})', name: 'LanLink');
    unawaited(
      ref
          .read(pairedVehiclesProvider.notifier)
          .setLanAddress(connected.address.toString()),
    );
    unawaited(
      connected.closed.then((_) {
        if (_stale(generation) || _link != connected) return;
        dev.log('LAN link dropped', name: 'LanLink');
        _link = null;
        connected.dispose();
        state = null;
        _scheduleSearch(generation, 0);
      }),
    );
  }

  Future<LanLink?> _find(int generation) async {
    final access = ref.read(lanAccessProvider);
    final vehicle = ref.read(pairedVehicleProvider);
    final publicKey = vehicle?.devicePublicKey;
    final keyId = vehicle?.deviceKeyId;
    if (vehicle == null || publicKey == null || keyId == null) return null;
    if (!await access.onLocalNetwork() || _stale(generation)) return null;
    final clientKey = await ref.read(clientKeyStoreProvider).load();
    if (_stale(generation)) return null;
    final device = PinnedDeviceIdentity(publicKey: publicKey, keyId: keyId);
    return discoverAndConnect<LanLink>(
      keyId: keyId,
      sources: lanDiscoverySources(
        manual: LanAddress.tryParse(vehicle.manualLanAddress),
        lastKnown: LanAddress.tryParse(vehicle.lanAddress),
        mdns: access.mdns,
        udpProbe: access.udpProbe,
      ),
      connect: (address) => access.connect(address, clientKey, device),
      cancelled: () => _stale(generation),
    );
  }

  void _scheduleSearch(int generation, int attempt) {
    _retry?.cancel();
    _retry = Timer(lanRetryDelay(attempt), () {
      if (!_stale(generation)) unawaited(_search(generation, attempt + 1));
    });
  }
}

final lanLinkProvider = NotifierProvider<LanLinkNotifier, LanLink?>(
  LanLinkNotifier.new,
);
