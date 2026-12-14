import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/date_format.dart';
import '../../core/pakistan_time.dart';
import '../../core/rpc_error.dart';
import '../../models/course.dart';
import '../../models/profile.dart';
import '../../models/timetable_slot.dart';
import '../../providers/auth_provider.dart';
import '../../services/course_service.dart';
import '../../services/leave_service.dart';
import '../../services/location_service.dart';
import '../../services/session_service.dart';
import '../../services/timetable_service.dart';
import '../../widgets/alerts_button.dart';
import '../../widgets/theme_toggle_button.dart';
import '../../widgets/today_class_card.dart';
import 'attendance_records_screen.dart';
import 'leave_requests_screen.dart';
import 'session_screen.dart';
import 'students_screen.dart';
import 'teacher_announcements_screen.dart';

// Teacher Home:
// - "Today's Classes" from the timetable at the top
// - the teacher's own courses with their weekly schedule below
// "Start Class" is enabled only on the right day, from start_time to
// end_time (Pakistan time). The server checks the same rule in start_session.
// Phone only: a class started from the web waits for its location.
// While the app is open (in the foreground) the phone locks it BY ITSELF
// (checked on open, when the app comes back, and every minute). The card
// also shows "Lock location" to do it by hand (lock_session_location).
class TeacherHome extends StatefulWidget {
  final Profile profile;
  const TeacherHome({super.key, required this.profile});

  @override
  State<TeacherHome> createState() => _TeacherHomeState();
}

class _TeacherHomeState extends State<TeacherHome> with WidgetsBindingObserver {
  final _courseService = CourseService();
  final _timetableService = TimetableService();

  bool _loading = true;
  String? _error;
  List<Course> _courses = [];
  List<TimetableSlot> _slots = []; // this teacher's whole week

  // Re-check the clock every minute so buttons open and close on time.
  Timer? _clockTimer;

  // Phone only: running classes of my courses (course id -> session),
  // to show "Lock location" for a class started from the web.
  final _sessionService = SessionService();
  final _locationService = LocationService();
  Map<String, ActiveSession> _active = {};
  String? _lockingSessionId; // "Lock location" in progress

