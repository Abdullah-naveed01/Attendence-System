import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/theme.dart';

// App-wide light / dark theme (Provider / ChangeNotifier).
// - lightTheme / darkTheme: the two ThemeData objects (lib/core/theme.dart)
// - mode: system (default, follows the phone / browser), light or dark
// - toggle() switches between light and dark and SAVES the choice in
//   shared_preferences, so it stays after the app is restarted
// MaterialApp listens to it (main.dart); the moon / sun button in every
// role's Home app bar calls toggle() (lib/widgets/theme_toggle_button.dart).
class ThemeProvider extends ChangeNotifier {
  static const _prefsKey = 'theme_mode'; // 'light' | 'dark'

  final ThemeData lightTheme = AppTheme.light();
  final ThemeData darkTheme = AppTheme.dark();

  ThemeMode _mode = ThemeMode.system;
  ThemeMode get mode => _mode;

  // Reads the saved choice. Called once in main() before the app starts,
  // so the first screen already has the right colours.
  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(_prefsKey);
      if (saved == 'light') _mode = ThemeMode.light;
      if (saved == 'dark') _mode = ThemeMode.dark;
    } catch (e) {
      debugPrint('Could not read the saved theme: $e'); // keep "system"
    }
  }

  // Light <-> dark. [current] is the brightness on screen right now
  // (Theme.of(context).brightness), so the first tap also works while
  // the app still follows the system setting.
  Future<void> toggle(Brightness current) async {
    _mode = current == Brightness.dark ? ThemeMode.light : ThemeMode.dark;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
          _prefsKey, _mode == ThemeMode.dark ? 'dark' : 'light');
    } catch (e) {
      debugPrint('Could not save the theme: $e'); // still works until restart
    }
  }
}
