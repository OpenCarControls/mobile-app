import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/lan_constants.g.dart';

/// The device's network, as it reports it over Bluetooth (contracts'
/// `docs/device-network.md`): its WiFi network and whether it is on it
/// (`SystemState.wifi`), its LTE uplink (`SystemState.lte`) and its LAN address
/// (`SystemState.lan_address`).
///
/// Like [canAccessStateProvider] it is never cached: each field is null until
/// the device reports it on the current connection, and cleared whenever the
/// transport or connection changes. Only a Bluetooth connection carries WiFi
/// and LTE.
class DeviceNetworkState {
  const DeviceNetworkState({this.wifi, this.lte, this.lanAddress});

  /// Null on a device without WiFi (the PC board), or until it reports it.
  final WifiState? wifi;

  /// Null on a device without LTE, or until it reports it.
  final LteState? lte;

  /// Where the device accepts LAN connections (`ip:port`), while it has one.
  final String? lanAddress;

  bool get wifiConnected =>
      wifi?.connection == WifiConnection.WIFI_CONNECTION_CONNECTED;

  bool get lteConnected =>
      lte?.connection == LteConnection.LTE_CONNECTION_CONNECTED;

  /// The device is on a network the app can reach it through: WiFi, LTE, or
  /// its host's network (a device without WiFi that has a LAN address).
  bool get online =>
      wifiConnected || lteConnected || (wifi == null && lanAddress != null);

  /// LAN direct is possible: the device is on a local network.
  bool get onLan => wifiConnected || (wifi == null && lanAddress != null);
}

class DeviceNetworkNotifier extends Notifier<DeviceNetworkState> {
  @override
  DeviceNetworkState build() {
    final transport = ref.watch(carTransportProvider);
    if (!transport.transportType.carriesSystemCommands) {
      return const DeviceNetworkState();
    }
    final platformId = ref.read(selectedVehicleProvider)?.platformId;
    final subscription = transport.messages.listen(
      (msg) => _onMessage(msg, platformId),
    );
    ref.onDispose(subscription.cancel);
    return const DeviceNetworkState();
  }

  void _onMessage(DeviceToApp msg, int? platformId) {
    if (platformId != null &&
        msg.platformId != 0 &&
        msg.platformId != platformId) {
      return;
    }
    if (!msg.hasStateUpdate() || !msg.stateUpdate.hasSystemState()) return;
    final system = msg.stateUpdate.systemState;
    if (!system.hasWifi() && !system.hasLte() && !system.hasCanAccess()) {
      return;
    }
    // WiFi is reported whole: the signal and the address are absent unless
    // connected, so merging would keep stale ones. LTE likewise.
    var wifi = state.wifi;
    if (system.hasWifi()) wifi = system.wifi.deepCopy();
    var lte = state.lte;
    if (system.hasLte()) lte = system.lte.deepCopy();
    // The address goes with the access state: absent there means none.
    var lanAddress = state.lanAddress;
    if (system.hasLanAddress()) {
      lanAddress = system.lanAddress.isEmpty ? null : system.lanAddress;
    } else if (system.hasCanAccess()) {
      lanAddress = null;
    }
    state = DeviceNetworkState(wifi: wifi, lte: lte, lanAddress: lanAddress);
  }
}

final deviceNetworkProvider =
    NotifierProvider<DeviceNetworkNotifier, DeviceNetworkState>(
      DeviceNetworkNotifier.new,
    );

/// What a WiFi status means, in a few words.
String wifiConnectionText(WifiState wifi) => switch (wifi.connection) {
  WifiConnection.WIFI_CONNECTION_NOT_CONFIGURED => 'Not set up',
  WifiConnection.WIFI_CONNECTION_CONNECTING => 'Connecting…',
  WifiConnection.WIFI_CONNECTION_CONNECTED => 'Connected',
  WifiConnection.WIFI_CONNECTION_NOT_FOUND => 'Network not found',
  WifiConnection.WIFI_CONNECTION_WRONG_PASSWORD => 'Wrong password',
  WifiConnection.WIFI_CONNECTION_FAILED => "Couldn't connect",
  _ => 'Unknown',
};

