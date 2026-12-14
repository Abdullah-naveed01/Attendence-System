import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/rpc_error.dart';
import '../../core/supabase_client.dart';
import '../../providers/auth_provider.dart';
import '../admin/admin_home.dart';
import '../student/student_home.dart';
import '../teacher/teacher_home.dart';
import 'login_screen.dart';

// The app's entry point after startup. It listens for login/logout
// (StreamBuilder on the Supabase auth stream):
// - nobody logged in -> LoginScreen
// - logged in        -> RoleRouter (opens the Home screen for the user's role)
// The profile itself is kept in AuthProvider (lib/providers/auth_provider.dart).
class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthState>(
      stream: supabase.auth.onAuthStateChange,
      builder: (context, snapshot) {
        final session = supabase.auth.currentSession;

        if (session == null) {
          // Logged out: close any banner of the previous account
          // (e.g. a teacher's proxy alert) so the next user never sees it.
          _clearBanners(context);
          return const LoginScreen();
        }

        // The key is the user id, so the role reloads if a different user logs in.
        return RoleRouter(
            key: ValueKey(session.user.id), userId: session.user.id);
      },
    );
  }
}

// Closes every open SnackBar banner (after the current frame is drawn).
void _clearBanners(BuildContext context) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (context.mounted) ScaffoldMessenger.maybeOf(context)?.clearSnackBars();
  });
}

// Loads the user's profile into AuthProvider and shows that role's Home
// screen. It watches AuthProvider, so it rebuilds when loading ends.
class RoleRouter extends StatefulWidget {
  final String userId; // the logged-in user (from the Supabase session)
  const RoleRouter({super.key, required this.userId});

  @override
  State<RoleRouter> createState() => _RoleRouterState();
}

class _RoleRouterState extends State<RoleRouter> {
  @override
  void initState() {
    super.initState();
    // After the first frame: loadProfile() notifies listeners, which is
    // not allowed while the widget tree is still being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) context.read<AuthProvider>().loadProfile();
    });
    // A new user logged in: no banner from the previous account.
    _clearBanners(context);
  }

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthProvider>();
    final profile = auth.profile;

    // Profile could not be loaded (network or RLS problem)
    if (!auth.loading && auth.error != null) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Could not load your profile.\n${friendlyError(auth.error!)}',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () => context.read<AuthProvider>().signOut(),
                  child: const Text('Logout'),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // Still loading (or the profile still belongs to the previous user)
    if (profile == null || profile.id != widget.userId) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }

    switch (profile.role) {
      case 'admin':
        return AdminHome(profile: profile);
      case 'teacher':
        return TeacherHome(profile: profile);
      default:
        return StudentHome(profile: profile);
    }
  }
}
