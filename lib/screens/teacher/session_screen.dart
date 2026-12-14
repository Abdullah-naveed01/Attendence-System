import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/rpc_error.dart';
import '../../models/course.dart';
import '../../services/location_service.dart';
import '../../services/session_service.dart';
import 'live_attendance_list.dart';
import 'manual_attendance_screen.dart';

// The live class screen:
// - phone: first reads the teacher's location (geofencing); without it
//   the class does not start (clear message + "Try again")
// - web (laptop): no location is sent with start_session; the class starts
//   "location pending" until the teacher's phone locks it (the phone app
//   does it by itself while open, or with "Lock location"). The laptop's
//   browser location is saved as a BACKUP. After 3 minutes without the
//   phone the server uses the laptop location (500 m or better) or lets
//   students mark without a distance check ("Location not verified").
//   This screen shows which one is used and updates by itself (Realtime
//   + a re-check with every new QR and when the 3 minutes are over)
// - calls start_session (with the location on the phone)
// - shows "Locked from phone (±X m)"
// - shows a large QR code (containing only the qr_token)
// - gets a new QR from refresh_qr_token every 30 seconds
// - "End Class" calls end_session and returns to Home
// - below that, the live list of students marked present
class SessionScreen extends StatefulWidget {
  final Course course;
  const SessionScreen({super.key, required this.course});

  @override
  State<SessionScreen> createState() => _SessionScreenState();
}

class _SessionScreenState extends State<SessionScreen> {
  static const int refreshSeconds = 30;

  final _sessionService = SessionService();
  final _locationService = LocationService();

  bool _gettingLocation = false; // reading GPS before starting
  LocationProblem? _locationProblem; // GPS off / permission denied / timeout
  LocationFix? _location; // the location sent with start_session

  String? _sessionId; // null = the session has not started yet
  String? _qrToken;
  bool _resumed = false; // today's earlier class was reopened
  String? _startError; // set when start_session fails
  String? _refreshError; // set when a refresh fails (the old QR is still shown)

  Timer? _timer;
  int _secondsLeft = refreshSeconds;
  bool _refreshing = false;
  bool _ending = false;

  // Web only: how students are checked, read from the server
  // (null = not read yet), and when the 3-minute fallback starts.
  SessionLocation? _serverLocation;
  DateTime? _fallbackAt;
  bool _checkingLocation = false;
  RealtimeChannel? _lockChannel;
  // Web only: the laptop backup location
  bool _laptopSaving = false;
  String? _laptopProblem; // shown in small text if it could not be saved

  @override
  void initState() {
    super.initState();
    _startSession();
  }

  @override
  void dispose() {
    // Always stop the timer when the screen closes, or it keeps running.
    _timer?.cancel();
    if (_lockChannel != null) _sessionService.stopListening(_lockChannel!);
    super.dispose();
  }

  // Web: read from the server how students are checked right now.
  Future<void> _checkServerLocation() async {
    final id = _sessionId;
    if (!kIsWeb || id == null || _checkingLocation) return;
    _checkingLocation = true;
    try {
      final location = await _sessionService.getLocation(id);
      if (!mounted) return;
      setState(() {
        _serverLocation = location;
        final seconds = location.fallbackInSeconds;
        _fallbackAt = seconds == null
            ? null
            : DateTime.now().add(Duration(seconds: seconds));
      });
    } catch (_) {
      // Keep the last known state; the next QR refresh checks again.
    } finally {
      _checkingLocation = false;
    }
  }

