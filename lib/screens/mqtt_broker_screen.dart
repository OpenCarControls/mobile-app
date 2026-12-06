import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/platform/text_file_picker.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/widgets/settings_rows.dart';

/// The MQTT broker that relays the current vehicle's secure channel when the
/// phone is away from it. See "MQTT broker" in `docs/ui-screens.md` and
/// `docs/mqtt-relay.md`.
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

  /// MQTTS rather than plain MQTT.
  bool _tls = true;

  /// Each certificate or key (PEM), empty when not set, and the name of the
  /// file it was picked from on this screen.
  final _pem = {for (final kind in _PemKind.values) kind: ''};
  final _pemFile = <_PemKind, String>{};

  /// What was last loaded or saved, to tell whether there are changes.
  MqttBrokerSettings? _saved;
  bool _loaded = false;
  bool _saving = false;
  String? _error;

  List<TextEditingController> get _controllers => [
    _host,
    _username,
    _password,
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
    _pem[_PemKind.ca] = settings?.caPem ?? '';
    _pem[_PemKind.clientCert] = settings?.clientCertPem ?? '';
    _pem[_PemKind.clientKey] = settings?.clientKeyPem ?? '';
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
  /// the screen while MQTT is selected, but aren't saved.
  MqttBrokerSettings get _entered => MqttBrokerSettings(
    url: '${_tls ? 'mqtts' : 'mqtt'}://${_host.text.trim()}',
    username: _username.text.trim(),
    password: _password.text,
    caPem: _tls ? _pem[_PemKind.ca]! : '',
    clientCertPem: _tls ? _pem[_PemKind.clientCert]! : '',
    clientKeyPem: _tls ? _pem[_PemKind.clientKey]! : '',
  );

  bool get _dirty => _loaded && _entered != _saved;

  String? get _problem {
    final host = _host.text.trim();
    if (host.isEmpty) return "Enter the broker's host name or IP address.";
    final settings = _entered;
    if (settings.address == null) {
      return 'Enter the broker as a host name or IP address, with an '
          'optional :port.';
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
    const done =
        'Broker saved. The app connects through it when the car is out of '
        'Bluetooth and Wi-Fi reach.';
    await _store(_entered, done);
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
    await _store(null, 'Broker removed.');
  }

  Future<void> _store(MqttBrokerSettings? settings, String done) async {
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
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(done)));
    } catch (e) {
      if (mounted) setState(() => _error = "Couldn't save the broker: $e");
    } finally {
      if (mounted) setState(() => _saving = false);
    }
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
        enabled: !_saving,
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
      enabled: !_saving,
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
                'commands. A password and TLS are optional.',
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
                    onSelectionChanged: _saving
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
              const SettingsSectionTitle('TLS certificates (optional)'),
              SettingsCard(
                children: [for (final kind in _PemKind.values) pemRow(kind)],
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
                      onPressed: _saving ? null : _remove,
                      child: Text(
                        'Remove',
                        style: TextStyle(color: tokens.danger),
                      ),
                    ),
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: const Text('Save'),
                  ),
                ],
              ),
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

/// The certificates and key of a TLS broker.
enum _PemKind {
  ca(
    title: 'CA certificate',
    helper:
        "Only for a broker whose certificate isn't from a public authority, "
        'like your own CA.',
  ),
  clientCert(
    title: 'Client certificate',
    helper: "Only if the broker asks for this phone's certificate (mTLS).",
  ),
  clientKey(title: 'Client key', helper: 'Goes with the client certificate.');

  const _PemKind({required this.title, required this.helper});

  final String title;
  final String helper;

  /// What is wrong with [pem] for this slot, or null.
  String? check(String pem) {
    if (this == _PemKind.clientKey) {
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
