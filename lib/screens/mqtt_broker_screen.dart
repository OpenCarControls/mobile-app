import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/config/mqtt_broker_device.dart';
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/platform/text_file_picker.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/mqtt_broker_device_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/mqtt_certificate_probe.dart';
import 'package:open_car_app/transport/mqtt_tls.dart';
import 'package:open_car_app/widgets/settings_rows.dart';

/// The MQTT broker that relays the current vehicle's secure channel when the
/// phone is away from it, for this phone and the car's device. See "MQTT
/// broker" in `docs/ui-screens.md` and `docs/mqtt-relay.md`.
class MqttBrokerScreen extends ConsumerStatefulWidget {
  const MqttBrokerScreen({super.key});

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const MqttBrokerScreen()));

  @override
  ConsumerState<MqttBrokerScreen> createState() => _MqttBrokerScreenState();
}

class _MqttBrokerScreenState extends ConsumerState<MqttBrokerScreen> {
  final _host = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _deviceUsername = TextEditingController();
  final _devicePassword = TextEditingController();

  /// MQTTS rather than plain MQTT.
  bool _tls = true;

  /// The broker's key the user accepted (hex), empty for none.
  String _pinned = '';

  /// The device logs in with its own username and password.
  bool _separateDeviceLogin = false;

  /// Each certificate or key (PEM), empty when not set, and the name of the
  /// file it was picked from on this screen.
  final _pem = {for (final kind in _PemKind.values) kind: ''};
  final _pemFile = <_PemKind, String>{};

  /// What was last loaded or saved, to tell whether there are changes.
  MqttBrokerSettings? _saved;
  bool _loaded = false;
  bool _saving = false;

  /// Checking the broker's certificate before saving.
  bool _checking = false;
  String? _error;

  List<TextEditingController> get _controllers => [
    _host,
    _username,
    _password,
    _deviceUsername,
    _devicePassword,
  ];