  // Web: right after the start. If the class waits for the phone, the
  // laptop's browser location is saved as a backup (used by the server
  // only after 3 minutes, and only if it is 500 m or better).
  Future<void> _afterWebStart() async {
    await _checkServerLocation();
    if (!mounted || _serverLocation?.mode != 'pending') return;

    setState(() {
      _laptopSaving = true;
      _laptopProblem = null;
    });
    try {
      // Browsers can be slow (Wi-Fi based), so allow 20 seconds.
      final location = await _locationService.getCurrentLocation(
          timeLimit: const Duration(seconds: 20));
      await _sessionService.saveLaptopLocation(_sessionId!, location);
    } on RpcException catch (e) {
      // NOT_PENDING = the phone locked it meanwhile: no backup needed.
      if (e.code != 'NOT_PENDING') _laptopProblem = e.message;
    } on LocationProblem {
      _laptopProblem = 'Laptop location not available';
    } catch (e) {
      _laptopProblem = friendlyError(e);
    }
    if (!mounted) return;
    setState(() => _laptopSaving = false);
    _checkServerLocation();
  }

  // "2:35" for the fallback countdown.
  String _mmss(int seconds) =>
      '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

  int get _fallbackSecondsLeft {
    final at = _fallbackAt;
    if (at == null) return 0;
    final left = at.difference(DateTime.now()).inSeconds;
    return left < 0 ? 0 : left;
  }

  // ---------- Start ----------
  Future<void> _startSession() async {
    setState(() {
      _startError = null;
      _locationProblem = null;
      _gettingLocation = true;
    });

    // 1) The teacher's location (the classroom position). Required on
    //    the phone. On the web (laptop) the location is not accurate
    //    enough, so none is sent: the server then starts the class
    //    without a geofence, like an admin session.
    LocationFix? location;
    if (!kIsWeb) {
      try {
        location = await _locationService.getCurrentLocation();
      } on LocationProblem catch (problem) {
        if (!mounted) return;
        setState(() {
          _locationProblem = problem;
          _gettingLocation = false;
        });
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _location = location;
      _gettingLocation = false;
    });

    // 2) Start the class on the server with that location.
    try {
      final started = await _sessionService.startSession(widget.course.id,
          location: location);

      // If the teacher left the screen while it was loading,
      // end the session that was just created.
      if (!mounted) {
        _sessionService.endSession(started.sessionId);
        return;
      }

      setState(() {
        _sessionId = started.sessionId;
        _qrToken = started.qrToken;
        _resumed = started.resumed;
        _secondsLeft = refreshSeconds;
      });
      _startTimer();

      // Web: show how students are checked, save the laptop backup, and
      // update when the phone locks the location
      if (kIsWeb) {
        _afterWebStart();
        _lockChannel = _sessionService.listenForLock(
            started.sessionId, _checkServerLocation);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _startError = friendlyError(e));
    }
  }