  // Badge: pending leave requests of my courses.
  final _leaveService = LeaveService();
  int _pendingLeaves = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load(); // also loads the leave badge
    _clockTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
      _loadActive(autoLock: true);
      _loadPendingLeaves();
    });
  }

  // The app came back to the foreground: check at once (a class may have
  // been started on the web meanwhile).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _loadActive(autoLock: true);
      _loadPendingLeaves();
    }
  }

  // The badge is only a hint; the Leave Requests screen shows errors.
  Future<void> _loadPendingLeaves() async {
    try {
      final count = await _leaveService.countPending();
      if (mounted) setState(() => _pendingLeaves = count);
    } catch (e) {
      debugPrint('Could not count leave requests: $e');
    }
  }

  Future<void> _openLeaveRequests() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const LeaveRequestsScreen()),
    );
    _loadPendingLeaves();
  }

  // Phone only. A failure here only hides the "Lock location" button.
  // [autoLock] = true: then lock a waiting class automatically.
  Future<void> _loadActive({bool autoLock = false}) async {
    if (kIsWeb) return;
    try {
      final list = await _sessionService
          .getActiveSessions(_courses.map((c) => c.id).toList());
      if (!mounted) return;
      setState(() => _active = {for (final s in list) s.courseId: s});
    } catch (_) {
      return; // keep the last list
    }
    if (autoLock) _autoLock();
  }

  // Automatic "Lock location": only while the app is in the foreground,
  // one class at a time. If it fails (no permission, weak GPS) nothing is
  // shown; it is tried again next minute and the button still works.
  void _autoLock() {
    if (_lockingSessionId != null) return;
    // null = the app is just starting (it is on screen)
    final state = WidgetsBinding.instance.lifecycleState;
    if (state != null && state != AppLifecycleState.resumed) return;
    for (final session in _active.values) {
      if (session.locationPending) {
        _lockLocation(session, automatic: true);
        return;
      }
    }
  }

  // "Lock location": this phone's location becomes the classroom position
  // of the class running on the web. The server refuses fake GPS and an
  // accuracy worse than 100 m.
  // [automatic] = true: no permission dialog and no error messages.
  Future<void> _lockLocation(ActiveSession session,
      {bool automatic = false}) async {
    setState(() => _lockingSessionId = session.id);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final location = await _locationService.getCurrentLocation(
          askPermission: !automatic);
      final accuracy = await _sessionService.lockLocation(session.id, location);
      messenger.showSnackBar(SnackBar(
        backgroundColor: Colors.green,
        content: Text(automatic
            ? 'Class location locked automatically (±${accuracy.round()} m)'
            : 'Location locked (±${accuracy.round()} m)'),
      ));
    } on LocationProblem catch (problem) {
      if (automatic) {
        debugPrint('Automatic lock skipped: ${problem.message}');
      } else {
        messenger.showSnackBar(SnackBar(content: Text(problem.message)));
      }
    } catch (e) {
      if (automatic) {
        debugPrint('Automatic lock failed: $e');
      } else {
        messenger.showSnackBar(SnackBar(
          backgroundColor: Colors.red,
          content: Text('Could not lock location: ${friendlyError(e)}'),
        ));
      }
    } finally {
      if (mounted) setState(() => _lockingSessionId = null);
      _loadActive(); // refresh the buttons (no new automatic try here)
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _clockTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    _loadPendingLeaves();

    try {
      final courses = await _courseService.getTeacherCourses(widget.profile.id);
      final slots = await _timetableService.getMySlots();
      if (!mounted) return;
      setState(() {
        _courses = courses;
        // Keep only slots of this teacher's own courses.
        _slots = slots
            .where((s) => s.course.teacherId == widget.profile.id)
            .toList();
        _loading = false;
      });
      _loadActive(autoLock: true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(e);
        _loading = false;
      });
    }
  }

  // Slots of one course.
  List<TimetableSlot> _slotsOf(Course course) =>
      _slots.where((s) => s.course.id == course.id).toList();

  // A course can start if one of its slots is open right now.
  bool _canStart(Course course, DateTime now) =>
      _slotsOf(course).any((s) => s.canStartAt(now));

  Future<void> _startClass(Course course) async {
    // When the session screen closes it returns a message (e.g. "Class ended").
    final message = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => SessionScreen(course: course)),
    );

    if (message != null && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
    _loadActive();
  }

  // "Start Class" button + a small line under it ("Opens Monday 08:30").
  // Phone: a class started from the web that waits for its location shows
  // "Lock location" instead.
  Widget _startButton(Course course, DateTime now) {
    final active = _active[course.id];
    if (!kIsWeb && active != null && active.locationPending) {
      final locking = _lockingSessionId == active.id;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.orange,
              foregroundColor: Colors.white,
            ),
            icon: locking
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                        strokeWidth: 2, color: Colors.white))
                : const Icon(Icons.my_location),
            label: const Text('Lock location'),
            onPressed: _lockingSessionId == null
                ? () => _lockLocation(active)
                : null,
          ),
          const SizedBox(height: 4),
          const Text(
            'Running on the web',
            style: TextStyle(fontSize: 12, color: Colors.orange),
          ),
        ],
      );
    }

    final canStart = _canStart(course, now);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        ElevatedButton.icon(
          icon: const Icon(Icons.play_arrow),
          label: const Text('Start Class'),
          // null = disabled
          onPressed: canStart ? () => _startClass(course) : null,
        ),
        const SizedBox(height: 4),
        Text(
          canStart ? 'Open now' : opensText(_slotsOf(course), now),
          style: TextStyle(
            fontSize: 12,
            color: canStart ? Colors.green : Colors.grey.shade700,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('My Courses'),
        actions: [
          const AlertsButton(),
          IconButton(
            icon: Badge(
              isLabelVisible: _pendingLeaves > 0,
              label: Text('$_pendingLeaves'),
              child: const Icon(Icons.event_busy),
            ),
            tooltip: 'Leave Requests',
            onPressed: _openLeaveRequests,
          ),
          IconButton(
            icon: const Icon(Icons.fact_check_outlined),
            tooltip: 'Attendance Records',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) =>
                    AttendanceRecordsScreen(teacherId: widget.profile.id),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.campaign_outlined),
            tooltip: 'Announcements',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => TeacherAnnouncementsScreen(
                  teacherId: widget.profile.id,
                  teacherName: widget.profile.fullName.isEmpty
                      ? widget.profile.email
                      : widget.profile.fullName,
                ),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.people),
            tooltip: 'My Students',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => const StudentsScreen(title: 'My Students'),
              ),
            ),
          ),
          const ThemeToggleButton(),
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Logout',
            onPressed: () => context.read<AuthProvider>().signOut(),
          ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    // 1) Loading
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }

    // 2) Error
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 60, color: Colors.red),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              ElevatedButton(onPressed: _load, child: const Text('Retry')),
            ],
          ),
        ),
      );
    }

    final now = pakistanNow();
    final today = slotsForToday(_slots, now);

    // 3) Today's classes + all courses (pull down to refresh)
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Text(
            "Today's Classes - ${dayName(now.weekday)}",
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          Text(
            'Pakistan time ${formatClock24(now.hour * 60 + now.minute)}',
            style: const TextStyle(color: Colors.grey),
          ),
          const SizedBox(height: 8),
          if (today.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('No classes scheduled today.'),
              ),
            ),
          ...today.map(
            (slot) => TodayClassCard(
              slot: slot,
              now: now,
              action: _startButton(slot.course, now),
            ),
          ),
          const SizedBox(height: 24),
          const Text(
            'My Courses',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          if (_courses.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('No courses are assigned to you yet.'),
              ),
            ),
          ..._courses.map((course) => _buildCourseCard(course, now)),
        ],
      ),
    );
  }

  // One course: name, code, weekly schedule, Start Class.
  Widget _buildCourseCard(Course course, DateTime now) {
    final slots = _slotsOf(course);

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    course.name,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 2),
                  Text('${course.code}  •  ${course.semester}'),
                  const SizedBox(height: 8),
                  // Weekly schedule, e.g. "Mon 08:30 - 11:30"
                  if (slots.isEmpty)
                    const Text('No timetable slots',
                        style: TextStyle(color: Colors.grey)),
                  ...slots.map(
                    (slot) => Row(
                      children: [
                        const Icon(Icons.schedule,
                            size: 16, color: Colors.grey),
                        const SizedBox(width: 4),
                        Text(slot.dayAndTime),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            _startButton(course, now),
          ],
        ),
      ),
    );
  }
}