/// What an LTE status means, in a few words.
String lteConnectionText(LteState lte) => switch (lte.connection) {
  LteConnection.LTE_CONNECTION_CONNECTING => 'Connecting…',
  LteConnection.LTE_CONNECTION_CONNECTED => 'Connected',
  LteConnection.LTE_CONNECTION_SIM_ERROR => 'SIM problem',
  LteConnection.LTE_CONNECTION_NO_SERVICE => 'No service',
  LteConnection.LTE_CONNECTION_MODEM_NOT_RESPONDING => 'Modem not responding',
  _ => 'Unknown',
};

/// Why the device refused a WiFi network, for the user.
String wifiRefusalText(WifiRefusalReason reason) => switch (reason) {
  WifiRefusalReason.WIFI_REFUSAL_REASON_INVALID_SSID =>
    'The network name is too long.',
  WifiRefusalReason.WIFI_REFUSAL_REASON_INVALID_PASSWORD =>
    'The password must be 8 to 63 characters, or empty for an open network.',
  WifiRefusalReason.WIFI_REFUSAL_REASON_NOT_SUPPORTED =>
    'This device has no Wi-Fi.',
  WifiRefusalReason.WIFI_REFUSAL_REASON_STORAGE_FAILED =>
    "The device couldn't save the network. Try again.",
  _ => 'The device refused the network.',
};

/// A network name the device takes: 1 to [kWifiMaxSsidBytes] bytes of UTF-8.
bool wifiSsidValid(String ssid) {
  final bytes = utf8.encode(ssid).length;
  return bytes > 0 && bytes <= kWifiMaxSsidBytes && !ssid.contains('\u0000');
}

/// A password the device takes: a WPA passphrase of [kWifiMinPasswordBytes] to
/// 63 printable ASCII characters, or a raw key of 64 hex digits. An open
/// network's empty password is checked by the caller.
bool wifiPasswordValid(String password) {
  final length = password.length;
  if (length < kWifiMinPasswordBytes || length > kWifiMaxPasswordBytes) {
    return false;
  }
  if (length == kWifiMaxPasswordBytes) {
    return RegExp(r'^[0-9a-fA-F]+$').hasMatch(password);
  }
  return password.codeUnits.every((c) => c >= 0x20 && c < 0x7f);
}

/// Sends the WiFi commands. BLE only, from a phone validated in the car: the
/// device refuses them otherwise ([CommandRejectedException.needsValidation]).
class WifiActions {
  final Ref _ref;
  const WifiActions(this._ref);

  /// Sets the network the device joins. A null [password] keeps the stored
  /// one, for the same network only; an empty one is an open network.
  Future<void> setNetwork(String ssid, {String? password}) async {
    final command = SetWifiNetworkCommand(ssid: ssid);
    if (password != null) command.password = password;
    await _send(SystemCommand(setWifiNetwork: command));
  }

  /// Removes the network: the device leaves it.
  Future<void> clearNetwork() =>
      _send(SystemCommand(clearWifiNetwork: ClearWifiNetworkCommand()));

  /// The networks the device can see, strongest first.
  Future<List<WifiNetwork>> scan() async {
    final response = await _send(
      SystemCommand(scanWifiNetworks: ScanWifiNetworksCommand()),
    );
    final result = response.systemResult;
    return result.hasWifiNetworks() ? result.wifiNetworks.networks : const [];
  }

  Future<CommandResponse> _send(SystemCommand command) =>
      _ref.read(vehicleStateProvider.notifier).sendSystemCommand(command);
}

final wifiActionsProvider = Provider<WifiActions>(WifiActions.new);

/// The device's reason for refusing a WiFi network, if it gave one.
WifiRefusalReason? wifiRefusalOf(Object error) {
  if (error is! CommandRejectedException) return null;
  final result = error.response.systemResult;
  return result.hasWifiRefusal() ? result.wifiRefusal.reason : null;
}
