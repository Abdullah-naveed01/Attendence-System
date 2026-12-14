import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/theme_provider.dart';

// Moon / sun button for an app bar: switches between dark and light mode.
// It only CALLS the ThemeProvider (context.read); MaterialApp, which
// watches the provider, rebuilds the whole app in the new colours.
class ThemeToggleButton extends StatelessWidget {
  const ThemeToggleButton({super.key});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return IconButton(
      icon: Icon(isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined),
      tooltip: isDark ? 'Light mode' : 'Dark mode',
      onPressed: () =>
          context.read<ThemeProvider>().toggle(Theme.of(context).brightness),
    );
  }
}
