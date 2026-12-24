import 'dart:async';
import 'dart:developer' as dev;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_reactive_ble/flutter_reactive_ble.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:open_car_app/platform/bluetooth_bond.dart';
import 'package:open_car_app/providers/ble_connection_provider.dart';
import 'package:open_car_app/providers/ble_pairing_connect.dart';
import 'package:open_car_app/providers/can_access_provider.dart';
import 'package:open_car_app/providers/device_network_provider.dart';
import 'package:open_car_app/providers/mqtt_relay_provider.dart';
import 'package:open_car_app/providers/notification_settings_provider.dart';
import 'package:open_car_app/providers/phone_access_provider.dart';
import 'package:open_car_app/providers/ble_provider.dart';
import 'package:open_car_app/cars/virtual_car/constants.g.dart';
import 'package:open_car_app/config/debug_server_config.g.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/ble_source_device_id_provider.dart';
import 'package:open_car_app/providers/paired_vehicle_provider.dart';
import 'package:open_car_app/screens/help_screen.dart';
import 'package:open_car_app/screens/mqtt_broker_screen.dart';
import 'package:open_car_app/screens/phone_validation_screen.dart';
import 'package:open_car_app/screens/theme_gallery_screen.dart';
import 'package:open_car_app/screens/wifi_screen.dart';
import 'package:open_car_app/theme/app_text_styles.dart';
import 'package:open_car_app/theme/app_theme.dart';
import 'package:open_car_app/theme/app_tokens.dart';
import 'package:open_car_app/theme/vehicle_skin.dart';
import 'package:open_car_app/transport/ble_fragmentation.dart';
import 'package:open_car_app/transport/http_transport.dart';
import 'package:open_car_app/generated/opencar/core/v1/core.pb.dart';
import 'package:open_car_app/generated/opencar/core/v1/system.pb.dart';
import 'package:open_car_app/widgets/can_read_write_approval_dialog.dart';
import 'package:open_car_app/widgets/notifications_offer.dart';
import 'package:open_car_app/widgets/wizard_frame.dart';
import 'package:permission_handler/permission_handler.dart';

// ── Wizard step state machine ─────────────────────────────────────────────────

enum _Step {
  /// Prompt shown before scan starts — user should hold the pairing button.
  prompt,

  /// Actively scanning for the device's BLE advertisement.
  scanning,

  /// Device found; waiting for the user to tap "Pair".
  found,

  /// Bond or HTTP pair in progress.
  pairing,

  /// Paired; waiting for the device to report what still needs setting up.
  connecting,

  /// Development firmware only: unlock the developer write lock, so the
  /// device may send on the bus (phone validation included). Can be skipped.
  devUnlock,

  /// The CAN read-write approval. Can be skipped.
  approval,

  /// Validate this phone in the car. Can be skipped, and then so are the
  /// steps that need it (Wi-Fi, remote access).
  validation,

  /// Connect the device to Wi-Fi. Can be skipped.
  wifi,

  /// A broker for access from anywhere, or the home network only.
  remoteAccess,

  /// Offer notifications, once the vehicle has a broker (Android).
  notifications,

  /// Fatal error; user can retry.
  error,
}

// ── Screen ────────────────────────────────────────────────────────────────────

class PairingWizardScreen extends ConsumerStatefulWidget {
  const PairingWizardScreen({
    super.key,
    this.addVehicle = false,
    this.pairAgain,
  });

  /// Pushed over the app to add another vehicle: it has a close button and
  /// its own heading, and pops when done. The first run has neither, because
  /// there is nothing to go back to.
  final bool addVehicle;

  /// Pushed over the app to pair with this vehicle's device again, because it
  /// lost this phone's bond. Only that device is looked for, and the vehicle
  /// keeps its entry and settings. Open it with [openPairAgain].
  final PairedVehicleConfig? pairAgain;

  /// The wizard pushed over the app to add another vehicle.
  static Route<void> addVehicleRoute() => MaterialPageRoute<void>(
    builder: (_) => const PairingWizardScreen(addVehicle: true),
  );

  /// Pairs with the current vehicle's device again. The app's own connection
  /// to it is paused meanwhile, so that its retries don't get in the way.
  static Future<void> openPairAgain(BuildContext context, WidgetRef ref) async {
    final vehicle = ref.read(pairedVehicleProvider);
    if (vehicle == null) return;
    final navigator = Navigator.of(context);
    final paused = ref.read(blePausedProvider.notifier)..pause();
    await navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => PairingWizardScreen(pairAgain: vehicle),
      ),
    );
    paused.resume();
  }

  @override
  ConsumerState<PairingWizardScreen> createState() =>
      _PairingWizardScreenState();
}

class _PairingWizardScreenState extends ConsumerState<PairingWizardScreen> {
  _Step _step = _Step.prompt;
  String? _foundDeviceId;
  String? _foundDeviceName;
  String _errorMessage = '';
  String _errorTitle = _pairingFailedTitle;
  WizardStage _errorStage = WizardStage.pair;
  bool _staleBondWarning = false;

  /// The OpenCar devices Android is bonded with that the app has no vehicle
  /// for. Outside pairing mode a scan can't find them, but they accept this
  /// phone if they still have their side of the bond.
  List<BondedDevice> _bondedDevices = const [];

  /// The device on the found step comes from [_bondedDevices], not the scan.
  bool _foundByBond = false;

  static const _pairingFailedTitle = 'Pairing failed';

  /// How long to try a device Android is bonded with. It needs no pairing
  /// prompt, so this only has to cover a few connection attempts.
  static const _bondedConnectSeconds = 30;

