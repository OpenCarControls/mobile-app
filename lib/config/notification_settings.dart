/// What the background check of the last-known state keeps in
/// SharedPreferences: which vehicles notify or were offered to, and the
/// state each one last notified from.
library;

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

const _kEnabledKey = 'notifications_enabled_vehicles';
const _kOfferedKey = 'notifications_offered_vehicles';
const _kLastStatePrefix = 'notifications_last_state_';

/// The vehicles (by storage key) the user turned notifications on for.
Future<Set<String>> loadNotifyingVehicles([SharedPreferences? prefs]) async {
  final store = prefs ?? await SharedPreferences.getInstance();
  return (store.getStringList(_kEnabledKey) ?? const []).toSet();
}

Future<void> saveNotifyingVehicles(
  Set<String> vehicles, [
  SharedPreferences? prefs,
]) async {
  final store = prefs ?? await SharedPreferences.getInstance();
  await store.setStringList(_kEnabledKey, vehicles.toList()..sort());
}

/// Remembers that notifications were offered for [vehicleKey], or chosen in
/// Settings. Returns whether that is new.
Future<bool> markNotificationsOffered(String vehicleKey) async {
  final store = await SharedPreferences.getInstance();
  final offered = (store.getStringList(_kOfferedKey) ?? const []).toSet();
  if (!offered.add(vehicleKey)) return false;
  await store.setStringList(_kOfferedKey, offered.toList()..sort());
  return true;
}

/// The basic state the background check last read for a vehicle, and when
/// the device took it.
class NotifiedState {
  const NotifiedState({required this.basicStateBytes, required this.takenAt});

  final List<int> basicStateBytes;
  final DateTime takenAt;

  static Future<NotifiedState?> load(
    String vehicleKey, [
    SharedPreferences? prefs,
  ]) async {
    final store = prefs ?? await SharedPreferences.getInstance();
    final raw = store.getString('$_kLastStatePrefix$vehicleKey');
    if (raw == null) return null;
    try {
      final json = jsonDecode(raw) as Map<String, dynamic>;
      return NotifiedState(
        basicStateBytes: base64Decode(json['basic'] as String),
        takenAt: DateTime.fromMillisecondsSinceEpoch(
          json['takenAtMs'] as int,
          isUtc: true,
        ),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> save(String vehicleKey, [SharedPreferences? prefs]) async {
    final store = prefs ?? await SharedPreferences.getInstance();
    await store.setString(
      '$_kLastStatePrefix$vehicleKey',
      jsonEncode({
        'basic': base64Encode(basicStateBytes),
        'takenAtMs': takenAt.millisecondsSinceEpoch,
      }),
    );
  }

  /// Forgets [vehicleKey]'s notification setting, offer and last state.
  static Future<void> forget(
    String vehicleKey, [
    SharedPreferences? prefs,
  ]) async {
    final store = prefs ?? await SharedPreferences.getInstance();
    await store.remove('$_kLastStatePrefix$vehicleKey');
    final offered = store.getStringList(_kOfferedKey) ?? const [];
    if (offered.contains(vehicleKey)) {
      await store.setStringList(_kOfferedKey, [
        for (final key in offered)
          if (key != vehicleKey) key,
      ]);
    }
    final vehicles = await loadNotifyingVehicles(store);
    if (vehicles.remove(vehicleKey)) {
      await saveNotifyingVehicles(vehicles, store);
    }
  }
}
