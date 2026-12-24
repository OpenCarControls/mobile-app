import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/config/notification_settings.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/platform/text_file_picker.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/notification_settings_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/screens/mqtt_broker_screen.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/transport/mqtt_certificate_probe.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

/// A Bluetooth link where this phone isn't validated: nothing is sent to the
/// device, the settings wait.
class _UnvalidatedLink implements CarTransport {
  @override
  TransportType get transportType => TransportType.ble;

  @override
  Stream<DeviceToApp> get messages => const Stream.empty();

  @override
  Future<void> send(AppToDevice message) async {}

  @override
  void dispose() {}
}

/// The certificate checks the screen asked for, answered with [next].
class _FakeProbe {
  BrokerCertificateCheck next = const BrokerCertificateTrusted();
  final checked = <String>[];
  final caPems = <String>[];

  Future<BrokerCertificateCheck> call(
    MqttBrokerAddress address,
    String caPem,
  ) async {
    checked.add('$address');
    caPems.add(caPem);
    return next;
  }
}

/// The self-signed certificate of the firmware's and the app's tests.
final _selfSigned = BrokerCertificate(
  subject: '/CN=broker.test',
  issuer: '/CN=broker.test',
  notBefore: DateTime.utc(2026, 12, 8),
  notAfter: DateTime.utc(2036, 12, 5),
  sha256: '6ce693f4fc5aceadad4862adf5486516d26d83e44d853af6395ab7269a1171e5',
  publicKeySha256:
      '92d70ae6947d808845035b72a34253b378bbdfc2262f0173adaa2d40561d5e18',
);

const _config = PairedVehicleConfig(
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: '00:11:22:33:44:55',
  transportPreference: TransportPreference.ble,
);

late _FakeProbe _probe;