  /// What a device's name starts with, unless its firmware was built with
  /// another one.
  static const _deviceNamePrefix = 'OpenCar';

  /// How long to wait for the device to report its CAN access after pairing.
  /// It repeats that state every few seconds, once the connection is up.
  static const _setupWaitSeconds = 20;

  // Set-up steps
  bool _paired = false;
  bool _finished = false;
  bool _acknowledged = false;

  /// A step's command or screen is in progress.
  bool _working = false;

  /// What went wrong on the current step, from the device.
  String? _stepError;
  Timer? _setupTimer;

  /// The set-up steps shown and left (done or skipped): they don't come back.
  final _left = <_Step>{};

  /// The wait for the car to be identified is over (or never needed).
  bool _carWaitOver = false;

  // Scan countdown
  int _remainingSeconds = kBleScanTimeoutSeconds;
  Timer? _scanTimeoutTimer;
  Timer? _countdownTimer;
  StreamSubscription<DiscoveredDevice>? _scanSubscription;

  // HTTP mode (debug only)
  bool _httpMode = false;
  final _hostController = TextEditingController();
  final _portController = TextEditingController(text: '4242');
  bool _httpTesting = false;
  bool _httpPairingWindowOpen = false;
  String _httpTestResult = '';

  @override
  void dispose() {
    _stopScan();
    _setupTimer?.cancel();
    _hostController.dispose();
    _portController.dispose();
    super.dispose();
  }

  // ── Scan lifecycle ──────────────────────────────────────────────────────────

