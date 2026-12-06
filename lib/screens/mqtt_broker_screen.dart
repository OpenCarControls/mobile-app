import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:open_car_app/config/mqtt_broker_settings.dart';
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
  final _url = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _ca = TextEditingController();
  final _clientCert = TextEditingController();
  final _clientKey = TextEditingController();
  bool _loaded = false;
  bool _saving = false;
  String? _error;

  List<TextEditingController> get _controllers => [
    _url,
    _username,
    _password,
    _ca,
    _clientCert,
    _clientKey,
  ];

  @override
  void initState() {
    super.initState();
    ref.listenManual(mqttBrokerSettingsProvider, (_, next) {
      if (_loaded || !next.hasValue) return;
      _loaded = true;
      _fill(next.value);
    }, fireImmediately: true);
  }

  @override
  void dispose() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    super.dispose();
  }

  void _fill(MqttBrokerSettings? settings) {
    _url.text = settings?.url ?? '';
    _username.text = settings?.username ?? '';
    _password.text = settings?.password ?? '';
    _ca.text = settings?.caPem ?? '';
    _clientCert.text = settings?.clientCertPem ?? '';
    _clientKey.text = settings?.clientKeyPem ?? '';
  }

  MqttBrokerSettings get _entered => MqttBrokerSettings(
    url: _url.text.trim(),
    username: _username.text.trim(),
    password: _password.text,
    caPem: _ca.text.trim(),
    clientCertPem: _clientCert.text.trim(),
    clientKeyPem: _clientKey.text.trim(),
  );

  Future<void> _save() async {
    final settings = _entered;
    final problem = settings.problem;
    if (problem != null) {
      setState(() => _error = problem);
      return;
    }
    const done =
        'Broker saved. The app connects through it when the car is out of '
        'Bluetooth and Wi-Fi reach.';
    await _store(settings, done);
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
    _fill(null);
    await _store(null, 'Broker removed.');
  }

  Future<void> _store(MqttBrokerSettings? settings, String done) async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(mqttBrokerSettingsProvider.notifier).save(settings);
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(done)));
      }
    } catch (e) {
      if (mounted) setState(() => _error = "Couldn't save the broker: $e");
    } finally {
      if (mounted) setState(() => _saving = false);
    }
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
    final monospace = textTheme.bodySmall?.copyWith(fontFamily: 'monospace');

    Widget field(
      TextEditingController controller,
      String label, {
      String? hint,
      String? helper,
      bool obscure = false,
      bool pem = false,
      TextInputType? keyboard,
    }) => Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: TextField(
        controller: controller,
        enabled: !_saving,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        keyboardType: pem ? TextInputType.multiline : keyboard,
        minLines: pem ? 2 : 1,
        maxLines: pem ? 6 : 1,
        style: pem ? monospace : null,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          helperText: helper,
          helperMaxLines: 3,
        ),
      ),
    );

    return Scaffold(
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
              field(
                _url,
                'Address',
                hint: 'mqtts://broker.example.com',
                helper:
                    'mqtt:// for plain TCP (port 1883), mqtts:// for TLS '
                    '(port 8883). Add :port for another one.',
                keyboard: TextInputType.url,
              ),
              field(_username, 'Username (optional)'),
              field(_password, 'Password (optional)', obscure: true),
            ],
          ),
          const SettingsSectionTitle('TLS certificates (optional)'),
          SettingsCard(
            children: [
              field(
                _ca,
                'CA certificate (PEM)',
                helper:
                    "Only for a broker whose certificate isn't from a "
                    'public authority, like your own CA.',
                pem: true,
              ),
              field(
                _clientCert,
                'Client certificate (PEM)',
                helper:
                    "Only if the broker asks for this phone's certificate "
                    '(mTLS).',
                pem: true,
              ),
              field(_clientKey, 'Client key (PEM)', pem: true),
            ],
          ),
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