  @override
  void initState() {
    super.initState();
    for (final controller in _controllers) {
      controller.addListener(_changed);
    }
    ref.listenManual(mqttBrokerSettingsProvider, (_, next) {
      if (_loaded || !next.hasValue) return;
      _loaded = true;
      _fill(next.value);
      _changed();
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _fill(MqttBrokerSettings? settings) {
    final address = settings?.address;
    if (address != null) {
      _tls = address.tls;
      final host = address.host.contains(':')
          ? '[${address.host}]'
          : address.host;
      final defaultPort = address.tls
          ? MqttBrokerAddress.tlsPort
          : MqttBrokerAddress.plainPort;
      _host.text = address.port == defaultPort ? host : '$host:${address.port}';
    } else {
      _tls = settings == null || settings.url.startsWith('mqtts:');
      _host.text = settings?.url.replaceFirst(RegExp('^[a-z]+://'), '') ?? '';
    }
    _username.text = settings?.username ?? '';
    _password.text = settings?.password ?? '';
    _pinned = settings?.pinnedKeySha256 ?? '';
    _separateDeviceLogin = settings?.separateDeviceLogin ?? false;
    _deviceUsername.text = settings?.deviceUsername ?? '';
    _devicePassword.text = settings?.devicePassword ?? '';
    _pem[_PemKind.ca] = settings?.caPem ?? '';
    _pem[_PemKind.clientCert] = settings?.clientCertPem ?? '';
    _pem[_PemKind.clientKey] = settings?.clientKeyPem ?? '';
    _pem[_PemKind.deviceCert] = settings?.deviceClientCertPem ?? '';
    _pem[_PemKind.deviceKey] = settings?.deviceClientKeyPem ?? '';
    _pemFile.clear();
    _saved = _entered;
  }

  /// A scheme typed or pasted into the host field sets the selector instead.
  void _hostChanged(String text) {
    final match = RegExp(r'^\s*(mqtts?)://').firstMatch(text);
    if (match == null) return;
    setState(() => _tls = match.group(1) == 'mqtts');
    _host.text = text.substring(match.end);
  }

  /// The settings as entered. Certificates only go with MQTTS: they stay on
  /// the screen while MQTT is selected, but aren't saved. A CA replaces the
  /// accepted key.
  MqttBrokerSettings get _entered {
    String pem(_PemKind kind) => _tls ? _pem[kind]! : '';
    final ca = pem(_PemKind.ca);
    return MqttBrokerSettings(
      url: '${_tls ? 'mqtts' : 'mqtt'}://${_host.text.trim()}',
      username: _username.text.trim(),
      password: _password.text,
      caPem: ca,
      pinnedKeySha256: _tls && ca.isEmpty ? _pinned : '',
      clientCertPem: pem(_PemKind.clientCert),
      clientKeyPem: pem(_PemKind.clientKey),
      separateDeviceLogin: _separateDeviceLogin,
      deviceUsername: _separateDeviceLogin ? _deviceUsername.text.trim() : '',
      devicePassword: _separateDeviceLogin ? _devicePassword.text : '',
      deviceClientCertPem: pem(_PemKind.deviceCert),
      deviceClientKeyPem: pem(_PemKind.deviceKey),
    );
  }

  bool get _dirty => _loaded && _entered != _saved;

  String? get _problem {
    final host = _host.text.trim();
    if (host.isEmpty) return "Enter the broker's host name or IP address.";
    final settings = _entered;
    if (settings.address == null) {
      return 'Enter the broker as a host name or IP address, with an '
          'optional :port.';
    }
    final device = ref.read(deviceMqttBrokerStateProvider);
    if (!_tls && device != null && device.tlsRequired) {
      return "The car's device uses LTE, so the broker needs MQTTS (TLS), "
          'for this phone too.';
    }
    return settings.problem;
  }

  Future<void> _pick(_PemKind kind) async {
    final PickedTextFile? file;
    try {
      file = await ref.read(textFilePickerProvider).pick();
    } on TextFilePickerException catch (e) {
      if (mounted) setState(() => _error = e.message);
      return;
    }
    if (file == null || !mounted) return;
    final (name, text) = (file.name, file.text.trim());
    final problem = kind.check(text);
    setState(() {
      _error = problem;
      if (problem != null) return;
      _pem[kind] = text;
      _pemFile[kind] = name;
    });
  }

  void _clearPem(_PemKind kind) => setState(() {
    _pem[kind] = '';
    _pemFile.remove(kind);
  });

  Future<void> _save() async {
    final problem = _problem;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    var settings = _entered;
    if (settings.trustMode != MqttBrokerTrustMode.none) {
      final checked = await _checkCertificate(settings);
      if (checked == null || !mounted) return;
      settings = checked;
    }
    await _store(settings);
  }

  /// Checks the broker's certificate like a browser: the phone's authorities
  /// trust it, or it is the key accepted before, or the user is shown it and
  /// asked. With an imported CA, that the certificate is from it. Nothing but
  /// the TLS handshake reaches the broker. Returns the settings with the key to
  /// pin, or null to not save.
  Future<MqttBrokerSettings?> _checkCertificate(
    MqttBrokerSettings settings,
  ) async {
    setState(() {
      _checking = true;
      _error = null;
    });
    final probe = ref.read(mqttCertificateProbeProvider);
    final address = settings.address!;
    final check = await probe(address, settings.caPem).whenComplete(() {
      if (mounted) setState(() => _checking = false);
    });
    if (!mounted) return null;
    if (settings.trustMode == MqttBrokerTrustMode.ca) {
      return _checkedWithCa(settings, check);
    }
    final pin = pinAfterCheck(check, settings.pinnedKeySha256);
    if (pin != null) {
      setState(() => _pinned = pin);
      return settings.copyWith(pinnedKeySha256: pin);
    }
    switch (check) {
      case BrokerCertificateUntrusted(:final certificate, :final pinnable):
        final trusted = await showDialog<bool>(
          context: context,
          builder: (_) => _TrustCertificateDialog(
            certificate: certificate,
            changed: settings.pinnedKeySha256.isNotEmpty,
            pinnable: pinnable,
          ),
        );
        if (trusted != true || !mounted) return null;
        setState(() => _pinned = certificate.publicKeySha256);
        return settings.copyWith(pinnedKeySha256: certificate.publicKeySha256);
      case BrokerCertificateCheckFailed(:final message):
        final saveAnyway = await confirmSettingsAction(
          context,
          title: "Couldn't check the certificate",
          message:
              '$message\n\nSave anyway? The app checks the certificate when '
              'it connects, and asks again when you save once the broker '
              'answers.',
          action: 'Save anyway',
        );
        return saveAnyway ? settings : null;
      case BrokerCertificateTrusted():
        return settings;
    }
  }

  /// With an imported CA: saves when the broker's certificate is from it, and
  /// otherwise says so and offers to save anyway.
  Future<MqttBrokerSettings?> _checkedWithCa(
    MqttBrokerSettings settings,
    BrokerCertificateCheck check,
  ) async {
    final String problem;
    switch (check) {
      case BrokerCertificateTrusted():
        return settings;
      case BrokerCertificateUntrusted(:final certificate):
        problem =
            "The broker's certificate (${certificate.name}, from "
            "${certificate.issuerName}) isn't from this CA, or doesn't name "
            'the host. The device would refuse it too.';
      case BrokerCertificateCheckFailed(:final message):
        problem = message;
    }
    final saveAnyway = await confirmSettingsAction(
      context,
      title: "Couldn't check the certificate",
      message: '$problem\n\nSave anyway?',
      action: 'Save anyway',
    );
    return saveAnyway ? settings : null;
  }

  Future<void> _remove() async {
    final confirmed = await confirmSettingsAction(
      context,
      title: 'Remove the broker?',
      message:
          'Away from the car, the app can no longer reach it until you set '
          'a broker again.',
      action: 'Remove',
      danger: true,
    );
    if (!confirmed || !mounted) return;
    await _store(null);
  }

  /// Saves [settings] on the phone (null removes them), then sends them to
  /// the device, or leaves them waiting for the next Bluetooth connection.
  Future<void> _store(MqttBrokerSettings? settings) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(mqttBrokerSettingsProvider.notifier).save(settings);
      if (!mounted) return;
      if (settings == null) {
        _fill(null);
      } else {
        _saved = settings;
      }
      final sync = ref.read(mqttBrokerDeviceSyncProvider.notifier);
      await sync.saved();
      if (!mounted) return;
      final done = _savedMessage(
        removed: settings == null,
        sync: ref.read(mqttBrokerDeviceSyncProvider),
      );
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(done)));
    } catch (e) {
      if (mounted) setState(() => _error = "Couldn't save the broker: $e");
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  static String _savedMessage({
    required bool removed,
    required MqttBrokerDeviceSync sync,
  }) {
    final what = removed ? 'Broker removed' : 'Broker saved';
    if (sync.status == MqttBrokerDeviceSyncStatus.sent) {
      return '$what on this phone and the device.';
    }
    if (sync.status == MqttBrokerDeviceSyncStatus.refused) {
      return '$what on this phone. The device refused it.';
    }
    return '$what on this phone. The device gets it on the next Bluetooth '
        'connection.';
  }

  /// Asks before leaving with changes that aren't saved.
  Future<void> _confirmLeave() async {
    final leave = await confirmSettingsAction(
      context,
      title: 'Discard your changes?',
      message: "The broker settings you changed aren't saved.",
      action: 'Discard',
      danger: true,
    );
    if (leave && mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final stored = ref.watch(mqttBrokerSettingsProvider);
    final debugDefault = stored.value == null
        ? debugMqttBrokerSettings()
        : null;
    final deviceKeyId = ref.watch(
      pairedVehicleProvider.select((v) => v?.deviceKeyId),
    );
    final clientKeyId = ref.watch(clientKeyIdProvider).value;
    final tokens = context.tokens;
    final textTheme = Theme.of(context).textTheme;
    final defaultPort = _tls
        ? MqttBrokerAddress.tlsPort
        : MqttBrokerAddress.plainPort;

    final busy = _saving || _checking;

    Widget field(
      TextEditingController controller,
      String label, {
      String? hint,
      String? helper,
      bool obscure = false,
      TextInputType? keyboard,
      ValueChanged<String>? onChanged,
    }) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: TextField(
        controller: controller,
        enabled: !busy,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: keyboard,
        onChanged: onChanged,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 3,
        ),
      ),
    );

    Widget pemRow(_PemKind kind) => _PemFileRow(
      title: kind.title,
      helper: kind.helper,
      set: _pem[kind]!.isNotEmpty,
      fileName: _pemFile[kind],
      enabled: !busy,
      onPick: () => _pick(kind),
      onClear: () => _clearPem(kind),
    );

    return PopScope(
      canPop: !_dirty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _confirmLeave();
      },
      child: Scaffold(
        appBar: AppBar(title: const Text('MQTT broker')),
        body: ListView(
          padding: EdgeInsets.fromLTRB(
            16,
            8,
            16,
            24 + MediaQuery.paddingOf(context).bottom,
          ),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
              child: Text(
                'Away from the car, the app reaches it through an MQTT broker '
                'you run, like Mosquitto or the Home Assistant add-on. '
                "Everything is encrypted between this phone and the car's "
                "device, so the broker can't read the car's state or send it "
                'commands. A password and TLS are optional. The app gives '
                "these settings to the car's device over Bluetooth.",
                style: textTheme.bodyMedium?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            ),
            if (debugDefault != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                child: Text(
                  'Debug build: until you save one, the app uses '
                  '${debugDefault.address ?? debugDefault.url} from '
                  'config.toml.',
                  style: textTheme.bodySmall?.copyWith(
                    color: tokens.textSecondary,
                  ),
                ),
              ),
            const SettingsSectionTitle('Broker'),
            SettingsCard(
              children: [
                SettingsControlRow(
                  title: 'Protocol',
                  child: SegmentedButton<bool>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(value: false, label: Text('MQTT')),
                      ButtonSegment(value: true, label: Text('MQTTS (TLS)')),
                    ],
                    selected: {_tls},
                    onSelectionChanged: busy
                        ? null
                        : (picked) => setState(() => _tls = picked.single),
                  ),
                ),
                field(
                  _host,
                  'Host',
                  hint: 'broker.example.com',
                  helper:
                      'A host name or IP address. Add :port if it '
                      "isn't $defaultPort.",
                  keyboard: TextInputType.url,
                  onChanged: _hostChanged,
                ),
                field(_username, 'Username (optional)'),
                field(_password, 'Password (optional)', obscure: true),
              ],
            ),
            if (_tls) ...[
              const SettingsSectionTitle('Certificate'),
              SettingsCard(
                children: [
                  _TrustRow(
                    ca: _pem[_PemKind.ca]!.isNotEmpty,
                    pinned: _pinned,
                    enabled: !busy,
                    onForget: () => setState(() => _pinned = ''),
                  ),
                  pemRow(_PemKind.ca),
                ],
              ),
            ],
            if (_error case final error?)
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
                child: Text(
                  error,
                  style: textTheme.bodyMedium?.copyWith(color: tokens.danger),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 8,
                children: [
                  if (stored.value != null)
                    TextButton(
                      onPressed: busy ? null : _remove,
                      child: Text(
                        'Remove',
                        style: TextStyle(color: tokens.danger),
                      ),
                    ),
                  FilledButton(
                    onPressed: busy ? null : _save,
                    child: Text(_checking ? 'Checking…' : 'Save'),
                  ),
                ],
              ),
            ),
            const SettingsSectionTitle('Status'),
            const _StatusCard(),
            const SettingsSectionTitle('Advanced'),
            SettingsCard(
              children: [
                ExpansionTile(
                  title: const Text('Device login and client certificates'),
                  subtitle: const Text(
                    'Only for a broker whose access rules need them.',
                  ),
                  shape: const Border(),
                  collapsedShape: const Border(),
                  children: [
                    SwitchListTile(
                      title: const Text('Separate login for the device'),
                      subtitle: const Text(
                        'By default the device logs in like this phone.',
                      ),
                      value: _separateDeviceLogin,
                      onChanged: busy
                          ? null
                          : (on) => setState(() => _separateDeviceLogin = on),
                    ),
                    if (_separateDeviceLogin) ...[
                      field(_deviceUsername, "Device's username (optional)"),
                      field(
                        _devicePassword,
                        "Device's password (optional)",
                        obscure: true,
                      ),
                    ],
                    if (_tls)
                      for (final kind in _PemKind.clientKinds) pemRow(kind)
                    else
                      const ListTile(
                        subtitle: Text('Client certificates need MQTTS.'),
                      ),
                  ],
                ),
              ],
            ),
            const SettingsSectionTitle('For access rules on the broker'),
            SettingsCard(
              children: [
                _KeyIdRow(
                  title: 'Device key ID',
                  value: deviceKeyId,
                  missing: 'Connect over Bluetooth first',
                ),
                _KeyIdRow(title: "This phone's key ID", value: clientKeyId),
              ],
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 0),
              child: Text(
                'The device and this phone only use topics under '
                'opencar/<device key ID>/. The device connects with its key ID '
                'as client ID, this phone with its key ID and a random suffix.',
                style: textTheme.bodySmall?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// How the broker's certificate is trusted, with a way to forget an accepted
/// key.
class _TrustRow extends StatelessWidget {
  const _TrustRow({
    required this.ca,
    required this.pinned,
    required this.enabled,
    required this.onForget,
  });

  final bool ca;
  final String pinned;
  final bool enabled;
  final VoidCallback onForget;

  @override
  Widget build(BuildContext context) {
    const checked =
        "Saving checks the broker's certificate. If this phone doesn't trust "
        'it, the app shows it and asks you.';
    if (ca) {
      return const SettingsRow(
        title: 'Trusted by',
        subtitle: 'The broker must have a certificate from your CA.',
        value: 'Your CA',
      );
    }
    final key = fromHex(pinned);
    if (key == null || key.isEmpty) {
      return const SettingsRow(
        title: 'Trusted by',
        subtitle: checked,
        value: 'Public authorities',
      );
    }
    return ListTile(
      minTileHeight: kSettingsRowMinHeight,
      enabled: enabled,
      title: const Text("Trusted by the broker's key"),
      subtitle: Text(
        'You accepted it. SHA-256 of the key:\n${colonFingerprint(key)}',
      ),
      isThreeLine: true,
      trailing: IconButton(
        tooltip: 'Forget',
        icon: const Icon(Icons.close),
        onPressed: enabled ? onForget : null,
      ),
    );
  }
}

/// Whether this phone and the car's device reach the broker, and whether the
/// device has the settings saved here.
class _StatusCard extends ConsumerWidget {
  const _StatusCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final relay = ref.watch(mqttRelayStatusProvider);
    final device = ref.watch(deviceMqttBrokerStateProvider);
    final sync = ref.watch(mqttBrokerDeviceSyncProvider);
    final differs = ref.watch(deviceMqttBrokerDiffersProvider);
    final bluetooth = ref.watch(
      transportTypeProvider.select((t) => t.carriesSystemCommands),
    );
    final saved = ref.watch(mqttBrokerSettingsProvider).value != null;
    final resend = ref.read(mqttBrokerDeviceSyncProvider.notifier).resend;

    final syncText = _syncText(sync, differs: differs);
    // Not after a refusal: the same settings would only be refused again.
    final canResend =
        bluetooth &&
        differs &&
        sync.status != MqttBrokerDeviceSyncStatus.sending &&
        sync.status != MqttBrokerDeviceSyncStatus.refused;

    return SettingsCard(
      children: [
        SettingsRow(
          title: 'This phone',
          subtitle:
              relay?.message ??
              'Not in use while the car is in Bluetooth or Wi-Fi reach.',
        ),
        SettingsRow(
          title: "The car's device",
          subtitle: device == null
              ? 'Connect over Bluetooth to see it.'
              : _deviceText(device),
        ),
        if (syncText != null)
          ListTile(
            minTileHeight: kSettingsRowMinHeight,
            subtitle: Text(syncText),
            trailing: canResend
                ? TextButton(
                    onPressed: resend,
                    child: Text(saved ? 'Send to device' : 'Clear on device'),
                  )
                : null,
          ),
      ],
    );
  }

  /// Whether the device has the settings saved on this phone.
  static String? _syncText(MqttBrokerDeviceSync sync, {required bool differs}) {
    switch (sync.status) {
      case MqttBrokerDeviceSyncStatus.pending:
        if (sync.message case final message?) return message;
        return 'The device still has its old broker settings. It gets these '
            'on the next Bluetooth connection.';
      case MqttBrokerDeviceSyncStatus.sending:
        return 'Sending them to the device…';
      case MqttBrokerDeviceSyncStatus.refused:
        return 'The device refused these settings: ${sync.message}';
      case MqttBrokerDeviceSyncStatus.idle || MqttBrokerDeviceSyncStatus.sent:
        if (differs) return 'The device has other broker settings than these.';
        return null;
    }
  }

  static String _deviceText(MqttBrokerState device) {
    final connection = mqttBrokerConnectionText(device);
    if (device.source == MqttBrokerSource.MQTT_BROKER_SOURCE_BUILT_IN) {
      return '$connection It uses the broker built into its firmware.';
    }
    return connection;
  }
}

/// A broker certificate the phone doesn't trust, shown like a browser does
/// before the user trusts it. Pops true to trust it.
class _TrustCertificateDialog extends StatelessWidget {
  const _TrustCertificateDialog({
    required this.certificate,
    required this.changed,
    required this.pinnable,
  });

