/// The background check of the last-known state (Android): a periodic
/// WorkManager job (`StateCheckWorker.kt`) that, with the app closed, reads each notifying vehicle's
/// sealed retained state from its broker, compares it with the one it read
/// before, and posts the notifications the vehicle's rules raise. One short
/// broker connection per vehicle and check; no connection is kept.
library;

import 'dart:async';
import 'dart:developer' as dev;
import 'dart:math' as math;

import 'dart:ui' show DartPluginRegistrant;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show WidgetsFlutterBinding;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:open_car_app/config/mqtt_broker_settings.dart';
import 'package:open_car_app/config/notification_settings.dart';
import 'package:open_car_app/config/paired_vehicle_config.dart';
import 'package:open_car_app/models/vehicle_definition.dart';
import 'package:open_car_app/models/vehicle_notifications.dart';
import 'package:open_car_app/providers/selected_vehicle_provider.dart';
import 'package:open_car_app/providers/vehicle_state_provider.dart';
import 'package:open_car_app/secure/client_key.dart';
import 'package:open_car_app/secure/device_identity.dart';
import 'package:open_car_app/secure/flutter_secret_store.dart';
import 'package:open_car_app/secure/sealed_state.dart';
import 'package:open_car_app/transport/mqtt_transport.dart';

/// How often the check runs: WorkManager's shortest period. Android may run
/// it later (Doze, battery saver).
const kStateCheckInterval = Duration(minutes: 15);

/// Between the app and `StateCheckWorker.kt`.
const _channel = MethodChannel('opencar/state_check');
const _channelId = 'vehicle_alerts';
const _channelName = 'Vehicle alerts';
const _channelDescription =
    'Charging and battery alerts from the last state your car left on the '
    'MQTT broker.';

/// How long a check waits for the broker to send the retained state.
const kRetainedStateWait = Duration(seconds: 10);

/// Reads the retained message on [topic]: null when the broker can't be
/// reached or has none within [wait].
typedef RetainedStateReader =
    Future<Uint8List?> Function(
      MqttBrokerSettings settings,
      String clientId,
      String topic,
    );

/// Posts a notification; a later one with the same [id] replaces it. [when]
/// is the time it shows, when the change happened (now if null).
typedef NotificationPoster =
    Future<void> Function(int id, String title, String body, {DateTime? when});

/// Connects with a client from [clientFactory], subscribes to [topic], and
/// returns the first message on it, the retained one. Always disconnects.
Future<Uint8List?> readRetainedState(
  MqttBrokerSettings settings,
  String clientId,
  String topic, {
  MqttRelayClientFactory clientFactory = Mqtt5RelayClient.new,
  Duration wait = kRetainedStateWait,
}) async {
  final client = clientFactory(settings, clientId);
  final first = Completer<Uint8List>();
  final subscription = client.messages.listen((message) {
    if (message.topic == topic && !first.isCompleted) {
      first.complete(message.payload);
    }
  });
  try {
    await client.connect([topic]);
    return await first.future.timeout(wait);
  } on MqttRelayConnectException catch (e) {
    dev.log('$e', name: 'StateCheck');
    return null;
  } on TimeoutException {
    return null;
  } finally {
    await subscription.cancel();
    client.close();
  }
}

/// A stable notification ID for [vehicleKey]'s [ruleId].
int notificationId(String vehicleKey, String ruleId) {
  // FNV-1a, 31 bits: String.hashCode isn't guaranteed to be stable.
  var hash = 0x811c9dc5;
  for (final unit in '$vehicleKey/$ruleId'.codeUnits) {
    hash = ((hash ^ unit) * 0x01000193) & 0xffffffff;
  }
  return hash & 0x7fffffff;
}

/// One run of the check, over every paired vehicle with notifications on.
class StateCheck {
  StateCheck({
    required this.vehicles,
    required this.definitions,
    required this.notifying,
    required this.secrets,
    required this.prefs,
    required this.read,
    required this.post,
    DateTime Function()? now,
    math.Random? random,
  }) : _now = now ?? DateTime.now,
       _random = random ?? math.Random.secure();

  final List<PairedVehicleConfig> vehicles;
  final List<VehicleDefinition> definitions;
  final Set<String> notifying;
  final SecretStore secrets;
  final SharedPreferences prefs;
  final RetainedStateReader read;
  final NotificationPoster post;
  final DateTime Function() _now;
  final math.Random _random;

  /// Checks each vehicle in turn; one that fails doesn't stop the others.
  Future<void> run() async {
    String? clientKeyId;
    for (final vehicle in vehicles) {
      if (!notifying.contains(vehicle.storageKey)) continue;
      try {
        clientKeyId ??= await deviceKeyIdOf(
          (await ClientKeyStore(secrets).load()).publicKey,
        );
        await _check(vehicle, clientKeyId);
      } catch (e) {
        dev.log('${vehicle.storageKey}: $e', name: 'StateCheck');
      }
    }
  }

