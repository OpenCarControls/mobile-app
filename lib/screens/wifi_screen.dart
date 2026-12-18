import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_symbols_icons/symbols.dart';

import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/device_network_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/widgets/settings_rows.dart';

/// The Wi-Fi network of the car's device, set over Bluetooth from a validated
/// phone: the networks it can see, the one it joins, and whether it is on it.
/// Opened from settings and from the setup wizard. See "Wi-Fi" in
/// `docs/ui-screens.md`.
class WifiScreen extends ConsumerStatefulWidget {
  const WifiScreen({super.key, this.fromWizard = false});

  /// Opened from the setup wizard: the screen returns to it (with `true`)
  /// once the device is on the network set here, and has a **Continue**
  /// button once a network is set.
  final bool fromWizard;

  /// Opens the screen. Returns `true` when the wizard should move on.
  static Future<bool?> open(BuildContext context, {bool fromWizard = false}) =>
      Navigator.of(context).push(
        MaterialPageRoute<bool>(
          builder: (_) => WifiScreen(fromWizard: fromWizard),
        ),
      );

  @override
  ConsumerState<WifiScreen> createState() => _WifiScreenState();
}

class _WifiScreenState extends ConsumerState<WifiScreen> {
  List<WifiNetwork>? _networks;
  bool _scanning = false;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _canChange) _scan();
    });
  }

  bool get _canChange =>
      ref.read(transportTypeProvider).carriesSystemCommands &&
      ref.read(phoneAccessStateProvider)?.trust ==
          PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;

  Future<void> _scan() async {
    setState(() {
      _scanning = true;
      _error = null;
    });
    try {
      final networks = await ref.read(wifiActionsProvider).scan();
      if (mounted) setState(() => _networks = networks);
    } catch (e) {
      if (mounted) setState(() => _error = _errorText(e, 'scan for networks'));
    } finally {
      if (mounted) setState(() => _scanning = false);
    }
  }

  Future<void> _join(String ssid, {required bool secured}) async {
    final current = ref.read(deviceNetworkProvider).wifi;
    final same = current != null && current.hasSsid() && current.ssid == ssid;
    String? password = '';
    if (secured) {
      password = await showDialog<String>(
        context: context,
        builder: (_) => _PasswordDialog(ssid: ssid, keepStored: same),
      );
      if (password == null || !mounted) return;
      // Empty in the dialog keeps the stored password of the same network.
      if (password.isEmpty && same) password = null;
    }
    await _save(ssid, password);
  }

  Future<void> _joinOther() async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => const _OtherNetworkDialog(),
    );
    if (result == null || !mounted) return;
    await _save(result.$1, result.$2);
  }

  /// A network was set from this screen: the wizard is returned to once the
  /// device is on it.
  bool _setHere = false;

  Future<void> _save(String ssid, String? password) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(wifiActionsProvider).setNetwork(ssid, password: password);
      _setHere = true;
    } catch (e) {
      if (mounted) setState(() => _error = _errorText(e, 'set the network'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _forget() async {
    final confirmed = await confirmSettingsAction(
      context,
      title: 'Forget this network?',
      message:
          'The device leaves it. Remote access over Wi-Fi stops until you '
          'set a network again.',
      action: 'Forget',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(wifiActionsProvider).clearNetwork();
    } catch (e) {
      if (mounted) setState(() => _error = _errorText(e, 'forget the network'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  static String _errorText(Object e, String what) {
    if (wifiRefusalOf(e) case final reason?) return wifiRefusalText(reason);
    if (e is CommandRejectedException && e.needsValidation) {
      return 'Validate this phone in the car first.';
    }
    if (e is CommandRejectedException) return e.message;
    return "Couldn't $what. Check the Bluetooth connection and try again.";
  }

  @override
  Widget build(BuildContext context) {
    final bluetooth = ref.watch(
      transportTypeProvider.select((t) => t.carriesSystemCommands),
    );
    final validated =
        ref.watch(phoneAccessStateProvider.select((a) => a?.trust)) ==
        PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;
    final wifi = ref.watch(deviceNetworkProvider.select((n) => n.wifi));
    final tokens = context.tokens;
    final busy = _saving || _scanning;
    final canChange = bluetooth && validated;
    if (widget.fromWizard) {
      ref.listen(deviceNetworkProvider.select((n) => n.wifiConnected), (
        was,
        connected,
      ) {
        if (_setHere && connected && was != true && mounted) {
          Navigator.of(context).pop(true);
        }
      });
    }

    return Scaffold(
      appBar: AppBar(title: const Text('Wi-Fi')),
      bottomNavigationBar: widget.fromWizard && (wifi?.hasSsid() ?? false)
          ? SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                child: FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Continue'),
                ),
              ),
            )
          : null,
      body: ListView(
        padding: EdgeInsets.fromLTRB(
          16,
          8,
          16,
          24 + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(4, 8, 4, 8),
            child: Text(
              'The device joins one Wi-Fi network. On it, the app reaches the '
              'car from anywhere on that network, and the device can reach an '
              'MQTT broker. 2.4 GHz networks only.',
            ),
          ),
          if (!bluetooth)
            const _Note(
              'Stand near the vehicle and connect over Bluetooth to set its '
              'Wi-Fi.',
            )
          else if (!validated)
            const _Note(
              'Only a phone validated in this car can change the Wi-Fi. '
              'Validate this phone first, from settings.',
            ),
          if (bluetooth) ...[
            const SettingsSectionTitle('Status'),
            _StatusCard(
              wifi: wifi,
              onForget: canChange && !busy ? _forget : null,
            ),
          ],
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
              child: Text(error, style: TextStyle(color: tokens.danger)),
            ),
          if (canChange) ...[
            Row(
              children: [
                const Expanded(child: SettingsSectionTitle('Networks')),
                Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: _scanning
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator.adaptive(
                              strokeWidth: 2,
                            ),
                          ),
                        )
                      : IconButton(
                          tooltip: 'Scan again',
                          onPressed: busy ? null : _scan,
                          icon: const Icon(Symbols.refresh),
                        ),
                ),
              ],
            ),
            SettingsCard(
              children: [
                if (_networks == null && _scanning)
                  const SettingsRow(
                    title: 'Looking for networks…',
                    subtitle: 'This takes a few seconds.',
                  ),
                if (_networks != null && _networks!.isEmpty)
                  const SettingsRow(
                    title: 'No networks found',
                    subtitle:
                        'Move the device closer to the router, or enter the '
                        'network below.',
                  ),
                for (final network in _networks ?? const <WifiNetwork>[])
                  _NetworkRow(
                    network: network,
                    current: wifi != null && wifi.ssid == network.ssid,
                    enabled: !busy && !network.unsupported,
                    onTap: () => _join(network.ssid, secured: network.secured),
                  ),
                SettingsRow(
                  title: 'Other network…',
                  subtitle: 'A hidden network, or one not in the list',
                  enabled: !busy,
                  onTap: _joinOther,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      SettingsCard(children: [SettingsRow(title: text)]);
}

/// What the device reports about its network.
class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.wifi, required this.onForget});

  final WifiState? wifi;
  final VoidCallback? onForget;

  @override
  Widget build(BuildContext context) {
    final wifi = this.wifi;
    if (wifi == null) {
      return const SettingsCard(
        children: [
          SettingsRow(
            title: 'Waiting for the device…',
            subtitle: 'A device without Wi-Fi never reports it.',
          ),
        ],
      );
    }
    final connected =
        wifi.connection == WifiConnection.WIFI_CONNECTION_CONNECTED;
    return SettingsCard(
      children: [
        SettingsRow(
          title: wifi.hasSsid() ? wifi.ssid : 'No network',
          subtitle: _detail(wifi),
          value: wifiConnectionText(wifi),
        ),
        if (connected && wifi.hasIpAddress())
          SettingsRow(title: 'Address', value: wifi.ipAddress),
        if (wifi.hasSsid())
          SettingsRow(
            title: 'Forget this network',
            danger: true,
            enabled: onForget != null,
            onTap: onForget,
          ),
      ],
    );
  }

  static String? _detail(WifiState wifi) => switch (wifi.connection) {
    WifiConnection.WIFI_CONNECTION_CONNECTED when wifi.hasRssiDbm() =>
      'Signal ${wifi.rssiDbm} dBm',
    WifiConnection.WIFI_CONNECTION_WRONG_PASSWORD =>
      'Pick the network again and enter its password.',
    WifiConnection.WIFI_CONNECTION_NOT_FOUND =>
      'The device keeps trying. Is the network in range, and 2.4 GHz?',
    WifiConnection.WIFI_CONNECTION_FAILED => 'The device keeps trying.',
    _ => null,
  };
}

class _NetworkRow extends StatelessWidget {
  const _NetworkRow({
    required this.network,
    required this.current,
    required this.enabled,
    required this.onTap,
  });

  final WifiNetwork network;
  final bool current;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final icon = switch (network.rssiDbm) {
      >= -55 => Symbols.network_wifi,
      >= -67 => Symbols.network_wifi_3_bar,
      >= -78 => Symbols.network_wifi_2_bar,
      _ => Symbols.network_wifi_1_bar,
    };
    return ListTile(
      minTileHeight: kSettingsRowMinHeight,
      enabled: enabled,
      leading: Icon(icon, color: tokens.accent),
      title: Text(network.ssid),
      subtitle: network.unsupported
          ? const Text('Not supported (Enterprise or WEP)')
          : current
          ? const Text('This network')
          : null,
      trailing: network.secured ? const Icon(Symbols.lock, size: 18) : null,
      onTap: enabled ? onTap : null,
    );
  }
}

/// Asks for a network's password. Pops the password, or null when cancelled.
class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.ssid, required this.keepStored});

  final String ssid;

  /// The device already has this network: an empty field keeps its password.
  final bool keepStored;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _password = TextEditingController();
  bool _obscure = true;

  @override
  void dispose() {
    _password.dispose();
    super.dispose();
  }

  bool get _valid {
    final length = _password.text.length;
    if (length == 0) return widget.keepStored;
    return wifiPasswordValid(_password.text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.ssid),
      content: SizedBox(
        width: double.maxFinite,
        child: TextField(
          controller: _password,
          autofocus: true,
          obscureText: _obscure,
          autocorrect: false,
          enableSuggestions: false,
          onChanged: (_) => setState(() {}),
          decoration: InputDecoration(
            labelText: 'Password',
            helperText: widget.keepStored
                ? 'Leave empty to keep the saved password.'
                : null,
            suffixIcon: IconButton(
              tooltip: _obscure ? 'Show' : 'Hide',
              onPressed: () => setState(() => _obscure = !_obscure),
              icon: Icon(
                _obscure ? Symbols.visibility : Symbols.visibility_off,
              ),
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _valid
              ? () => Navigator.of(context).pop(_password.text)
              : null,
          child: const Text('Join'),
        ),
      ],
    );
  }
}

/// Asks for a network that isn't in the list. Pops (SSID, password).
class _OtherNetworkDialog extends StatefulWidget {
  const _OtherNetworkDialog();

  @override
  State<_OtherNetworkDialog> createState() => _OtherNetworkDialogState();
}

class _OtherNetworkDialogState extends State<_OtherNetworkDialog> {
  final _ssid = TextEditingController();
  final _password = TextEditingController();

  @override
  void dispose() {
    _ssid.dispose();
    _password.dispose();
    super.dispose();
  }

  bool get _valid =>
      wifiSsidValid(_ssid.text) &&
      (_password.text.isEmpty || wifiPasswordValid(_password.text));

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Other network'),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _ssid,
              autofocus: true,
              autocorrect: false,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(labelText: 'Network name'),
            ),
            TextField(
              controller: _password,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                labelText: 'Password',
                helperText: 'Empty for an open network.',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _valid
              ? () => Navigator.of(context).pop((_ssid.text, _password.text))
              : null,
          child: const Text('Join'),
        ),
      ],
    );
  }
}
