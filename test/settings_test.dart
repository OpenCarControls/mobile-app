import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/cars/virtual_car/constants.g.dart' as virtual_car;
import 'package:open_car_app/config/button_style_config.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/config/saved_layouts_config.dart';
import 'package:open_car_app/formatting/device_info.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/models/dashboard_layout.dart';
import 'package:open_car_app/models/tile_catalog.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/car_transport_provider.dart';
import 'package:open_car_app/providers/dashboard_layout_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/screens/dashboard/dashboard_screen.dart';
import 'package:open_car_app/screens/paired_phones_screen.dart';
import 'package:open_car_app/screens/settings_screen.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/transport/car_transport.dart';
import 'package:open_car_app/widgets/tiles/tile_editing.dart';
import 'package:open_car_app/widgets/tiles/tile_grid.dart';

const _bonded = PhoneTrustLevel.PHONE_TRUST_LEVEL_BONDED;
const _validated = PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;

/// A device that answers the paired phones list, removals and restarts.
class _FakeTransport implements CarTransport {
  _FakeTransport(this.transportType);

  final _controller = StreamController<DeviceToApp>.broadcast();
  final sent = <AppToDevice>[];
  var phones = <PairedPhone>[
    PairedPhone(deviceId: [1, 2, 0x3F, 0x9A], trust: _validated),
    PairedPhone(
      deviceId: [3, 4, 0x81, 0xC4],
      trust: _bonded,
      isRequester: true,
    ),
  ];

  /// What the device answers a phone removal with, if anything. It drops the
  /// phone from [phones] on a success.
  CommandResponse? removalAnswer = CommandResponse(success: true);

  /// What the device answers a restart with; `null` for firmware that never
  /// answers it.
  CommandResponse? restartAnswer = CommandResponse(success: true);

  void emit(DeviceToApp msg) => _controller.add(msg);

  void reportAccess(PhoneAccessState access, {CanAccessState? canAccess}) =>
      emit(
        DeviceToApp(
          platformId: virtual_car.kPlatformId,
          stateUpdate: StateUpdate(
            systemState: SystemState(
              firmwareVersion: 'v1.4.2',
              hardwareType: 'ESP32-S3',
              uptimeS: 273600,
              lte: LteState(
                connection: LteConnection.LTE_CONNECTION_CONNECTED,
                rssiDbm: -70,
              ),
              wifi: WifiState(
                ssid: 'Home',
                passwordSet: true,
                connection: WifiConnection.WIFI_CONNECTION_CONNECTED,
              ),
              phoneAccess: access,
              canAccess: canAccess,
            ),
          ),
        ),
      );

  void _answer(AppToDevice message, CommandResponse response) =>
      scheduleMicrotask(
        () => emit(
          DeviceToApp(
            platformId: virtual_car.kPlatformId,
            commandResponse: response..messageId = message.messageId,
          ),
        ),
      );

  @override
  final TransportType transportType;

  @override
  Stream<DeviceToApp> get messages => _controller.stream;

  @override
  Future<void> send(AppToDevice message) async {
    sent.add(message);
    if (message.systemCommand.hasListPairedPhones()) {
      _answer(
        message,
        CommandResponse(
          success: true,
          systemResult: SystemCommandResult(
            pairedPhones: PairedPhones(phones: phones),
          ),
        ),
      );
    } else if (message.systemCommand.hasRemovePairedPhone()) {
      if (removalAnswer case final answer?) {
        if (answer.success) {
          final id = message.systemCommand.removePairedPhone.deviceId;
          phones = [
            for (final phone in phones)
              // An empty ID is the phone that asks.
              if (id.isEmpty
                  ? !phone.isRequester
                  : !listEquals(phone.deviceId, id))
                phone,
          ];
        }
        _answer(message, answer.deepCopy());
      }
    } else if (message.systemCommand.hasRestartCommand()) {
      if (restartAnswer case final answer?) _answer(message, answer.deepCopy());
    }
  }