/// Opens the broker screen from a home page, so that leaving it can be seen.
Future<(_MemoryStore, _FakePicker)> _pump(
  WidgetTester tester, {
  MqttBrokerSettings? saved,
  bool notifications = false,
}) async {
  tester.view.physicalSize = const Size(400, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final store = _MemoryStore();
  if (saved != null) {
    await MqttBrokerStore(store).save(_config.storageKey, saved);
  }
  final picker = _FakePicker();
  _probe = _FakeProbe();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        initialPairedVehiclesProvider.overrideWithValue(
          PairedVehicles.of(_config),
        ),
        secretStoreProvider.overrideWithValue(store),
        clientKeyIdProvider.overrideWith((_) async => '0123456789abcdef0123'),
        textFilePickerProvider.overrideWithValue(picker),
        carTransportProvider.overrideWithValue(_UnvalidatedLink()),
        mqttCertificateProbeProvider.overrideWithValue(_probe.call),
        notificationsSupportedProvider.overrideWithValue(notifications),
        notificationPermissionProvider.overrideWithValue(() async => true),
        stateCheckSchedulerProvider.overrideWithValue(
          ({required bool any}) async {},
        ),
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
Finder get _username => find.widgetWithText(TextField, 'Username');

Future<void> _back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  group('offering notifications', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    Future<void> save(WidgetTester tester, String host) async {
      await tester.enterText(_host, host);
      await tester.enterText(_username, 'phone');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
    }

    testWidgets('a saved broker offers them, and they can be turned on', (
      tester,
    ) async {
      await _pump(tester, notifications: true);
      await save(tester, 'broker.test');
      expect(find.text('Get notified?'), findsOneWidget);

      await tester.tap(find.text('Turn on'));
      await tester.pumpAndSettle();
      expect(await loadNotifyingVehicles(), {_config.storageKey});
    });

    testWidgets('they are offered only once', (tester) async {
      await _pump(tester, notifications: true);
      await save(tester, 'broker.test');
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(await loadNotifyingVehicles(), isEmpty);

      await save(tester, 'other.test');
      expect(find.text('Get notified?'), findsNothing);
    });

    testWidgets('removing the broker offers nothing', (tester) async {
      await _pump(
        tester,
        notifications: true,
        saved: const MqttBrokerSettings(url: 'mqtt://broker.lan'),
      );
      await tester.tap(find.text('Remove'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Remove').last);
      await tester.pumpAndSettle();
      expect(find.text('Get notified?'), findsNothing);
    });
  });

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
    await tester.enterText(_username, 'phone');
    await tester.tap(find.text('Choose file').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('ca.pem'), findsOneWidget);

    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    final saved = await MqttBrokerStore(store).load(_config.storageKey);
    expect(saved?.url, 'mqtts://broker.example.org');
    expect(saved?.caPem, _caPem);
    // Checked against that CA first.
    expect(_probe.caPems, [_caPem]);

    // Saved: leaving doesn't ask.
    await _back(tester);
    expect(find.byType(MqttBrokerScreen), findsNothing);
  });

  testWidgets('a certificate not from the imported CA is caught', (
    tester,
  ) async {
    final (store, picker) = await _pump(tester);
    picker.next = const PickedTextFile(name: 'ca.pem', text: _caPem);
    _probe.next = BrokerCertificateUntrusted(_selfSigned);
    await tester.enterText(_host, 'broker.test');
    await tester.enterText(_username, 'phone');
    await tester.tap(find.text('Choose file').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.textContaining("isn't from this CA"), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(await MqttBrokerStore(store).load(_config.storageKey), isNull);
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

  group('trusting the broker', () {
    Future<void> enterBroker(WidgetTester tester) async {
      await tester.enterText(_host, 'broker.test');
      await tester.enterText(
        find.widgetWithText(TextField, 'Username'),
        'phone',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Password'),
        'secret',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
    }

    testWidgets('a public certificate is saved without asking', (tester) async {
      final (store, _) = await _pump(tester);
      await enterBroker(tester);

      expect(_probe.checked, ['mqtts://broker.test:8883']);
      expect(find.text('Trust this broker?'), findsNothing);
      final saved = await MqttBrokerStore(store).load(_config.storageKey);
      expect(saved?.trustMode, MqttBrokerTrustMode.publicAuthorities);
      expect(saved?.password, 'secret');
    });

    testWidgets('asks before trusting a self-signed one', (tester) async {
      final (store, _) = await _pump(tester);
      _probe.next = BrokerCertificateUntrusted(_selfSigned);
      await enterBroker(tester);

      expect(find.text('Trust this broker?'), findsOneWidget);
      expect(find.text('broker.test'), findsWidgets);
      expect(find.text('Itself (self-signed)'), findsOneWidget);
      expect(find.text('2026-12-08 to 2036-12-05'), findsOneWidget);
      expect(find.textContaining('6C:E6:93:F4'), findsOneWidget);
      // Nothing is saved, so the relay can't log in, before the answer.
      expect(await MqttBrokerStore(store).load(_config.storageKey), isNull);

      await tester.tap(find.text('Trust'));
      await tester.pumpAndSettle();
      final saved = await MqttBrokerStore(store).load(_config.storageKey);
      expect(saved?.pinnedKeySha256, _selfSigned.publicKeySha256);
      expect(find.text("Trusted by the broker's key"), findsOneWidget);
    });

    testWidgets('saves nothing when not trusted', (tester) async {
      final (store, _) = await _pump(tester);
      _probe.next = BrokerCertificateUntrusted(_selfSigned);
      await enterBroker(tester);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(await MqttBrokerStore(store).load(_config.storageKey), isNull);
    });

    testWidgets("asks to import a private CA's certificate", (tester) async {
      final (store, _) = await _pump(tester);
      _probe.next = BrokerCertificateUntrusted(_selfSigned, pinnable: false);
      await enterBroker(tester);

      expect(find.text("Import the broker's CA"), findsOneWidget);
      expect(find.text('Trust'), findsNothing);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(await MqttBrokerStore(store).load(_config.storageKey), isNull);
    });

    testWidgets('the key accepted before is kept without asking', (
      tester,
    ) async {
      final (store, _) = await _pump(
        tester,
        saved: MqttBrokerSettings(
          url: 'mqtts://broker.test',
          username: 'phone',
          pinnedKeySha256: _selfSigned.publicKeySha256,
        ),
      );
      _probe.next = BrokerCertificateUntrusted(_selfSigned);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(_probe.checked, hasLength(1));
      expect(find.text('Trust this broker?'), findsNothing);
      final saved = await MqttBrokerStore(store).load(_config.storageKey);
      expect(saved?.pinnedKeySha256, _selfSigned.publicKeySha256);
    });

    testWidgets('a changed key is refused until trusted again', (tester) async {
      final old = '00' * 32;
      final (store, _) = await _pump(
        tester,
        saved: MqttBrokerSettings(
          url: 'mqtts://broker.test',
          username: 'phone',
          pinnedKeySha256: old,
        ),
      );
      _probe.next = BrokerCertificateUntrusted(_selfSigned);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text("The broker's certificate changed"), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      final saved = await MqttBrokerStore(store).load(_config.storageKey);
      expect(saved?.pinnedKeySha256, old);
    });
  });

  testWidgets('says the device gets the settings on the next connection', (
    tester,
  ) async {
    final (store, _) = await _pump(tester);
    await tester.enterText(_host, 'broker.test');
    await tester.enterText(_username, 'phone');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining('The device still has its old broker settings'),
      findsOneWidget,
    );
    expect(
      await MqttBrokerStore(store).isDevicePending(_config.storageKey),
      isTrue,
    );
  });

  group('without a login', () {
    testWidgets('warns before saving a public broker', (tester) async {
      final (store, _) = await _pump(tester);
      await tester.enterText(_host, 'broker.example.org');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Save without a login?'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(await MqttBrokerStore(store).load(_config.storageKey), isNull);

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save anyway'));
      await tester.pumpAndSettle();
      final saved = await MqttBrokerStore(store).load(_config.storageKey);
      expect(saved?.username, '');
      expect(tester.testTextInput.isVisible, isFalse);
    });

    testWidgets('saves a private broker without asking', (tester) async {
      final (store, _) = await _pump(tester);
      await tester.enterText(_host, 'mqtt://192.168.0.10');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Save without a login?'), findsNothing);
      final saved = await MqttBrokerStore(store).load(_config.storageKey);
      expect(saved?.url, 'mqtt://192.168.0.10');
    });
  });
}
