import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Per-sensor operator controls (Jeremy, Dec 16): clicking a
/// sensor opens its window with on/off + its own settings, pulled
/// out of the general Settings tab. Persisted per sensor name.
/// UI/alert-layer state: turning a sensor OFF here dims it and
/// suppresses its card prominence; hardware that cannot be
/// commanded (listen-only Fetch tripwires) keeps sensing on the
/// ball — the window says so plainly instead of pretending.
class SensorToggles extends ChangeNotifier {
  final Map<String, bool> _on = {};
  final Map<String, double> _sensitivity = {};
  bool _loaded = false;

  bool isOn(String name) => _on[name] ?? true;
  double sensitivity(String name) => _sensitivity[name] ?? 0.5;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final k in prefs.getKeys()) {
        if (k.startsWith('sensor_on_')) {
          _on[k.substring(10)] = prefs.getBool(k) ?? true;
        } else if (k.startsWith('sensor_sens_')) {
          _sensitivity[k.substring(12)] = prefs.getDouble(k) ?? 0.5;
        }
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setOn(String name, bool v) async {
    _on[name] = v;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('sensor_on_$name', v);
    } catch (_) {}
  }

  Future<void> setSensitivity(String name, double v) async {
    _sensitivity[name] = v.clamp(0.0, 1.0);
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble('sensor_sens_$name', _sensitivity[name]!);
    } catch (_) {}
  }
}

final sensorToggles = SensorToggles();