  final BrokerCertificate certificate;

  /// The user had accepted another key for this broker.
  final bool changed;

  /// Its key can be trusted alone. Otherwise the dialog asks to import the CA.
  final bool pinnable;

  static const _untrustedText =
      "This phone doesn't trust the broker's certificate, as with a "
      "self-signed one. Check that its fingerprint is your broker's before "
      'you trust it. The app and the device then trust only this key.';
  static const _changedText =
      "This isn't the key you trusted before. If you didn't change the "
      "broker's certificate, someone may be intercepting the connection: "
      "don't trust it unless you know why it changed.";

  static const _caText =
      "The broker's certificate comes from a CA this phone doesn't know. To "
      "trust it, import that CA's certificate under Certificate.";

  static String _date(DateTime date) {
    final local = date.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)}';
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final textTheme = Theme.of(context).textTheme;
    final fingerprint = colonFingerprint(fromHex(certificate.sha256)!);
    final validFrom = _date(certificate.notBefore);
    final validUntil = _date(certificate.notAfter);

    Widget detail(String label, String value) => Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: textTheme.labelMedium?.copyWith(color: tokens.textSecondary),
          ),
          SelectableText(value, style: textTheme.bodyMedium),
        ],
      ),
    );

    var title = 'Trust this broker?';
    var text = _untrustedText;
    if (!pinnable) {
      title = "Import the broker's CA";
      text = _caText;
    } else if (changed) {
      title = "The broker's certificate changed";
      text = _changedText;
    }
    return AlertDialog(
      title: Text(title),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(text),
            detail('Name', certificate.name),
            detail(
              'Issued by',
              certificate.selfSigned
                  ? 'Itself (self-signed)'
                  : certificate.issuerName,
            ),
            detail('Valid', '$validFrom to $validUntil'),
            detail('SHA-256 fingerprint', fingerprint),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(pinnable ? 'Cancel' : 'OK'),
        ),
        if (pinnable)
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              'Trust',
              style: changed ? TextStyle(color: tokens.danger) : null,
            ),
          ),
      ],
    );
  }
}