  @override
  void dispose() => _controller.close();
}

const _config = PairedVehicleConfig(
  vehicleId: virtual_car.kPlatformName,
  bleRemoteId: '00:11:22:33:44:55',
  transportPreference: TransportPreference.ble,
);

Future<(_FakeTransport, ProviderContainer)> _pump(
  WidgetTester tester, {
  TransportType type = TransportType.ble,
  Widget home = const SettingsScreen(),
}) async {
  // Tall enough that every row of the list is built.
  tester.view.physicalSize = const Size(400, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final transport = _FakeTransport(type);
  addTearDown(transport.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        bleSourceDeviceIdProvider.overrideWithValue(const [1, 2, 3]),
        initialPairedVehiclesProvider.overrideWithValue(
          PairedVehicles.of(_config),
        ),
        carTransportProvider.overrideWithValue(transport),
      ],
      child: MaterialApp(
        theme: buildAppTheme(defaultSkin, Brightness.light),
        home: home,
      ),
    ),
  );
  await tester.pumpAndSettle();
  final container = ProviderScope.containerOf(
    tester.element(find.byType(home.runtimeType)),
  );
  return (transport, container);
}

/// Ends the providers, which cancels the state liveness timer.
Future<void> _end(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 16));
}

Future<void> _tapAndConfirm(
  WidgetTester tester,
  String row,
  String action,
) async {
  await tester.tap(find.text(row));
  await tester.pumpAndSettle();
  await tester.tap(
    find.descendant(
      of: find.byType(AlertDialog),
      matching: find.widgetWithText(FilledButton, action),
    ),
  );
  await tester.pump();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'Open Car',
      packageName: 'test',
      version: '0.9.0',
      buildNumber: '1',
      buildSignature: '',
    );
  });

  group('tiers', () {
    const bluetoothOnly = [
      'Paired phones',
      'CAR ACCESS',
      'Firmware',
      'Restart device',
    ];

    testWidgets('Bluetooth shows every section and what the device reports', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      transport.reportAccess(PhoneAccessState(trust: _bonded));
      await tester.pumpAndSettle();

      for (final text in bluetoothOnly) {
        expect(find.text(text), findsOneWidget, reason: text);
      }
      expect(find.textContaining('Stand near the vehicle'), findsNothing);
      expect(find.text('Connected over Bluetooth'), findsOneWidget);
      expect(find.text('Unpair vehicle'), findsOneWidget);
      expect(find.text('v1.4.2'), findsOneWidget);
      expect(find.text('ESP32-S3'), findsOneWidget);
      expect(find.text('3 d 4 h'), findsOneWidget);
      expect(find.text('Good'), findsOneWidget);
      expect(find.text('Home · Connected'), findsOneWidget);
      expect(find.text('0.9.0'), findsOneWidget);
      expect(find.text('2 · 1 validated'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('remote replaces the Bluetooth-only sections with a note', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester, type: TransportType.mqtt);
      transport.emit(
        DeviceToApp(
          platformId: virtual_car.kPlatformId,
          stateUpdate: StateUpdate(
            systemState: SystemState(firmwareVersion: 'v1.4.2'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final text in bluetoothOnly) {
        expect(find.text(text), findsNothing, reason: text);
      }
      expect(find.textContaining('Stand near the vehicle'), findsOneWidget);
      expect(find.text('Connected remotely'), findsOneWidget);
      // What both tiers have.
      expect(find.text('Theme'), findsOneWidget);
      expect(find.text('Unpair vehicle'), findsOneWidget);
      expect(find.text('Help'), findsOneWidget);
      expect(transport.sent, isEmpty);
      await _end(tester);
    });

    testWidgets('the LAN keeps the Bluetooth-only sections hidden', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester, type: TransportType.lan);
      transport.emit(
        DeviceToApp(
          platformId: virtual_car.kPlatformId,
          stateUpdate: StateUpdate(
            systemState: SystemState(firmwareVersion: 'v1.4.2'),
          ),
        ),
      );
      await tester.pumpAndSettle();

      for (final text in bluetoothOnly) {
        expect(find.text(text), findsNothing, reason: text);
      }
      expect(find.textContaining('Stand near the vehicle'), findsOneWidget);
      expect(find.text('Connected remotely'), findsOneWidget);
      await _end(tester);
    });
  });

  group('Wi-Fi address', () {
    testWidgets('is saved when valid, and cleared when empty', (tester) async {
      final (_, container) = await _pump(tester);
      expect(find.text('Automatic'), findsOneWidget);

      Future<void> enter(String text) async {
        await tester.enterText(find.byType(TextField), text);
        await tester.tap(find.widgetWithText(FilledButton, 'Save'));
        await tester.pumpAndSettle();
      }

      await tester.tap(find.text('Wi-Fi address'));
      await tester.pumpAndSettle();
      await enter('car:x');
      expect(find.text('Enter an address like 192.168.1.20'), findsOneWidget);
      await enter(' 192.168.1.20 ');
      expect(
        container.read(pairedVehicleProvider)?.manualLanAddress,
        '192.168.1.20',
      );
      expect(find.text('192.168.1.20'), findsOneWidget);

      await tester.tap(find.text('Wi-Fi address'));
      await tester.pumpAndSettle();
      await enter('');
      expect(container.read(pairedVehicleProvider)?.manualLanAddress, isNull);
      expect(find.text('Automatic'), findsOneWidget);
      await _end(tester);
    });
  });

  group('dashboard section', () {
    testWidgets('saves the button style', (tester) async {
      await _pump(tester);
      await tester.tap(find.text('Icon only'));
      await tester.pumpAndSettle();
      expect(await loadButtonStyle(), DashboardButtonStyle.iconOnly);
      await _end(tester);
    });

    testWidgets('the button style reaches the command tiles', (tester) async {
      final (transport, _) = await _pump(tester, home: const DashboardScreen());
      transport.reportAccess(PhoneAccessState(trust: _validated));
      await tester.pumpAndSettle();
      expect(find.text('Custom 1'), findsOneWidget);
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Icon only'));
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('Custom 1'), findsNothing);
      await _end(tester);
    });

    testWidgets('reset puts every grid back to its default', (tester) async {
      final (_, container) = await _pump(tester);
      final layouts = container.read(savedLayoutsProvider.notifier);
      const custom = <TileLayoutEntry>[(tileId: 'x', span: TileSpan(1, 1))];
      layouts
        ..save(DashboardGrid.remote, custom)
        ..save(DashboardGrid.bluetooth, custom);

      await tester.tap(find.text('Reset dashboard layout'));
      await tester.pumpAndSettle();
      expect(container.read(savedLayoutsProvider), hasLength(2));
      await tester.tap(find.widgetWithText(FilledButton, 'Reset'));
      await tester.pumpAndSettle();

      expect(container.read(savedLayoutsProvider), isEmpty);
      expect(await loadSavedLayouts(), isEmpty);
      await _end(tester);
    });

    testWidgets("edit says why it's off for a phone that isn't validated", (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      transport.reportAccess(PhoneAccessState(trust: _bonded));
      await tester.pumpAndSettle();
      expect(
        find.text('Validate this phone to edit the tiles'),
        findsOneWidget,
      );
      expect(find.text('Connected over Bluetooth'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('edit goes back to the dashboard in edit mode', (tester) async {
      final (transport, _) = await _pump(tester, home: const DashboardScreen());
      transport.reportAccess(PhoneAccessState(trust: _validated));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Settings'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Edit dashboard'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsNothing);
      expect(find.byType(EditActionsTile), findsOneWidget);
      await _end(tester);
    });

    testWidgets("edit says why it's off on the locked remote grid", (
      tester,
    ) async {
      await _pump(tester, type: TransportType.mqtt);
      expect(
        find.text('Connect over Bluetooth to edit the tiles'),
        findsOneWidget,
      );
      await tester.tap(find.text('Edit dashboard'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
      await _end(tester);
    });
  });

  group('restart', () {
    testWidgets('asks, then says the device is restarting once it answers', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      await _tapAndConfirm(tester, 'Restart device', 'Restart');
      await tester.pump();
      expect(
        transport.sent.where((m) => m.systemCommand.hasRestartCommand()),
        hasLength(1),
      );
      expect(
        find.text('The device is restarting. It reconnects in a few seconds.'),
        findsOneWidget,
      );
      await _end(tester);
    });

    testWidgets('sends nothing when the confirmation is cancelled', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      await tester.tap(find.text('Restart device'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(
        transport.sent.where((m) => m.systemCommand.hasRestartCommand()),
        isEmpty,
      );
      await _end(tester);
    });

    testWidgets('a phone that is not validated is told why', (tester) async {
      final (transport, _) = await _pump(tester);
      transport.restartAnswer = CommandResponse(
        success: false,
        statusCode:
            CommandStatusCode.COMMAND_STATUS_CODE_REJECTED_NOT_VALIDATED,
        errorMessage:
            'command rejected: only a phone validated in this car can '
            'restart the device',
      );
      await _tapAndConfirm(tester, 'Restart device', 'Restart');
      await tester.pump();
      expect(
        find.text('Only a phone validated in this car can restart the device.'),
        findsOneWidget,
      );
      await _end(tester);
    });

    testWidgets('firmware that never answers is reported as too old', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      transport.restartAnswer = null;
      await _tapAndConfirm(tester, 'Restart device', 'Restart');
      await tester.pump(const Duration(seconds: 15));
      await tester.pump();
      expect(
        find.text(
          "The device didn't answer. Its firmware may be too old to restart "
          'from the app.',
        ),
        findsOneWidget,
      );
      await _end(tester);
    });
  });

  group('car access', () {
    final notApproved = CanAccessState(
      carIdentityConfirmed: true,
      approval: CanReadWriteApproval.CAN_READ_WRITE_APPROVAL_NOT_APPROVED,
    );

    testWidgets('a bonded phone can approve before any phone is validated', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      transport.reportAccess(
        PhoneAccessState(trust: _bonded, carHasValidatedPhone: false),
        canAccess: notApproved,
      );
      await tester.pumpAndSettle();
      final row = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Approve control of this car'),
      );
      expect(row.enabled, isTrue);
      expect(find.text('Not validated'), findsOneWidget);
      await _end(tester);
    });

    testWidgets('a bonded phone is told why once a phone is validated', (
      tester,
    ) async {
      final (transport, _) = await _pump(tester);
      transport.reportAccess(
        PhoneAccessState(trust: _bonded, carHasValidatedPhone: true),
        canAccess: notApproved,
      );
      await tester.pumpAndSettle();
      final row = tester.widget<ListTile>(
        find.widgetWithText(ListTile, 'Approve control of this car'),
      );
      expect(row.enabled, isFalse);
      expect(find.textContaining('Only a validated phone'), findsOneWidget);
      await _end(tester);
    });
  });

  group('paired phones', () {
    Finder removeButton() => find.widgetWithText(OutlinedButton, 'Remove');

    testWidgets('marks this phone and each trust', (tester) async {
      await _pump(tester, home: const PairedPhonesScreen());
      expect(find.text('This phone'), findsOneWidget);
      expect(find.text('Another phone'), findsOneWidget);
      expect(find.text('ID …3F9A'), findsOneWidget);
      expect(find.text('ID …81C4'), findsOneWidget);
      expect(find.text('Validated'), findsOneWidget);
      expect(find.text('Not validated'), findsOneWidget);
      // Only the other phone can be removed.
      expect(removeButton(), findsOneWidget);
      await _end(tester);
    });

    testWidgets("a phone that isn't validated can't remove another one", (
      tester,
    ) async {
      final (transport, _) = await _pump(
        tester,
        home: const PairedPhonesScreen(),
      );
      // Whether or not the other one is validated.
      for (final trust in [_validated, _bonded]) {
        transport.phones.first.trust = trust;
        transport.reportAccess(
          PhoneAccessState(
            trust: _bonded,
            carHasValidatedPhone: trust == _validated,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.widget<OutlinedButton>(removeButton()).onPressed, isNull);
        expect(
          find.text('Only a validated phone can remove another phone.'),
          findsOneWidget,
        );
      }
      await _end(tester);
    });

    Future<_FakeTransport> remove(
      WidgetTester tester, {
      CommandResponse? refusal,
    }) async {
      final (transport, container) = await _pump(
        tester,
        home: const PairedPhonesScreen(),
      );
      transport.phones.last.trust = _validated;
      container.invalidate(pairedPhonesProvider);
      await tester.pumpAndSettle();
      transport.removalAnswer = refusal ?? transport.removalAnswer;
      await tester.tap(removeButton());
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Remove'));
      await tester.pumpAndSettle();
      return transport;
    }

    testWidgets('removes the phone and updates the list', (tester) async {
      final transport = await remove(tester);
      final sent = transport.sent.singleWhere(
        (m) => m.systemCommand.hasRemovePairedPhone(),
      );
      expect(sent.systemCommand.removePairedPhone.deviceId, [1, 2, 0x3F, 0x9A]);
      expect(find.text('Another phone'), findsNothing);
      await _end(tester);
    });

    testWidgets('says when the device only does it in pairing mode', (
      tester,
    ) async {
      await remove(
        tester,
        refusal: CommandResponse(
          statusCode:
              CommandStatusCode.COMMAND_STATUS_CODE_REJECTED_UNAVAILABLE,
          errorMessage: 'window closed',
        ),
      );
      expect(
        find.textContaining('while it is in pairing mode'),
        findsOneWidget,
      );
      expect(find.text('Another phone'), findsOneWidget);
      await _end(tester);
    });

    testWidgets("shows the device's refusal", (tester) async {
      await remove(tester, refusal: CommandResponse(errorMessage: 'Refused'));
      expect(find.text('Refused'), findsOneWidget);
      await _end(tester);
    });
  });

  test('switches use the accent when on and stay visible when off', () {
    final theme = buildAppTheme(defaultSkin, Brightness.dark);
    final tokens = theme.extension<AppTokens>()!;
    final switches = theme.switchTheme;
    const on = {WidgetState.selected};
    expect(switches.trackColor!.resolve(on), tokens.accentContainer);
    expect(switches.thumbColor!.resolve(on), tokens.onAccentContainer);
    expect(switches.thumbColor!.resolve({}), tokens.textSecondary);
    expect(switches.trackOutlineColor!.resolve({}), tokens.textSecondary);
    // Disabled keeps Material's colours.
    expect(switches.thumbColor!.resolve({WidgetState.disabled}), isNull);
    expect(switches.trackColor!.resolve({...on, WidgetState.disabled}), isNull);
  });

  group('formatting', () {
    test('running time', () {
      expect(formatRunningTime(0), isNull);
      expect(formatRunningTime(30), 'Under a minute');
      expect(formatRunningTime(720), '12 min');
      expect(formatRunningTime(14700), '4 h 5 min');
      expect(formatRunningTime(273600), '3 d 4 h');
    });

    test('mobile signal', () {
      expect(formatMobileSignal(0), isNull);
      expect(formatMobileSignal(-60), 'Excellent');
      expect(formatMobileSignal(-70), 'Good');
      expect(formatMobileSignal(-80), 'Fair');
      expect(formatMobileSignal(-100), 'Poor');
    });
  });
}
