import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/platform/bluetooth_bond.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/screens/unpair_flow.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _address = '00:11:22:33:44:55';

PairedVehicleConfig _vehicle(String id, String address) => PairedVehicleConfig(
  id: id,
  name: id,
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: address,
  transportPreference: TransportPreference.ble,
);

/// A device with [phones] paired phones, this one the last.
class _Device implements CarTransport {
  _Device({this.transportType = TransportType.ble, this.phones = 2});

  final int phones;

  /// What it answers a removal with, if anything.
  CommandResponse? answer = CommandResponse(success: true);
  final removals = <RemovePairedPhoneCommand>[];
  final _messages = StreamController<DeviceToApp>.broadcast();

  @override
  final TransportType transportType;

  @override
  Stream<DeviceToApp> get messages => _messages.stream;

  @override
  Future<void> send(AppToDevice message) async {
    final command = message.systemCommand;
    final CommandResponse? response;
    if (command.hasListPairedPhones()) {
      response = CommandResponse(
        success: true,
        systemResult: SystemCommandResult(
          pairedPhones: PairedPhones(
            phones: [
              for (var i = 1; i <= phones; i++)
                PairedPhone(deviceId: [i], isRequester: i == phones),
            ],
          ),
        ),
      );
    } else if (command.hasRemovePairedPhone()) {
      removals.add(command.removePairedPhone);
      response = answer;
    } else {
      response = null;
    }
    if (response == null) return;
    scheduleMicrotask(
      () => _messages.add(
        DeviceToApp(
          platformId: virtual_car.kPlatformId,
          commandResponse: response!.deepCopy()..messageId = message.messageId,
        ),
      ),
    );
  }

  @override
  void dispose() => _messages.close();
}

class _Bond implements BluetoothBond {
  bool forgets = true;
  final forgotten = <String>[];

  @override
  Future<bool> forget(String address) async {
    forgotten.add(address);
    return forgets;
  }

  @override
  Future<List<BondedDevice>> bondedDevices() async => const [];
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  late ProviderContainer container;
  late _Bond bond;

  List<String> paired() => [
    for (final v in container.read(pairedVehiclesProvider).vehicles) v.id,
  ];

  /// Opens the confirmation to unpair [id], with [others] paired too.
  Future<void> open(
    WidgetTester tester,
    _Device device, {
    String id = 'EV6',
    List<String> others = const [],
  }) async {
    bond = _Bond();
    addTearDown(device.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          bleSourceDeviceIdProvider.overrideWithValue(const [1]),
          bluetoothBondProvider.overrideWithValue(bond),
          initialPairedVehiclesProvider.overrideWithValue(
            PairedVehicles(
              vehicles: [
                _vehicle('EV6', _address),
                for (final other in others) _vehicle(other, 'AA:$other'),
              ],
              currentId: 'EV6',
            ),
          ),
          carTransportProvider.overrideWithValue(device),
        ],
        child: MaterialApp(
          theme: buildAppTheme(defaultSkin, Brightness.light),
          home: Consumer(
            builder: (context, ref, _) => Scaffold(
              body: TextButton(
                onPressed: () => unpairVehicle(context, ref, id: id, name: id),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    container = ProviderScope.containerOf(tester.element(find.text('Open')));
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  Future<void> confirm(WidgetTester tester, [String action = 'Unpair']) async {
    await tester.tap(find.widgetWithText(FilledButton, action));
    await tester.pump();
  }

  Future<void> end(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 16));
  }

  testWidgets('connected: the device removes this phone, then Android forgets '
      'the device', (tester) async {
    final device = _Device();
    await open(tester, device);
    expect(find.textContaining('this phone from the device'), findsOneWidget);
    await confirm(tester);
    await tester.pumpAndSettle();

    // Empty: the phone that asks, whatever the app thinks its ID is.
    expect(device.removals.single.deviceId, isEmpty);
    expect(bond.forgotten, [_address]);
    expect(paired(), isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
    await end(tester);
  });

  testWidgets('the last phone is told how to pair again', (tester) async {
    await open(tester, _Device(phones: 1));
    await confirm(tester);
    await tester.pumpAndSettle();

    expect(paired(), isEmpty);
    expect(find.text('EV6 is unpaired'), findsOneWidget);
    expect(
      find.textContaining('unplug it and plug it back in'),
      findsOneWidget,
    );
    expect(find.textContaining("Android's Bluetooth settings"), findsNothing);
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await end(tester);
  });

  testWidgets("says to forget the device when Android won't", (tester) async {
    await open(tester, _Device());
    bond.forgets = false;
    await confirm(tester);
    await tester.pumpAndSettle();

    expect(paired(), isEmpty);
    expect(find.textContaining("Android's Bluetooth settings"), findsOneWidget);
    expect(find.textContaining('No phone is paired'), findsNothing);
    await end(tester);
  });

  for (final type in [TransportType.mqtt, TransportType.none]) {
    testWidgets('out of reach (${type.name}): warns that the device keeps the '
        'pairing', (tester) async {
      final device = _Device(transportType: type);
      await open(tester, device);
      expect(
        find.textContaining("The device keeps this phone's pairing"),
        findsOneWidget,
      );
      await confirm(tester);
      await tester.pumpAndSettle();

      expect(device.removals, isEmpty);
      // The device still knows this phone, so its bond stays useful.
      expect(bond.forgotten, isEmpty);
      expect(paired(), isEmpty);
      await end(tester);
    });
  }

  testWidgets("another vehicle than the current one isn't connected", (
    tester,
  ) async {
    final device = _Device();
    await open(tester, device, id: 'Ioniq', others: ['Ioniq']);
    expect(
      find.textContaining("The device keeps this phone's pairing"),
      findsOneWidget,
    );
    await confirm(tester);
    await tester.pumpAndSettle();

    expect(device.removals, isEmpty);
    expect(paired(), ['EV6']);
    await end(tester);
  });

  testWidgets('no answer: asks before unpairing in the app only', (
    tester,
  ) async {
    final device = _Device()..answer = null;
    await open(tester, device);
    await confirm(tester);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('Removing this phone'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    expect(find.textContaining("didn't confirm"), findsOneWidget);
    expect(paired(), ['EV6']);
    await confirm(tester, 'Unpair anyway');
    await tester.pumpAndSettle();
    expect(paired(), isEmpty);
    expect(bond.forgotten, isEmpty);
    await end(tester);
  });

  testWidgets('a refusal can be cancelled, which keeps the vehicle', (
    tester,
  ) async {
    final device = _Device()..answer = CommandResponse(errorMessage: 'flash');
    await open(tester, device);
    await confirm(tester);
    await tester.pumpAndSettle();

    expect(find.textContaining('flash'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(paired(), ['EV6']);
    expect(find.byType(AlertDialog), findsNothing);
    await end(tester);
  });
}
