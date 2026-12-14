# State management (Smart Attendance)

The app uses **Provider** (`provider` package, `ChangeNotifier`) for
**app-wide** state, and plain **`setState`** inside each screen for
**screen-local** state. The server (Supabase) stays the single source of
truth for all data: providers only keep what many screens need at once.

```
main.dart
└── MultiProvider
    ├── ChangeNotifierProvider<AuthProvider>    (logged-in user's Profile + role)
    ├── ChangeNotifierProvider<ThemeProvider>   (light / dark theme)
    └── SmartAttendanceApp  ── context.watch<ThemeProvider>() → MaterialApp
        └── SplashScreen → AuthGate (StreamBuilder on Supabase auth)
            ├── LoginScreen                      (nobody logged in)
            └── RoleRouter ── context.watch<AuthProvider>()
                ├── AdminHome    ┐ ThemeToggleButton → context.read<ThemeProvider>()
                ├── TeacherHome  ├ Logout           → context.read<AuthProvider>()
                └── StudentHome  ┘
```

How a screen uses a provider:
- `context.watch<T>()` — inside `build`: read the value **and rebuild**
  this widget every time the provider calls `notifyListeners()`.
- `context.read<T>()` — inside a callback (e.g. `onPressed`): call a
  method once, **without** listening.

---

## 1. `AuthProvider`

| | |
|---|---|
| **File** | `lib/providers/auth_provider.dart` |
| **Type** | `class AuthProvider extends ChangeNotifier` |
| **Created** | `main.dart`: `ChangeNotifierProvider(create: (_) => AuthProvider())` |
| **Purpose** | Holds the logged-in user's `Profile` (and so the role). Loads it after login, clears it on logout. |

**State it holds**

| Field (private) | Type | Public getter | Meaning |
|---|---|---|---|
| `_profile` | `Profile?` | `profile` | The user's row from `profiles` (null = not loaded / logged out) |
| — | — | `role` (`String?`) | `profile?.role`: `'admin'` \| `'teacher'` \| `'student'` |
| — | — | `isLoggedIn` (`bool`) | `profile != null` |
| `_loading` | `bool` | `loading` | True while the profile is being read |
| `_error` | `Object?` | `error` | The error if the profile could not be read (network / RLS) |
| `_authSubscription` | `StreamSubscription<AuthState>?` | — | Listens to Supabase login / logout events |

**Methods**

| Method | What it does | Calls `notifyListeners()` |
|---|---|---|
| `AuthProvider()` (constructor) | Subscribes to `supabase.auth.onAuthStateChange`; on `signedOut` it calls `clear()`. | — |
| `Future<void> loadProfile()` | Sets `loading`, reads the profile with `AuthService.getMyProfile()`, then stores the profile or the error. If the user changed while loading, the result is ignored. | Yes: when loading starts and when it ends |
| `void clear()` | Forgets profile, error and loading (logout). Does nothing if already empty. | Yes (only if something changed) |
| `Future<void> signOut()` | Logs out through `AuthService.signOut()`; the auth listener then calls `clear()` and `AuthGate` shows the Login screen. | Indirectly (through `clear()`) |
| `void dispose()` | Cancels the auth subscription. | — |

**Who uses it**

| Screen / widget | File | How | Why |
|---|---|---|---|
| `RoleRouter` | `lib/screens/auth/auth_gate.dart` | `context.read` (in `initState`, after the first frame) | Calls `loadProfile()` once after login |
| `RoleRouter` | same | `context.watch` (in `build`) | Shows the spinner, the error with Logout, or the role's Home screen (`AdminHome` / `TeacherHome` / `StudentHome`, which receive the `Profile`) |
| `RoleRouter` error view | same | `context.read` | "Logout" button → `signOut()` |
| `AdminHome` | `lib/screens/admin/admin_home.dart` | `context.read` | Logout button → `signOut()` |
| `TeacherHome` | `lib/screens/teacher/teacher_home.dart` | `context.read` | Logout button → `signOut()` |
| `StudentHome` | `lib/screens/student/student_home.dart` | `context.read` | Logout button → `signOut()` |