  Future<void> _startScan() async {
    final granted = await [
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
    ].request().then((s) => s.values.every((v) => v.isGranted));

    if (!granted) {
      _setError(
        'Bluetooth permission denied. Grant it in app settings.',
        stage: WizardStage.find,
      );
      return;
    }

    if (!mounted) return;

    // Only one vehicle platform for now — use its service UUID.
    final vehicle = ref.read(availableVehiclesProvider).first;

    setState(() {
      _step = _Step.scanning;
      _remainingSeconds = kBleScanTimeoutSeconds;
    });
    unawaited(_loadBondedDevices(vehicle.bleServiceUuid));

    final ble = ref.read(bleProvider);
    _scanSubscription = ble
        .scanForDevices(
          withServices: [Uuid.parse(vehicle.bleServiceUuid)],
          scanMode: ScanMode.lowLatency,
        )
        .listen((device) {
          if (_step != _Step.scanning) return;
          final wanted = widget.pairAgain?.bleRemoteId;
          if (wanted != null && device.id != wanted) return;
          dev.log('Wizard found device: ${device.id}', name: 'PairingWizard');
          _stopScan();
          if (mounted) {
            setState(() {
              _foundDeviceId = device.id;
              _foundDeviceName = device.name;
              _step = _Step.found;
            });
          }
        });

    _scanTimeoutTimer = Timer(Duration(seconds: kBleScanTimeoutSeconds), () {
      if (_step == _Step.scanning) {
        _stopScan();
        // A device that already has a paired phone hides from phones it
        // doesn't know (reinstalled app, new phone): point to the recovery.
        _setError(
          _bondedDevices.isEmpty
              ? 'No device found. Make sure the device is in pairing mode and '
                    'try again. If this phone or app was paired with it '
                    'before, the device may no longer recognise it: see Help '
                    'to reset its paired phones.'
              // The list under it is the first thing to try.
              : 'No device in pairing mode found.',
          title: 'No vehicle found',
          stage: WizardStage.find,
        );
      }
    });

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _step != _Step.scanning) return;
      setState(() => _remainingSeconds--);
    });
  }

  /// Looks for OpenCar devices among those Android is bonded with, by the
  /// service Android remembers or by name. Pairing checks the service anyway.
  ///
  /// Not to pair again: that is offered when the vehicle's device refuses the
  /// bond Android has.
  Future<void> _loadBondedDevices(String serviceUuid) async {
    if (widget.pairAgain != null) return;
    final bonded = await ref.read(bluetoothBondProvider).bondedDevices();
    if (!mounted || _step != _Step.scanning) return;
    final paired = {
      for (final vehicle in ref.read(pairedVehiclesProvider).vehicles)
        vehicle.bleRemoteId,
    };
    setState(() {
      _bondedDevices = [
        for (final device in bonded)
          if (!paired.contains(device.address) &&
              (device.serviceUuids.contains(serviceUuid.toLowerCase()) ||
                  device.name.startsWith(_deviceNamePrefix)))
            device,
      ];
    });
  }

  void _chooseBonded(BondedDevice device) {
    _stopScan();
    setState(() {
      _foundDeviceId = device.address;
      _foundDeviceName = device.name;
      _foundByBond = true;
      _step = _Step.found;
    });
  }

  void _stopScan() {
    _scanSubscription?.cancel();
    _scanSubscription = null;
    _scanTimeoutTimer?.cancel();
    _scanTimeoutTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    // flutter_reactive_ble stops scanning automatically when the subscription
    // is cancelled — no explicit stopScan() call needed.
  }

  // ── BLE pairing ─────────────────────────────────────────────────────────────

  /// Pairs with the device found. If it is the current vehicle's (added again
  /// after it lost the bond), the app's own connection to it is paused.
  Future<void> _pairFound() async {
    final paused = ref.read(blePausedProvider.notifier);
    if (ref.read(pairedVehicleProvider)?.bleRemoteId == _foundDeviceId) {
      paused.pause();
    }
    await _pairBle();
    // To pair again, it stays paused until paired or closed.
    if (widget.pairAgain == null) paused.resume();
  }

  Future<void> _pairBle() async {
    final deviceId = _foundDeviceId!;
    setState(() => _step = _Step.pairing);

    final ble = ref.read(bleProvider);
    // Also for a device the scan found: Android can report one it is bonded
    // with, under its cached name, outside pairing mode too. Read now, as the
    // user may have forgotten the device since the scan.
    final bonded = await ref.read(bluetoothBondProvider).bondedDevices();
    if (!mounted) return;
    final androidBonded = bonded.any((device) => device.address == deviceId);
    final window = Duration(
      seconds: androidBonded ? _bondedConnectSeconds : kBlePairingWindowSeconds,
    );
    StreamSubscription<ConnectionStateUpdate>? connSub;
    var bondConfirmed = false;

    try {
      dev.log('Wizard: connecting to $deviceId', name: 'PairingWizard');

      final connectedCompleter = Completer<void>();
      // Fires if the connection drops *after* we connected — stale-bond
      // scenario where the firmware closes the link because the phone is no
      // longer in its bond table.
      final disconnectCompleter = Completer<void>();
      // It can fire before anything waits for it (MTU, service discovery).
      disconnectCompleter.future.ignore();

      connSub = connectForPairing(ble, id: deviceId, window: window).listen(
        (update) {
          switch (update.connectionState) {
            case DeviceConnectionState.connected:
              if (!connectedCompleter.isCompleted) {
                connectedCompleter.complete();
              }
            case DeviceConnectionState.disconnected:
              if (connectedCompleter.isCompleted &&
                  !disconnectCompleter.isCompleted) {
                // Dropped after connecting — stale-bond scenario.
                disconnectCompleter.completeError(
                  Exception('Connection dropped before pairing'),
                );
              }
            // Not yet connected: connectForPairing swallows these and
            // retries the attempt itself.
            default:
              break;
          }
        },
        onError: (Object e) {
          if (!connectedCompleter.isCompleted) {
            connectedCompleter.completeError(e);
          } else if (!disconnectCompleter.isCompleted) {
            disconnectCompleter.completeError(e);
          }
        },
      );

      // connectForPairing restarts attempts that end or go quiet (Android has
      // been seen abandoning one: client registered, then closed at once, with
      // no further update); this timeout is the backstop for the whole window.
      await connectedCompleter.future.timeout(window);
      await ble.requestMtu(deviceId: deviceId, mtu: kBleAttMtu);
      await ble.discoverAllServices(deviceId);

      final vehicle = ref.read(availableVehiclesProvider).first;

      // Write a single probe byte to the app→device characteristic to trigger
      // Android bonding. Subscribing to the device→app characteristic does NOT
      // require bonding on this firmware — only writes do. The OS intercepts
      // the ATT_ERROR_INSUFFICIENT_AUTH response, shows the pairing dialog,
      // establishes the bond, and lets us retry. We loop until the write
      // succeeds (bond confirmed) or the connection drops (stale-bond: firmware
      // closed the link because it still had an old bond record).
      final rxChar = QualifiedCharacteristic(
        deviceId: deviceId,
        serviceId: Uuid.parse(vehicle.bleServiceUuid),
        characteristicId: Uuid.parse(vehicle.bleAppToDeviceCharacteristicUuid),
      );

      dev.log(
        'Wizard: writing probe to trigger bonding',
        name: 'PairingWizard',
      );
      final deadline = DateTime.now().add(window);
      while (DateTime.now().isBefore(deadline) && !bondConfirmed) {
        if (disconnectCompleter.isCompleted) break;
        try {
          // Race the write against the disconnect signal so we don't wait for
          // the GATT callback if the firmware drops the link (e.g. stale-bond
          // key mismatch after the Android pairing dialog is confirmed).
          // disconnectCompleter.future throws immediately once completed.
          await Future.any([
            ble.writeCharacteristicWithResponse(rxChar, value: []),
            disconnectCompleter.future,
          ]);
          bondConfirmed = true;
        } on Exception {
          if (disconnectCompleter.isCompleted) break;
          // Auth failure / transient error — bonding in progress. Back off.
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }

      // Rethrow any stale-bond disconnect that arrived during the retry loop.
      if (disconnectCompleter.isCompleted) {
        await disconnectCompleter.future;
      }

      if (!bondConfirmed) {
        throw TimeoutException(
          'Bonding did not complete within the pairing window',
          window,
        );
      }

      dev.log(
        'Wizard: bond confirmed — waiting for platform ID',
        name: 'PairingWizard',
      );

      final txChar = QualifiedCharacteristic(
        deviceId: deviceId,
        serviceId: Uuid.parse(vehicle.bleServiceUuid),
        characteristicId: Uuid.parse(vehicle.bleDeviceToAppCharacteristicUuid),
      );

      // Notifications are chunks, like on the dashboard's transport.
      final reassembler = BleReassembler(
        onDrop: (reason) =>
            dev.log('Dropped BLE chunk: ${reason.name}', name: 'PairingWizard'),
      );
      final firstMsgBytes = await ble
          .subscribeToCharacteristic(txChar)
          .map(reassembler.push)
          .firstWhere((message) => message != null)
          // A state update sent before the subscription is lost, so this can
          // take a full publish interval (5 s on the virtual car).
          .timeout(const Duration(seconds: 15));
      final msg = DeviceToApp.fromBuffer(firstMsgBytes!);

      final allVehicles = ref.read(availableVehiclesProvider);
      final actualVehicle = allVehicles.firstWhere(
        (v) => v.platformId == msg.platformId,
        orElse: () => throw Exception(
          'Unsupported vehicle platform ID: ${msg.platformId}',
        ),
      );

      dev.log(
        'Wizard: platform ID validated as ${actualVehicle.platformName} — saving config',
        name: 'PairingWizard',
      );
      await connSub.cancel();
      connSub = null;

      await _savePairing(
        PairedVehicleConfig(
          id: newPairedVehicleId(),
          vehicleId: actualVehicle.platformName,
          bleRemoteId: deviceId,
          transportPreference: TransportPreference.ble,
        ),
      );
    } on TimeoutException {
      await connSub?.cancel();
      if (androidBonded && !bondConfirmed) return _setBondRefused();
      _setError(
        'Make sure the pairing window is still open on the device and try '
        'again.',
        title: 'Pairing timed out',
      );
    } on Exception catch (e) {
      await connSub?.cancel();
      if (androidBonded && !bondConfirmed) {
        dev.log('Bonded device failed: $e', name: 'PairingWizard');
        return _setBondRefused();
      }
      // If the connection dropped after connecting, treat it as a stale-bond
      // scenario (firmware cleared its entry; next attempt will succeed).
      if (e.toString().contains('Connection dropped before pairing')) {
        dev.log(
          'Stale bond detected — firmware cleared its entry, retry needed',
          name: 'PairingWizard',
        );
        if (mounted) {
          setState(() {
            _step = _Step.found;
            _staleBondWarning = true;
          });
        }
        return;
      }
      dev.log('Pairing failed: $e', name: 'PairingWizard');
      _setError('Pairing failed: $e');
    }
  }

  // ── HTTP pairing (debug only) ───────────────────────────────────────────────

  Future<void> _testHttpConnection() async {
    setState(() {
      _httpTesting = true;
      _httpTestResult = '';
    });
    final host = _hostController.text.trim();
    final port = int.tryParse(_portController.text.trim()) ?? 0;
    if (host.isEmpty || port == 0) {
      setState(() {
        _httpTesting = false;
        _httpTestResult = 'Enter a valid host and port.';
      });
      return;
    }
    try {
      await HttpCarTransport.testConnection(host, port);
      setState(() {
        _httpTesting = false;
        _httpTestResult = 'Connected ✓';
      });
    } on Exception catch (e) {
      setState(() {
        _httpTesting = false;
        _httpTestResult = 'Failed: $e';
      });
    }
  }

  Future<void> _openHttpPairingWindow() async {
    final host = _hostController.text.trim();
    final port = int.tryParse(_portController.text.trim()) ?? 0;
    final t = HttpCarTransport(
      host: host,
      port: port,
      pollingIntervalMs: kDebugServerPollingIntervalMs,
    );
    try {
      await t.openPairingWindow();
      if (mounted) setState(() => _httpPairingWindowOpen = true);
    } on Exception catch (e) {
      _setError('Could not open pairing window: $e', stage: WizardStage.find);
    } finally {
      t.dispose();
    }
  }

  Future<void> _pairHttp() async {
    setState(() => _step = _Step.pairing);
    final host = _hostController.text.trim();
    final port = int.tryParse(_portController.text.trim()) ?? 0;
    final t = HttpCarTransport(
      host: host,
      port: port,
      pollingIntervalMs: kDebugServerPollingIntervalMs,
    );
    try {
      await t.registerAsPairedPhone(ref.read(bleSourceDeviceIdProvider));

      // Messages without a platform ID (e.g. a bare command response) can't
      // identify the vehicle; wait for one that does.
      final msg = await t.messages
          .firstWhere((m) => m.platformId != 0)
          .timeout(const Duration(seconds: 5));
      final allVehicles = ref.read(availableVehiclesProvider);
      final actualVehicle = allVehicles.firstWhere(
        (v) => v.platformId == msg.platformId,
        orElse: () => throw Exception(
          'Unsupported vehicle platform ID: ${msg.platformId}',
        ),
      );

      await _savePairing(
        PairedVehicleConfig(
          id: newPairedVehicleId(),
          vehicleId: actualVehicle.platformName,
          bleRemoteId: '',
          transportPreference: TransportPreference.http,
          httpHost: host,
          httpPort: port,
        ),
      );
    } catch (e) {
      _setError('HTTP pairing failed: $e');
    } finally {
      t.dispose();
    }
  }

  // ── Helpers ─────────────────────────────────────────────────────────────────

  void _setError(
    String message, {
    String title = _pairingFailedTitle,
    WizardStage stage = WizardStage.pair,
  }) {
    if (!mounted) return;
    setState(() {
      _step = _Step.error;
      _errorMessage = message;
      _errorTitle = title;
      _errorStage = stage;
    });
  }

  /// The device Android is bonded with didn't take this phone. Out of reach
  /// and without its side of the bond look the same from here, so this gives
  /// the way out of both.
  void _setBondRefused() => _setError(
    'Make sure the device is powered on and nearby, then try again. If it '
    'still fails, the device no longer recognises this phone: forget it in '
    'Android\'s Bluetooth settings and put it in pairing mode (see Help).',
    title: 'Could not connect',
  );

  void _retry() {
    setState(() {
      _step = _Step.prompt;
      _foundDeviceId = null;
      _foundDeviceName = null;
      _errorMessage = '';
      _staleBondWarning = false;
      _bondedDevices = const [];
      _foundByBond = false;
      _httpMode = false;
      _httpPairingWindowOpen = false;
      _httpTestResult = '';
    });
  }

  // ── Set-up steps ────────────────────────────────────────────────────────────

  /// Saves the pairing and moves on to the set-up steps.
  Future<void> _savePairing(PairedVehicleConfig config) async {
    // Before pairing, so the router never swaps the wizard for the dashboard.
    if (!_pushed) {
      ref.read(wizardSetupPendingProvider.notifier).begin();
    }
    final paused = ref.read(blePausedProvider.notifier);
    await ref.read(pairedVehiclesProvider.notifier).pair(config);
    // The set-up steps use the app's own connection.
    paused.resume();
    if (!mounted) return;

    setState(() {
      _paired = true;
      _step = _Step.connecting;
    });
    ref.listenManual(canAccessStateProvider, (_, _) => _onAccessChanged());
    ref.listenManual(phoneAccessStateProvider, (_, _) => _onAccessChanged());
    _waitForCar();
    _onAccessChanged();
  }

  /// Waits up to [_setupWaitSeconds] for the device to report its access
  /// and identify the car, which the approval and validation need.
  void _waitForCar() {
    _carWaitOver = false;
    _setupTimer?.cancel();
    _setupTimer = Timer(const Duration(seconds: _setupWaitSeconds), () {
      _carWaitOver = true;
      if (_step == _Step.connecting) _next();
    });
  }

  /// Moves on from the connecting step once the device says enough.
  void _onAccessChanged() {
    if (_finished || _step != _Step.connecting) return;
    final access = ref.read(canAccessStateProvider);
    if (access == null) return;
    // The dev lock doesn't need the car; everything after it does.
    final needsDevUnlock =
        !_left.contains(_Step.devUnlock) &&
        access.devLockAvailable &&
        !access.devUnlocked;
    if (needsDevUnlock || access.carIdentityConfirmed) {
      // After the rest of the same message (the device's network) is read.
      scheduleMicrotask(() {
        if (_step == _Step.connecting) _next();
      });
    }
    // Otherwise the car isn't identified yet: wait, up to the timer. The
    // dashboard's banners offer the same steps once it is.
  }

  /// Shows the next set-up step this vehicle and phone need, or ends the
  /// wizard when none is left.
  void _next() {
    if (_finished || !mounted) return;
    final access = ref.read(canAccessStateProvider);
    final phone = ref.read(phoneAccessStateProvider);
    final network = ref.read(deviceNetworkProvider);
    final validated =
        phone?.trust == PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;
    bool open(_Step step) => !_left.contains(step);

    _Step? step;
    if (open(_Step.devUnlock) &&
        access != null &&
        access.devLockAvailable &&
        !access.devUnlocked) {
      step = _Step.devUnlock;
    } else if (!_carWaitOver &&
        !validated &&
        (access == null || !access.carIdentityConfirmed)) {
      // Back from the dev lock before the car is identified: wait for it.
      setState(() => _step = _Step.connecting);
      if (!(_setupTimer?.isActive ?? false)) _waitForCar();
      return;
    } else if (open(_Step.approval) &&
        access != null &&
        canAccessNeedsApproval(access) &&
        !(phone != null && isOutrankedByValidatedPhone(phone))) {
      step = _Step.approval;
    } else if (open(_Step.validation) &&
        !validated &&
        access != null &&
        access.carIdentityConfirmed) {
      step = _Step.validation;
    } else if (open(_Step.wifi) && validated && network.wifi != null) {
      step = _Step.wifi;
    } else if (open(_Step.remoteAccess) &&
        validated &&
        (network.online || (network.wifi?.hasSsid() ?? false))) {
      step = _Step.remoteAccess;
    } else if (open(_Step.notifications) &&
        ref.read(notificationsSupportedProvider) &&
        ref.read(effectiveMqttBrokerSettingsProvider) != null &&
        !ref.read(notificationSettingsProvider.notifier).current) {
      step = _Step.notifications;
      unawaited(ref.read(notificationSettingsProvider.notifier).markOffered());
    }

    _setupTimer?.cancel();
    if (step == null) {
      _finishSetup();
      return;
    }
    setState(() {
      _step = step!;
      _working = false;
      _stepError = null;
    });
  }

  /// Leaves the current step, done or skipped, for the next one.
  void _leave() {
    _left.add(_step);
    _next();
  }

  /// Runs a step's [action], showing the device's reason if it fails. Leaves
  /// the step when it succeeds and [leave] is set.
  Future<void> _run(Future<void> Function() action, {bool leave = true}) async {
    setState(() {
      _working = true;
      _stepError = null;
    });
    try {
      await action();
      if (!mounted) return;
      setState(() => _working = false);
      if (leave) _leave();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _working = false;
        _stepError = '$e';
      });
    }
  }

  Future<void> _unlockDevLock() =>
      _run(() => ref.read(canAccessActionsProvider).setDevWriteUnlocked(true));

  Future<void> _approve() =>
      _run(() => ref.read(canAccessActionsProvider).setApproval(true));

  Future<void> _validate() async {
    await PhoneValidationScreen.open(context);
    if (!mounted) return;
    final validated =
        ref.read(phoneAccessStateProvider)?.trust ==
        PhoneTrustLevel.PHONE_TRUST_LEVEL_VALIDATED;
    if (validated) {
      _leave();
    } else {
      setState(() => _stepError = 'This phone is not validated yet.');
    }
  }

  Future<void> _openWifi() async {
    final done = await WifiScreen.open(context, fromWizard: true);
    if (!mounted) return;
    done == true ? _leave() : setState(() {});
  }

  Future<void> _openBroker() async {
    final done = await MqttBrokerScreen.open(context, fromWizard: true);
    if (!mounted) return;
    done == true ? _leave() : setState(() {});
  }

  Future<void> _turnOnNotifications() async {
    final on = await ref
        .read(notificationSettingsProvider.notifier)
        .setCurrent(true);
    if (!mounted) return;
    if (on) {
      _leave();
    } else {
      setState(() => _stepError = kNotificationsRefusedText);
    }
  }

  /// The set-up is done or skipped. What was skipped can be done later from
  /// settings and the dashboard's banners.
  void _finishSetup() {
    if (_finished) return;
    _finished = true;
    _setupTimer?.cancel();
    if (_pushed) {
      Navigator.of(context).pop();
    } else {
      // The router rebuilds to show the dashboard.
      ref.read(wizardSetupPendingProvider.notifier).finish();
    }
  }

  void _close() {
    if (_paired) {
      _finishSetup();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  // ── Build ───────────────────────────────────────────────────────────────────

  /// Pushed over the app, which it goes back to, rather than the first run.
  bool get _pushed => widget.addVehicle || widget.pairAgain != null;

  WizardStage get _stage => switch (_step) {
    _Step.prompt || _Step.scanning => WizardStage.find,
    _Step.found || _Step.pairing => WizardStage.pair,
    _Step.connecting ||
    _Step.devUnlock ||
    _Step.approval ||
    _Step.validation => WizardStage.setUp,
    _Step.wifi ||
    _Step.remoteAccess ||
    _Step.notifications => WizardStage.connect,
    _Step.error => _errorStage,
  };

  void _openHelp() => HelpScreen.open(context);

  WizardFrame _frame({
    required String title,
    Widget? medallion,
    String? body,
    List<Widget> content = const [],
    List<Widget> actions = const [],
  }) => WizardFrame(
    heading: widget.pairAgain != null
        ? 'Pair again'
        : widget.addVehicle
        ? 'Add a vehicle'
        : 'Pair your vehicle',
    // Pairing can't be abandoned halfway: it would still save the vehicle.
    onClose: _pushed && _step != _Step.pairing ? _close : null,
    onHelp: _openHelp,
    stage: _stage,
    medallion: medallion,
    title: title,
    body: body,
    content: content,
    actions: actions,
  );

  @override
  Widget build(BuildContext context) {
    final page = PopScope(
      canPop: !(_pushed && _step == _Step.pairing),
      child: switch (_step) {
        _Step.prompt => _buildPrompt(),
        _Step.scanning => _buildScanning(),
        _Step.found => _buildFound(),
        _Step.pairing => _buildPairing(),
        _Step.connecting => _buildConnecting(),
        _Step.devUnlock => _buildDevUnlock(),
        _Step.approval => _buildApproval(),
        _Step.validation => _buildValidation(),
        _Step.wifi => _buildWifi(),
        _Step.remoteAccess => _buildRemoteAccess(),
        _Step.notifications => _buildNotifications(),
        _Step.error => _buildError(),
      },
    );

    // Added over a paired vehicle, the app's theme is that vehicle's skin.
    if (widget.addVehicle && !_paired) {
      return Theme(
        data: buildAppTheme(defaultSkin, Theme.of(context).brightness),
        child: page,
      );
    }
    return page;
  }

  Widget _buildPrompt() {
    if (kDebugMode && _httpMode) return _buildHttpForm();

    return _frame(
      medallion: const WizardMedallion(icon: Symbols.bluetooth_searching),
      title: 'Put your device in pairing mode',
      body:
          'A device with no paired phone yet is in pairing mode for '
          '${HelpScreen.duration(kBleFirstSetupPairingWindowSeconds)} after it '
          'is powered on. If yours has a pairing button, hold it. Then tap '
          'Start: the app searches for $kBleScanTimeoutSeconds seconds.',
      content: [
        if (widget.pairAgain != null)
          const WizardNote(
            'First forget the OpenCar device in Android\'s Bluetooth settings, '
            'if it is listed. The app keeps this vehicle and its settings.',
          ),
      ],
      actions: [
        WizardPrimaryButton(label: 'Start', onPressed: _startScan),
        if (kDebugMode && widget.pairAgain == null) ...[
          WizardSecondaryButton(
            label: 'Use HTTP instead (debug)',
            onPressed: () => setState(() => _httpMode = true),
          ),
          WizardSecondaryButton(
            label: 'Theme gallery (debug)',
            onPressed: () => ThemeGalleryScreen.open(context),
          ),
        ],
      ],
    );
  }

  Widget _buildScanning() {
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.bluetooth, rings: true),
      title: 'Looking for your vehicle…',
      body: '$_remainingSeconds s remaining',
      content: _bondedChoices,
      actions: [
        WizardSecondaryButton(
          label: 'Cancel',
          onPressed: () {
            _stopScan();
            _retry();
          },
        ),
      ],
    );
  }

  /// The devices to pair with without finding them, under the scan and its
  /// timeout.
  List<Widget> get _bondedChoices => [
    if (_bondedDevices.isNotEmpty) ...[
      const WizardNote(
        'Android is still paired with the device below. If it is yours, tap '
        'it: it may not need pairing mode.',
      ),
      for (final device in _bondedDevices)
        _DeviceCard(
          name: device.name,
          id: device.address,
          onTap: () => _chooseBonded(device),
        ),
    ],
  ];

  /// The device advertises its name only in pairing mode, so one found
  /// without it is outside pairing mode: Android still reports it from the
  /// services it cached while this phone was paired. It only accepts this
  /// phone if it still has its bond (e.g. the app was reinstalled but Android
  /// kept the pairing); otherwise its paired phones have to be reset.
  bool get _foundOutsidePairingMode =>
      !_foundByBond && (_foundDeviceName == null || _foundDeviceName!.isEmpty);

  /// The note on the found step, if there is one to show.
  String? get _foundNote {
    if (_foundByBond) {
      return 'Android is still paired with this vehicle. If the vehicle still '
          'recognises this phone, Pair works without pairing mode.';
    }
    if (_staleBondWarning && _foundOutsidePairingMode) {
      // The device has an old bond for this phone and, outside pairing
      // mode, doesn't clear it: Pair again would fail the same way.
      return 'The vehicle still remembers an old pairing with this phone and '
          'is not in pairing mode, so it can\'t pair again. Reset its paired '
          'phones (see Help), then tap Pair again.';
    }
    if (_staleBondWarning) {
      return 'Your phone had paired with this vehicle before, and the vehicle '
          'still remembered it. The old pairing is cleared now. Tap Pair '
          'again to finish; you may see a second pairing prompt.';
    }
    if (_foundOutsidePairingMode) {
      return 'This vehicle is not in pairing mode. If this phone is still '
          'paired with it, Pair works. Otherwise put it in pairing mode first '
          '(see Help).';
    }
    return null;
  }

  Widget _buildFound() {
    final note = _foundNote;
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.bluetooth_connected),
      title: 'Vehicle found',
      body: 'Check that this is your vehicle, then pair.',
      content: [
        _DeviceCard(name: _foundDeviceName, id: _foundDeviceId ?? ''),
        if (note != null) WizardNote(note),
        if (_foundOutsidePairingMode)
          Center(
            child: TextButton.icon(
              onPressed: _openHelp,
              icon: const Icon(Symbols.help),
              label: const Text('Help'),
            ),
          ),
      ],
      actions: [
        WizardPrimaryButton(label: 'Pair', onPressed: _pairFound),
        WizardSecondaryButton(label: 'Cancel', onPressed: _retry),
      ],
    );
  }

  Widget _buildPairing() {
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.bluetooth, rings: true),
      title: 'Pairing…',
      body: 'Confirm the pairing request on your phone if prompted.',
    );
  }

  Widget _buildConnecting() {
    return _frame(
      medallion: const WizardMedallion(
        icon: Symbols.bluetooth_connected,
        rings: true,
      ),
      title: 'Connecting to your vehicle…',
      body: 'Paired. You can also finish setting it up later in settings.',
      actions: [
        WizardSecondaryButton(label: 'Not now', onPressed: _finishSetup),
      ],
    );
  }

  Widget _buildApproval() {
    return _frame(
      title: 'Allow control of this car?',
      body:
          'Read this before letting the device send commands. You can also do '
          'it later in settings.',
      content: [
        _ApprovalCard(
          acknowledged: _acknowledged,
          onChanged: _working
              ? null
              : (value) => setState(() => _acknowledged = value ?? false),
          error: _stepError,
        ),
      ],
      actions: [
        WizardPrimaryButton(
          label: 'Allow control',
          onPressed: _acknowledged && !_working ? _approve : null,
        ),
        WizardSecondaryButton(
          label: 'Not now',
          onPressed: _working ? null : _leave,
        ),
      ],
    );
  }

  /// The device's reason for the current step's failure, if any.
  List<Widget> get _errorNote => [
    if (_stepError case final error?) WizardNote(error),
  ];

  Widget _buildDevUnlock() {
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.lock_open),
      title: 'Unlock the developer write lock?',
      body:
          'This device runs development firmware. It sends nothing to the '
          'car, validation codes included, until the lock is unlocked. It '
          'locks again every time the device restarts.',
      content: _errorNote,
      actions: [
        WizardPrimaryButton(
          label: 'Unlock',
          onPressed: _working ? null : _unlockDevLock,
        ),
        WizardSecondaryButton(
          label: 'Not now',
          onPressed: _working ? null : _leave,
        ),
      ],
    );
  }

  Widget _buildValidation() {
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.verified_user),
      title: 'Validate this phone',
      body:
          'Prove in the car that this phone is yours. It can then send '
          "commands, and set up the device's Wi-Fi and remote access.",
      content: _errorNote,
      actions: [
        WizardPrimaryButton(label: 'Validate', onPressed: _validate),
        WizardSecondaryButton(label: 'Not now', onPressed: _leave),
      ],
    );
  }

  Widget _buildWifi() {
    final wifi = ref.watch(deviceNetworkProvider.select((n) => n.wifi));
    final configured = wifi != null && wifi.hasSsid();
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.wifi),
      title: 'Connect the device to Wi-Fi?',
      body:
          'On Wi-Fi, the app reaches the car from anywhere on that network, '
          'with nothing else to set up, and the device can reach an MQTT '
          'broker.',
      content: [
        if (configured)
          WizardCard(
            child: _StatusLine(
              icon: Symbols.wifi,
              title: wifi.ssid,
              status: wifiConnectionText(wifi),
            ),
          ),
      ],
      actions: configured
          ? [
              WizardPrimaryButton(label: 'Continue', onPressed: _leave),
              WizardSecondaryButton(
                label: 'Change network',
                onPressed: _openWifi,
              ),
            ]
          : [
              WizardPrimaryButton(label: 'Set up Wi-Fi', onPressed: _openWifi),
              WizardSecondaryButton(label: 'Skip', onPressed: _leave),
            ],
    );
  }

  Widget _buildRemoteAccess() {
    final network = ref.watch(deviceNetworkProvider);
    final broker = ref.watch(effectiveMqttBrokerSettingsProvider);
    final wifi = network.onLan || (network.wifi?.hasSsid() ?? false);
    if (broker != null) {
      return _frame(
        medallion: const WizardMedallion(icon: Symbols.public),
        title: 'Remote access is set up',
        body:
            'Away from the car, the app reaches it through your MQTT broker. '
            'You can change it later in settings.',
        content: [
          WizardCard(
            child: _StatusLine(
              icon: Symbols.dns,
              title: broker.address?.host ?? 'MQTT broker',
              status: 'Broker',
            ),
          ),
        ],
        actions: [
          WizardPrimaryButton(label: 'Continue', onPressed: _leave),
          WizardSecondaryButton(label: 'Change broker', onPressed: _openBroker),
        ],
      );
    }
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.public),
      title: wifi ? 'Reach the car from anywhere?' : 'Set up remote access?',
      body: wifi
          ? 'On the same Wi-Fi as the device, the app reaches the car '
                'directly. To reach it from anywhere else, add an MQTT broker '
                'you run, like Mosquitto. It only relays encrypted messages: '
                "it can't read the car's state or send it commands."
          : 'On mobile data, the app reaches the car through an MQTT broker '
                'you run, like Mosquitto. It only relays encrypted messages: '
                "it can't read the car's state or send it commands.",
      actions: [
        WizardPrimaryButton(label: 'Set up a broker', onPressed: _openBroker),
        WizardSecondaryButton(
          label: wifi ? 'Home Wi-Fi only' : 'Bluetooth only',
          onPressed: _leave,
        ),
      ],
    );
  }

  Widget _buildNotifications() {
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.notifications),
      title: kNotificationsOfferTitle,
      body: kNotificationsOfferText,
      content: _errorNote,
      actions: [
        WizardPrimaryButton(
          label: 'Turn on notifications',
          onPressed: _turnOnNotifications,
        ),
        WizardSecondaryButton(label: 'Not now', onPressed: _leave),
      ],
    );
  }

  Widget _buildError() {
    return _frame(
      medallion: const WizardMedallion(icon: Symbols.error, danger: true),
      title: _errorTitle,
      body: _errorMessage,
      content: _errorStage == WizardStage.find ? _bondedChoices : const [],
      actions: [
        WizardPrimaryButton(label: 'Try again', onPressed: _retry),
        WizardSecondaryButton(label: 'Help', onPressed: _openHelp),
      ],
    );
  }

  // ── HTTP form (debug only) ──────────────────────────────────────────────────

  Widget _buildHttpForm() {
    return _frame(
      title: 'HTTP Debug Transport',
      body: 'Enter the address of the device HTTP server.',
      content: [
        TextField(
          controller: _hostController,
          decoration: const InputDecoration(
            labelText: 'Host',
            hintText: '192.168.1.100',
          ),
          keyboardType: TextInputType.url,
        ),
        TextField(
          controller: _portController,
          decoration: const InputDecoration(labelText: 'Port'),
          keyboardType: TextInputType.number,
        ),
        OutlinedButton(
          onPressed: _httpTesting ? null : _testHttpConnection,
          child: _httpTesting
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                )
              : const Text('Test Connection'),
        ),
        if (_httpTestResult.isNotEmpty)
          Text(_httpTestResult, textAlign: TextAlign.center),
        OutlinedButton(
          onPressed: _openHttpPairingWindow,
          child: Text(
            _httpPairingWindowOpen
                ? 'Pairing window open ✓'
                : 'Open Pairing Window on Device',
          ),
        ),
      ],
      actions: [
        WizardPrimaryButton(
          label: 'Pair',
          onPressed: _httpPairingWindowOpen ? _pairHttp : null,
        ),
        WizardSecondaryButton(
          label: 'Back to BLE',
          onPressed: () => setState(() => _httpMode = false),
        ),
      ],
    );
  }
}

