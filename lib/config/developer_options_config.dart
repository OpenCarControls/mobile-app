import 'package:shared_preferences/shared_preferences.dart';

const _kPrefsKey = 'developer_options';

/// Whether the developer options are shown. Call once at app startup, before
/// [runApp].
Future<bool> loadDeveloperOptions() async {
  final prefs = await SharedPreferences.getInstance();
  return prefs.getBool(_kPrefsKey) ?? false;
}

Future<void> saveDeveloperOptions(bool shown) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setBool(_kPrefsKey, shown);
}
