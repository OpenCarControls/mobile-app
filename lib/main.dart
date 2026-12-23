import 'dart:async';
import 'dart:developer' as dev;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:open_car_app/background/state_check.dart';
import 'package:open_car_app/cars/egmp/licenses.dart';
import 'package:open_car_app/config/button_style_config.dart';
import 'package:open_car_app/config/connection_activity_config.dart';
import 'package:open_car_app/config/developer_options_config.dart';
import 'package:open_car_app/config/device_identity.dart';
import 'package:open_car_app/config/notification_settings.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/config/vehicle_state_cache_config.dart';
import 'package:open_car_app/config/saved_layouts_config.dart';
import 'package:open_car_app/config/theme_mode_config.dart';
import 'package:open_car_app/config/unsupported_commands_config.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/can_bus_health_provider.dart';
import 'package:open_car_app/providers/command_availability_provider.dart';
import 'package:open_car_app/providers/connection_activity_provider.dart';
import 'package:open_car_app/providers/dashboard_layout_provider.dart';
import 'package:open_car_app/providers/device_firmware_provider.dart';
import 'package:open_car_app/providers/device_network_provider.dart';
import 'package:open_car_app/providers/mqtt_broker_device_provider.dart';
import 'package:open_car_app/providers/notification_settings_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/providers/sealed_state_provider.dart';
import 'package:open_car_app/providers/vehicle_summary_provider.dart';
import 'package:open_car_app/providers/secure_channel_provider.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/theme_provider.dart';
import 'package:open_car_app/screens/dashboard/dashboard_screen.dart';
import 'package:open_car_app/screens/pairing_wizard_screen.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/licenses.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerEgmpLicenses();
  registerThemeLicenses();

  final (deviceId, isNew) = await getOrCreateDeviceId();
  dev.log(
    isNew ? 'Device ID created' : 'Device ID loaded',
    name: 'AppBootstrap',
  );

  final pairedVehicles = await PairedVehicles.load();
  dev.log(
    pairedVehicles.vehicles.isNotEmpty
        ? 'Paired vehicles loaded: ${pairedVehicles.vehicles.length}'
        : 'No paired vehicle — wizard will be shown',
    name: 'AppBootstrap',
  );

  final themeMode = await loadThemeMode();
  final buttonStyle = await loadButtonStyle();
  final developerOptions = await loadDeveloperOptions();
  final savedLayouts = await loadSavedLayouts();
  final unsupportedCommands = await loadUnsupportedCommands();
  final connectionActivity = await loadConnectionActivity();
  final vehicleSummaries = await loadVehicleSummaries();
  final notifyingVehicles = await loadNotifyingVehicles();
  // Keeps the background check of the last-known state in step with the
  // setting (a reinstall or restored data drops WorkManager's schedule).
  unawaited(scheduleStateCheck(any: notifyingVehicles.isNotEmpty));

  runApp(
    ProviderScope(
      overrides: [
        bleSourceDeviceIdProvider.overrideWithValue(deviceId),
        initialPairedVehiclesProvider.overrideWithValue(pairedVehicles),
        initialVehicleSummariesProvider.overrideWithValue(vehicleSummaries),
        initialThemeModeProvider.overrideWithValue(themeMode),
        initialButtonStyleProvider.overrideWithValue(buttonStyle),
        initialDeveloperOptionsProvider.overrideWithValue(developerOptions),
        initialSavedLayoutsProvider.overrideWithValue(savedLayouts),
        initialUnsupportedCommandsProvider.overrideWithValue(
          unsupportedCommands,
        ),
        initialConnectionActivityProvider.overrideWithValue(connectionActivity),
        initialNotifyingVehiclesProvider.overrideWithValue(notifyingVehicles),
      ],
      child: const OpenCarApp(),
    ),
  );
}

class OpenCarApp extends ConsumerWidget {
  const OpenCarApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final skin = ref.watch(currentSkinProvider);
    return MaterialApp(
      title: 'Open Car',
      themeMode: ref.watch(themeModeProvider),
      theme: buildAppTheme(skin, Brightness.light),
      darkTheme: buildAppTheme(skin, Brightness.dark),
      home: const AppEntryRouter(),
    );
  }
}

/// Routes to [PairingWizardScreen] when no vehicle is paired or the wizard
/// still has set-up steps to show, and otherwise to the [DashboardScreen].
/// Reacts to [pairedVehicleProvider] so unpairing from the dashboard
/// automatically returns to the wizard.
class AppEntryRouter extends ConsumerWidget {
  const AppEntryRouter({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.listen(connectionActivityRecorderProvider, (_, _) {});
    // Listen from the start of each connection, so the bus health sent when
    // the app subscribes is already there when the settings first show it.
    ref.listen(canBusHealthProvider, (_, _) {});
    // Enrolls this phone's client key once it is validated in the car, and
    // pins the device identity (see the provider).
    ref.listen(clientKeyEnrollmentProvider, (_, _) {});
    // Sends broker settings saved while away from the car once it is back in
    // Bluetooth reach, and keeps the device's broker status from the start.
    ref.listen(mqttBrokerDeviceSyncProvider, (_, _) {});
    ref.listen(deviceMqttBrokerStateProvider, (_, _) {});
    // Keeps the device's Wi-Fi and LTE status from the start of a connection.
    ref.listen(deviceNetworkProvider, (_, _) {});
    // Follows a device that was moved to another car (a firmware update for
    // another platform).
    ref.listen(devicePlatformSyncProvider, (_, _) {});
    // Keeps the state key current and shows the broker's retained state while
    // the car is offline.
    ref.listen(sealedStateProvider, (_, _) {});
    final vehicle = ref.watch(selectedVehicleProvider);
    final setupPending = ref.watch(wizardSetupPendingProvider);
    if (vehicle == null || setupPending) return const PairingWizardScreen();
    return const DashboardScreen();
  }
}
