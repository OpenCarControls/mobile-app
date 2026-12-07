import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/platform/text_file_picker.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/screens/mqtt_broker_screen.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';

const _caPem = '-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----';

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

class _FakePicker extends TextFilePicker {
  PickedTextFile? next;

  @override
  Future<PickedTextFile?> pick() async => next;
}

const _config = PairedVehicleConfig(
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: '00:11:22:33:44:55',
  transportPreference: TransportPreference.ble,
);

/// Opens the broker screen from a home page, so that leaving it can be seen.
Future<(_MemoryStore, _FakePicker)> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(400, 2000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = _MemoryStore();
  final picker = _FakePicker();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        initialPairedVehiclesProvider.overrideWithValue(
          PairedVehicles.of(_config),
        ),
        secretStoreProvider.overrideWithValue(store),
        clientKeyIdProvider.overrideWith((_) async => '0123456789abcdef0123'),
        textFilePickerProvider.overrideWithValue(picker),
      ],
      child: MaterialApp(
        theme: buildAppTheme(defaultSkin, Brightness.light),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => MqttBrokerScreen.open(context),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
  return (store, picker);
}

Finder get _host => find.widgetWithText(TextField, 'Host');

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows the certificates only for MQTTS', (tester) async {
    await _pump(tester);
    expect(find.text('CA certificate'), findsOneWidget);

    await tester.tap(find.text('MQTT'));
    await tester.pumpAndSettle();
    expect(find.text('CA certificate'), findsNothing);
    expect(find.text('Client key'), findsNothing);
  });

  testWidgets('a typed scheme picks the protocol', (tester) async {
    await _pump(tester);
    await tester.enterText(_host, 'mqtt://broker.lan:1884');
    await tester.pumpAndSettle();

    expect(find.text('broker.lan:1884'), findsOneWidget);
    expect(find.text('CA certificate'), findsNothing);
  });

  testWidgets('picks a certificate from a file and saves it', (tester) async {
    final (store, picker) = await _pump(tester);
    picker.next = const PickedTextFile(name: 'ca.pem', text: '$_caPem\n');
    await tester.enterText(_host, 'broker.example.org');
    await tester.tap(find.text('Choose file').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('ca.pem'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = await MqttBrokerStore(store).load(_config.storageKey);
    expect(saved?.url, 'mqtts://broker.example.org');
    expect(saved?.caPem, _caPem);

    // Saved: leaving doesn't ask.
    await _back(tester);
    expect(find.byType(MqttBrokerScreen), findsNothing);
  });

  testWidgets('refuses a file that is not a certificate', (tester) async {
    final (_, picker) = await _pump(tester);
    picker.next = const PickedTextFile(name: 'notes.txt', text: 'hello');
    await tester.tap(find.text('Choose file').first);
    await tester.pumpAndSettle();

    expect(find.textContaining("isn't a certificate"), findsOneWidget);
    expect(find.textContaining('notes.txt'), findsNothing);
  });

  testWidgets('asks before leaving with unsaved changes', (tester) async {
    await _pump(tester);
    await tester.enterText(_host, 'broker.example.org');
    await tester.pumpAndSettle();

    await _back(tester);
    expect(find.text('Discard your changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(MqttBrokerScreen), findsOneWidget);

    await _back(tester);
    await tester.tap(find.text('Discard'));
    await tester.pumpAndSettle();
    expect(find.byType(MqttBrokerScreen), findsNothing);
  });

  testWidgets('leaves without asking when nothing changed', (tester) async {
    await _pump(tester);
    await _back(tester);
    expect(find.text('Discard your changes?'), findsNothing);
    expect(find.byType(MqttBrokerScreen), findsNothing);
  });
}