  // ---------- 30-second refresh timer ----------
  void _startTimer() {
    _timer?.cancel();
    // Runs every second: counts down, and at zero requests a new QR.
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      // Web: the 3 minutes are over -> read the new state at once
      if (_serverLocation?.mode == 'pending' &&
          _fallbackAt != null &&
          _fallbackSecondsLeft == 0) {
        _fallbackAt = null;
        _checkServerLocation();
      }

      if (_refreshing) return;

      if (_secondsLeft > 1) {
        setState(() => _secondsLeft--);
      } else {
        _refreshQr();
      }
    });
  }

  Future<void> _refreshQr() async {
    _refreshing = true;
    setState(() => _secondsLeft = 0);

    try {
      final newToken = await _sessionService.refreshQrToken(_sessionId!);
      if (!mounted) return;
      setState(() {
        _qrToken = newToken;
        _refreshError = null;
        _secondsLeft = refreshSeconds;
      });
      // Web: also re-check the location (in case Realtime missed the
      // phone lock). Not needed once the phone locked it, or with no
      // geofence (admin class).
      final mode = _serverLocation?.mode;
      if (mode != 'phone' && mode != 'none') _checkServerLocation();
    } on RpcException catch (e) {
      if (!mounted) return;
      if (e.code == 'SESSION_NOT_ACTIVE') {
        // The class was already ended on the server -> go back to Home.
        _timer?.cancel();
        Navigator.pop(context, e.message);
        return;
      }
      _showRefreshFailed(e.message);
    } catch (e) {
      if (!mounted) return;
      _showRefreshFailed(friendlyError(e));
    } finally {
      _refreshing = false;
    }
  }

  // A refresh failed (e.g. no internet): show the error and retry in 5 seconds.
  void _showRefreshFailed(String message) {
    setState(() {
      _refreshError = message;
      _secondsLeft = 5;
    });
  }

  // ---------- End ----------
  Future<void> _confirmAndEnd() async {
    if (_ending) return;

    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('End this class?'),
        content:
            const Text('Students will no longer be able to mark attendance.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('No'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Yes, End'),
          ),
        ],
      ),
    );

    if (yes != true || !mounted) return;

    setState(() => _ending = true);

    try {
      await _sessionService.endSession(_sessionId!);
      _timer?.cancel();
      if (!mounted) return;
      Navigator.pop(context, 'Class ended: ${widget.course.code}');
    } on RpcException catch (e) {
      if (!mounted) return;
      if (e.code == 'SESSION_NOT_ACTIVE') {
        // It was already ended — returning to Home is still correct.
        _timer?.cancel();
        Navigator.pop(context, e.message);
        return;
      }
      _showEndFailed(e.message);
    } catch (e) {
      if (!mounted) return;
      _showEndFailed(friendlyError(e));
    }
  }

  void _showEndFailed(String message) {
    setState(() => _ending = false);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('Could not end class: $message')));
  }

  // ---------- UI ----------
  @override
  Widget build(BuildContext context) {
    // While a session is running, the back button does not close the screen;
    // it asks "End this class?" first.
    return PopScope(
      canPop: _sessionId == null,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _confirmAndEnd();
      },
      child: Scaffold(
        appBar: AppBar(title: Text(widget.course.code)),
        body: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    // Location could not be read: the class is not started
    if (_locationProblem != null) {
      return _buildLocationProblem(_locationProblem!);
    }

    // Starting failed
    if (_startError != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 60, color: Colors.red),
              const SizedBox(height: 12),
              Text(_startError!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: _startSession,
                child: const Text('Retry'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Back'),
              ),
            ],
          ),
        ),
      );
    }

    // Still starting
    if (_sessionId == null || _qrToken == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 12),
            Text(_gettingLocation
                ? 'Getting your location...'
                : 'Starting class...'),
          ],
        ),
      );
    }

    // Class is running: QR + countdown + End button
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        children: [
          Text(
            widget.course.name,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 4),
          const Text('Students: scan this QR code'),
          // The classroom position students are measured against
          if (_location != null) ...[
            const SizedBox(height: 8),
            _badge(
              Icons.location_on,
              Colors.green,
              'Locked from phone (±${_location!.accuracy.round()} m)',
            ),
          ],
          // Web: which location students are checked against
          if (kIsWeb && _serverLocation != null) ..._webLocationStatus(),
          // Shown when today's earlier class was reopened
          if (_resumed) ...[
            const SizedBox(height: 8),
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.blue.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(20),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.history, size: 18, color: Colors.blue),
                  SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      "Resumed today's class - earlier attendance kept",
                      style: TextStyle(color: Colors.blue),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),

          // The QR contains only the qr_token, nothing else.
          Container(
            color: Colors.white,
            padding: const EdgeInsets.all(12),
            child: QrImageView(
              data: _qrToken!,
              version: QrVersions.auto,
              size: 280,
              backgroundColor: Colors.white,
            ),
          ),
          const SizedBox(height: 16),

          // Countdown
          LinearProgressIndicator(value: _secondsLeft / refreshSeconds),
          const SizedBox(height: 8),
          Text(
            _secondsLeft == 0
                ? 'Getting a new QR...'
                : 'New QR in $_secondsLeft seconds',
            style: const TextStyle(fontSize: 16),
          ),

          if (_refreshError != null) ...[
            const SizedBox(height: 8),
            Text(
              'Could not refresh QR: $_refreshError',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.red),
            ),
          ],

          const SizedBox(height: 24),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: ElevatedButton.icon(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: Colors.white,
              ),
              icon: _ending
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.stop),
              label: const Text('End Class'),
              onPressed: _ending ? null : _confirmAndEnd,
            ),
          ),

          // Mark a student without a phone (FR-23)
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            height: 48,
            child: OutlinedButton.icon(
              icon: const Icon(Icons.how_to_reg),
              label: const Text('Mark manually'),
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) => ManualAttendanceScreen(
                    sessionId: _sessionId!,
                    course: widget.course,
                  ),
                ),
              ),
            ),
          ),

          // Live list of students who are marked present (Realtime).
          const SizedBox(height: 24),
          LiveAttendanceList(
            sessionId: _sessionId!,
            courseId: widget.course.id,
          ),
        ],
      ),
    );
  }

  // Web: the location status line(s) under the title.
  List<Widget> _webLocationStatus() {
    final loc = _serverLocation!;
    const phoneHint = 'Open the app on your phone: it locks the class '
        'location by itself (or tap Lock location).';

    Widget small(String text, {Color? color}) => Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(text,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: color ?? Colors.grey)),
        );

    switch (loc.mode) {
      case 'phone':
        return [
          const SizedBox(height: 8),
          _badge(Icons.location_on, Colors.green,
              'Locked from phone (±${loc.accuracy?.round() ?? '?'} m)'),
        ];
      case 'pending':
        final laptop = _laptopSaving
            ? 'Reading the laptop location as a backup...'
            : _laptopProblem != null
                ? '$_laptopProblem. Without the phone, attendance will be '
                    'saved as "location not verified".'
                : loc.laptopAccuracy != null
                    ? 'Laptop backup saved (±${loc.laptopAccuracy!.round()} m)'
                    : null;
        return [
          const SizedBox(height: 8),
          _badge(Icons.phone_android, Colors.orange,
              'Waiting for your phone - backup in ${_mmss(_fallbackSecondsLeft)}'),
          small(phoneHint),
          if (laptop != null)
            small(laptop, color: _laptopProblem != null ? Colors.orange : null),
        ];
      case 'laptop':
        return [
          const SizedBox(height: 8),
          _badge(
              Icons.laptop,
              Colors.blue,
              'Using laptop location (±${loc.accuracy?.round() ?? '?'} m, '
              'radius ${loc.radius ?? '?'} m)'),
          small(phoneHint),
        ];
      case 'unverified':
        return [
          const SizedBox(height: 8),
          _badge(Icons.location_off, Colors.red, 'Location not verified'),
          small('Students can mark without a distance check; their records '
              'are tagged "unverified". $phoneHint'),
        ];
      default: // 'none': no geofence (admin class)
        return [];
    }
  }

  // Small rounded label, e.g. "Locked from phone (±8 m)".
  Widget _badge(IconData icon, Color color, String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: 6),
          Flexible(child: Text(text, style: TextStyle(color: color))),
        ],
      ),
    );
  }

  // GPS off / permission denied / timeout: explain and offer "Try again".
  Widget _buildLocationProblem(LocationProblem problem) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.location_off, size: 60, color: Colors.red),
            const SizedBox(height: 12),
            const Text(
              'Location is needed to start the class',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 8),
            Text(problem.message, textAlign: TextAlign.center),
            const SizedBox(height: 16),
            ElevatedButton.icon(
              icon: const Icon(Icons.refresh),
              label: const Text('Try again'),
              onPressed: _startSession,
            ),
            if (problem.kind == LocationProblemKind.serviceOff)
              TextButton(
                onPressed: _locationService.openLocationSettings,
                child: const Text('Open location settings'),
              ),
            if (problem.kind == LocationProblemKind.deniedForever)
              TextButton(
                onPressed: _locationService.openAppSettings,
                child: const Text('Open app settings'),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Back'),
            ),
          ],
        ),
      ),
    );
  }
}