/// A key ID, copied when tapped.
class _KeyIdRow extends StatelessWidget {
  const _KeyIdRow({required this.title, this.value, this.missing = '—'});

  final String title;
  final String? value;
  final String missing;

  @override
  Widget build(BuildContext context) {
    final value = this.value;
    return SettingsRow(
      title: title,
      value: value ?? missing,
      onTap: value == null
          ? null
          : () {
              Clipboard.setData(ClipboardData(text: value));
              ScaffoldMessenger.of(
                context,
              ).showSnackBar(SnackBar(content: Text('$title copied.')));
            },
    );
  }
}

/// The certificates and keys of a TLS broker.
enum _PemKind {
  ca(
    title: 'CA certificate',
    helper:
        'Instead of trusting one certificate: your own CA, so a renewed '
        'broker certificate with a new key keeps working.',
  ),
  clientCert(
    title: "This phone's certificate",
    helper: "Only if the broker asks for this phone's certificate (mTLS).",
  ),
  clientKey(
    title: "This phone's key",
    helper: "Goes with this phone's certificate.",
  ),
  deviceCert(
    title: "Device's certificate",
    helper: "Only if the broker asks for the device's certificate (mTLS).",
  ),
  deviceKey(
    title: "Device's key",
    helper: "Goes with the device's certificate, without a password.",
  );