  Future<void> _check(PairedVehicleConfig vehicle, String clientKeyId) async {
    final deviceKeyId = vehicle.deviceKeyId;
    final definition = definitions
        .where((d) => d.platformName == vehicle.vehicleId)
        .firstOrNull;
    if (deviceKeyId == null ||
        definition == null ||
        definition.notificationRules.isEmpty) {
      return;
    }
    final key = vehicle.storageKey;
    final broker = await MqttBrokerStore(secrets).load(key);
    final stateKey = await StateKeyStore(secrets).load(key);
    if (broker == null || stateKey == null) return;

    final frame = await read(
      broker,
      mqttAppClientId(clientKeyId, _random),
      sealedStateTopic(deviceKeyId),
    );
    if (frame == null) return;
    final opened = await readSealedState(
      frame,
      key: stateKey,
      deviceKeyId: deviceKeyId,
      now: _now(),
    );
    if (opened is! SealedStateOpened) {
      // A new key epoch is fetched when the app next reaches the car.
      dev.log('$key: $opened', name: 'StateCheck');
      return;
    }
    final message = opened.message;
    if (message.platformId != definition.platformId) return;
    final basic = message.stateUpdate.vehicleState.basicStateBytes;

    final previous = await NotifiedState.load(key, prefs);
    if (previous != null && !opened.takenAt.isAfter(previous.takenAt)) return;
    await NotifiedState(
      basicStateBytes: basic,
      takenAt: opened.takenAt,
    ).save(key, prefs);
    // The first state only sets where changes are counted from.
    if (previous == null) return;

    VehicleSnapshot snapshot(List<int> bytes) => VehicleSnapshot(
      basicState: definition.decodeBasicState(bytes),
      advancedState: definition.decodeAdvancedState(const []),
    );
    final notifications = evaluateNotificationRules(
      definition.notificationRules,
      snapshot(previous.basicStateBytes),
      snapshot(basic),
    );
    final name = pairedVehicleName(vehicle, definitions);
    // When the change happened (charging finished at 21:10), not when this
    // check noticed it: the device says since when the state is unchanged.
    final vehicleState = message.stateUpdate.vehicleState;
    final changedAt = vehicleState.hasBasicStateUnchangedMs()
        ? opened.takenAt.subtract(
            Duration(milliseconds: vehicleState.basicStateUnchangedMs.toInt()),
          )
        : null;
    for (final notification in notifications) {
      await post(
        notificationId(key, notification.ruleId),
        name,
        '${notification.title}. ${notification.body}',
        when: changedAt,
      );
    }
  }
}

/// Shows notifications on Android's "Vehicle alerts" channel.
class VehicleAlerts {
  VehicleAlerts([FlutterLocalNotificationsPlugin? plugin])
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;

  Future<void> _initialize() async {
    if (_initialized) return;
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
    );
    _initialized = true;
  }

  /// Asks for the notification permission (Android 13+); true when granted.
  Future<bool> requestPermission() async {
    await _initialize();
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    if (android == null) return false;
    return await android.requestNotificationsPermission() ?? false;
  }

  Future<void> show(int id, String title, String body, {DateTime? when}) async {
    await _initialize();
    await _plugin.show(
      id: id,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          _channelId,
          _channelName,
          channelDescription: _channelDescription,
          when: when?.millisecondsSinceEpoch,
        ),
      ),
    );
  }
}

/// The worker's entry point: runs in a Flutter engine of its own, with only
/// the preferences, secure storage and notifications plugins (not the BLE
/// one, whose detach would drop the app's connection), then tells the worker
/// it is done.
@pragma('vm:entry-point')
Future<void> stateCheckMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();
  try {
    final prefs = await SharedPreferences.getInstance();
    final alerts = VehicleAlerts();
    await StateCheck(
      vehicles: (await PairedVehicles.load()).vehicles,
      definitions: kVehicleDefinitions,
      notifying: await loadNotifyingVehicles(prefs),
      secrets: const FlutterSecretStore(),
      prefs: prefs,
      read: readRetainedState,
      post: alerts.show,
    ).run();
  } catch (e) {
    dev.log('Check failed: $e', name: 'StateCheck');
  }
  // A failed check isn't retried: the next one comes anyway.
  await _channel.invokeMethod<void>('done');
}

/// Schedules the check while any vehicle notifies, and cancels it otherwise.
/// Android only.
Future<void> scheduleStateCheck({required bool any}) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    await _channel.invokeMethod<void>('schedule', {'enabled': any});
  } catch (e) {
    dev.log('Scheduling failed: $e', name: 'StateCheck');
  }
}