Safety notes:
- The role decides only which Home screen is shown. Every Supabase call
  is still checked on the server (RLS and RPC role checks).
- `RoleRouter` shows a Home screen only when `profile.id` equals the
  logged-in user's id, so a previous user's profile is never shown.
- `loadProfile()` runs after the first frame because `notifyListeners()`
  must not be called while the widget tree is being built.

---

## 2. `ThemeProvider`

| | |
|---|---|
| **File** | `lib/providers/theme_provider.dart` |
| **Type** | `class ThemeProvider extends ChangeNotifier` |
| **Created** | `main.dart`: created and `load()`ed **before** `runApp`, then given with `ChangeNotifierProvider.value(value: themeProvider)` (no wrong-colour flash at start) |
| **Purpose** | Light and dark `ThemeData`, the current `ThemeMode`, and the user's saved choice. |

**State it holds**

| Field | Type | Meaning |
|---|---|---|
| `lightTheme` | `ThemeData` (final) | `AppTheme.light()` from `lib/core/theme.dart` |
| `darkTheme` | `ThemeData` (final) | `AppTheme.dark()` |
| `_mode` (getter `mode`) | `ThemeMode` | `system` (default: follows the phone / browser), `light` or `dark` |
| `_prefsKey` (static const) | `String` | `'theme_mode'`: the shared_preferences key (`'light'` / `'dark'`) |

**Methods**

| Method | What it does | Calls `notifyListeners()` |
|---|---|---|
| `Future<void> load()` | Reads the saved choice from shared_preferences (phone storage; browser localStorage on the web). Nothing saved → `system`. | No (runs before the app starts) |
| `Future<void> toggle(Brightness current)` | Switches to the opposite of the brightness on screen now, then saves `'light'` / `'dark'`. | Yes, at once (saving happens after) |

**Who uses it**

| Screen / widget | File | How | Why |
|---|---|---|---|
| `SmartAttendanceApp` | `lib/main.dart` | `context.watch` | Gives `theme`, `darkTheme` and `themeMode` to `MaterialApp`; the whole app is redrawn when the theme changes |
| `ThemeToggleButton` | `lib/widgets/theme_toggle_button.dart` | `context.read` | Moon / sun button → `toggle(Theme.of(context).brightness)` |
| `AdminHome`, `TeacherHome`, `StudentHome` | the three Home screens | contain `ThemeToggleButton` in the app bar | The toggle is available to every role |

---

## 3. Other state in the app (not Provider)

These were already in the app and are unchanged.

| Kind | Where | What it holds |
|---|---|---|
| `StreamBuilder<AuthState>` | `AuthGate` (`lib/screens/auth/auth_gate.dart`) | Login / logout: shows `LoginScreen` or `RoleRouter`. `RoleRouter` has `key: ValueKey(userId)`, so a new user gets a fresh router. |
| `StatefulWidget` + `setState` | almost every screen (e.g. `TeacherHome`, `SessionScreen`, `AttendanceDayScreen`, `ScanQrScreen`) | Screen-local data: loading / error flags, lists loaded from Supabase, the current QR token, timers, selection in multi-select mode. Lost when the screen closes, which is intended. |
| Supabase Realtime channels | `LiveAttendanceList`, `AlertsButton`, `StudentHome` (announcement badge), `SessionScreen` (web location lock) | A live subscription; each change calls `setState` in that screen. Removed in `dispose()`. |
| `Timer.periodic` | `TeacherHome`, `StudentHome` (clock, every minute), `SessionScreen` (QR countdown, every second) | Time-based refresh; each tick calls `setState`. |
| Services (`lib/services/*.dart`) | called by screens and providers | **No state**: each method calls Supabase and returns the result. |
| `SharedPreferences` | `AnnouncementService` (last-seen time for the badge), `ThemeProvider` (theme) | Small values kept after restart. |