  /// The mTLS certificates and keys, in the advanced section.
  static const clientKinds = [clientCert, clientKey, deviceCert, deviceKey];

  const _PemKind({required this.title, required this.helper});

  final String title;
  final String helper;

  /// What is wrong with [pem] for this slot, or null.
  String? check(String pem) {
    if (this == _PemKind.clientKey || this == _PemKind.deviceKey) {
      if (_privateKeyPem.hasMatch(pem)) return null;
      return "That file isn't a private key in PEM "
          '(-----BEGIN PRIVATE KEY-----).';
    }
    if (pem.contains('-----BEGIN CERTIFICATE-----')) return null;
    return "That file isn't a certificate in PEM "
        '(-----BEGIN CERTIFICATE-----).';
  }
}

/// PKCS#8, PKCS#1 (RSA) or SEC1 (EC), maybe encrypted.
final _privateKeyPem = RegExp('-----BEGIN [A-Z ]*PRIVATE KEY-----');

/// A certificate or key, picked from a file.
class _PemFileRow extends StatelessWidget {
  const _PemFileRow({
    required this.title,
    required this.helper,
    required this.set,
    required this.fileName,
    required this.enabled,
    required this.onPick,
    required this.onClear,
  });

  final String title;
  final String helper;
  final bool set;

  /// The file it was just picked from, if it was.
  final String? fileName;
  final bool enabled;
  final VoidCallback onPick;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final status = switch (fileName) {
      _ when !set => 'Not set',
      final name? when name.isNotEmpty => name,
      _ => 'Set',
    };
    return ListTile(
      minTileHeight: kSettingsRowMinHeight,
      enabled: enabled,
      onTap: onPick,
      title: Text(title),
      subtitle: Text('$status\n$helper'),
      isThreeLine: true,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (set)
            IconButton(
              tooltip: 'Clear',
              icon: const Icon(Icons.close),
              onPressed: enabled ? onClear : null,
            ),
          TextButton(
            onPressed: enabled ? onPick : null,
            child: Text(set ? 'Change' : 'Choose file'),
          ),
        ],
      ),
    );
  }
}
