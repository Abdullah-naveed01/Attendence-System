import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/supabase_client.dart';
import '../models/profile.dart';
import '../services/auth_service.dart';

// App-wide state of the logged-in user (Provider / ChangeNotifier).
// - holds the user's Profile (and so the role: admin / teacher / student)
// - loadProfile() reads it from the profiles table after login
// - it is cleared automatically on logout
// Screens read it with context.watch<AuthProvider>() (rebuild on change)
// or context.read<AuthProvider>() (one-off call, e.g. a Logout button).
// The server still checks the role on every call (RLS / RPC); this class
// only decides which Home screen to show.
class AuthProvider extends ChangeNotifier {
  final _authService = AuthService();
  StreamSubscription<AuthState>? _authSubscription;

  Profile? _profile;
  bool _loading = false;
  Object? _error;

  AuthProvider() {
    // Logout (from any screen or an expired session): forget the profile.
    _authSubscription = supabase.auth.onAuthStateChange.listen((data) {
      if (data.event == AuthChangeEvent.signedOut) clear();
    });
  }

  // ---------- State (read-only from outside) ----------
  Profile? get profile => _profile;
  String? get role => _profile?.role;
  bool get loading => _loading;
  Object? get error => _error;
  bool get isLoggedIn => _profile != null;

  // ---------- Actions ----------

  // Reads the logged-in user's profile from Supabase.
  // Listeners are told when loading starts and when it ends.
  Future<void> loadProfile() async {
    final userId = supabase.auth.currentUser?.id;
    _loading = true;
    _error = null;
    _profile = null;
    notifyListeners();

    Profile? profile;
    Object? error;
    try {
      profile = await _authService.getMyProfile();
    } catch (e) {
      error = e;
    }

    // The user logged out (or changed) while we were loading: ignore it.
    if (supabase.auth.currentUser?.id != userId) return;

    _profile = profile;
    _error = error;
    _loading = false;
    notifyListeners();
  }

  // Forgets the user (called on logout).
  void clear() {
    if (_profile == null && _error == null && !_loading) return;
    _profile = null;
    _error = null;
    _loading = false;
    notifyListeners();
  }

  // Logs out. The listener above then clears the profile, and AuthGate
  // shows the Login screen.
  Future<void> signOut() => _authService.signOut();

  @override
  void dispose() {
    _authSubscription?.cancel();
    super.dispose();
  }
}