/// A network the device is on, and how it is doing.
class _StatusLine extends StatelessWidget {
  const _StatusLine({
    required this.icon,
    required this.title,
    required this.status,
  });

  final IconData icon;
  final String title;
  final String status;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    return Row(
      spacing: 12,
      children: [
        Icon(icon, color: tokens.accent),
        Expanded(child: Text(title, style: AppTextStyles.wizardButton)),
        Text(
          status,
          style: AppTextStyles.caption.copyWith(color: tokens.textSecondary),
        ),
      ],
    );
  }
}

/// The device the scan found. One outside pairing mode has no name.
class _DeviceCard extends StatelessWidget {
  const _DeviceCard({required this.name, required this.id, this.onTap});

  final String? name;
  final String id;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final name = this.name;
    final row = Row(
      spacing: 12,
      children: [
        Icon(Symbols.bluetooth, color: tokens.accent),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (name != null && name.isNotEmpty)
                Text(name, style: AppTextStyles.wizardButton),
              Text(
                id,
                style: AppTextStyles.caption.copyWith(
                  color: tokens.textSecondary,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
        ),
        if (onTap != null)
          Icon(Symbols.chevron_right, color: tokens.textSecondary),
      ],
    );
    if (onTap == null) return WizardCard(child: row);
    return WizardCard(
      padding: EdgeInsets.zero,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: row,
        ),
      ),
    );
  }
}

/// The risks of approving control, and the acknowledgement.
class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({
    required this.acknowledged,
    required this.onChanged,
    required this.error,
  });

  final bool acknowledged;
  final ValueChanged<bool?>? onChanged;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokens;
    final error = this.error;
    return WizardCard(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DefaultTextStyle.merge(
            style: AppTextStyles.wizardNote.copyWith(
              color: tokens.textSecondary,
            ),
            child: const CanReadWriteRisksText(),
          ),
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: acknowledged,
            onChanged: onChanged,
            title: const Text('I understand the risks'),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                error,
                style: AppTextStyles.wizardNote.copyWith(color: tokens.danger),
              ),
            ),
        ],
      ),
    );
  }
}
