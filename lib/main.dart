import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'providers/auth_provider.dart';
import 'providers/theme_provider.dart';
import 'screens/splash_screen.dart';

// Supabase project details.
// Only the public (publishable/anon) key goes here. NEVER the secret key.
const String supabaseUrl = 'https://roqofpqikwjhrdviicio.supabase.co';
const String supabaseAnonKey = 'sb_publishable_yGX2q8hi0qNdgIW38FwHyw_eGWU4wKC';

Future<void> main() async {
  // Make sure Flutter is ready before starting Supabase.
  WidgetsFlutterBinding.ensureInitialized();

  await Supabase.initialize(
    url: supabaseUrl,
    // In newer supabase_flutter versions this parameter is called
    // publishableKey. It takes the same public key.
    publishableKey: supabaseAnonKey,
  );

  // The saved light / dark choice is read BEFORE the first frame,
  // so the app never flashes in the wrong colours.
  final themeProvider = ThemeProvider();
  await themeProvider.load();

  // App-wide state (Provider): every screen below can reach these two
  // objects with context.watch / context.read.
  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider(create: (_) => AuthProvider()),
        ChangeNotifierProvider.value(value: themeProvider),
      ],
      child: const SmartAttendanceApp(),
    ),
  );
}

class SmartAttendanceApp extends StatelessWidget {
  const SmartAttendanceApp({super.key});

  @override
  Widget build(BuildContext context) {
    // Rebuilds the app when the theme is toggled.
    final theme = context.watch<ThemeProvider>();

    return MaterialApp(
      title: 'Smart Attendance',
      debugShowCheckedModeBanner: false,
      // The app's look (lib/core/theme.dart). Follows the phone's light /
      // dark setting until the user taps the moon / sun button.
      theme: theme.lightTheme,
      darkTheme: theme.darkTheme,
      themeMode: theme.mode,
      // Splash first; it then opens AuthGate, which decides whether to
      // show Login or the role's Home screen (logic unchanged).
      home: const SplashScreen(),
    );
  }
}
