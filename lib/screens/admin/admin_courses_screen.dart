import 'package:flutter/material.dart';

import '../../core/rpc_error.dart';
import '../../models/course.dart';
import '../../services/course_service.dart';
import '../../widgets/state_views.dart';

// Admin: every course with its geofence radius (how far a student may be
// from the teacher, 50-300 m). Tap a course to change the radius.
// Nothing else about a course is changed here.
class AdminCoursesScreen extends StatefulWidget {
  const AdminCoursesScreen({super.key});

  @override
  State<AdminCoursesScreen> createState() => _AdminCoursesScreenState();
}

class _AdminCoursesScreenState extends State<AdminCoursesScreen> {
  final _service = CourseService();

  List<Course> _courses = [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final courses = await _service.getAllCourses();
      if (!mounted) return;
      setState(() {
        _courses = courses;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = friendlyError(e);
      });
    }
  }

  Future<void> _editRadius(Course course) async {
    final newRadius = await showDialog<int>(
      context: context,
      builder: (_) => _RadiusDialog(course: course),
    );
    if (newRadius == null || newRadius == course.geofenceRadiusM || !mounted) {
      return;
    }

    final messenger = ScaffoldMessenger.of(context);
    try {
      await _service.updateGeofenceRadius(course.id, newRadius);
      messenger.showSnackBar(SnackBar(
        content: Text('${course.code}: radius set to $newRadius m'),
      ));
      await _load();
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: Colors.red,
        content: Text('Could not save: ${friendlyError(e)}'),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Courses')),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) return const LoadingView(message: 'Loading courses...');
    if (_error != null) {
      return ErrorState(
        message: _error!,
        onRetry: () {
          setState(() => _loading = true);
          _load();
        },
      );
    }
    if (_courses.isEmpty) {
      return const EmptyState(
        icon: Icons.menu_book_outlined,
        message: 'There are no courses yet.',
      );
    }

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView.separated(
        itemCount: _courses.length,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (_, i) {
          final course = _courses[i];
          return ListTile(
            leading: const Icon(Icons.location_on_outlined),
            title: Text('${course.code}  ${course.name}'),
            subtitle: Text('Classroom radius: ${course.geofenceRadiusM} m'),
            trailing: const Icon(Icons.edit_outlined),
            onTap: () => _editRadius(course),
          );
        },
      ),
    );
  }
}

// Slider from 50 to 300 m in steps of 10. Pops with the chosen radius.
class _RadiusDialog extends StatefulWidget {
  final Course course;
  const _RadiusDialog({required this.course});

  @override
  State<_RadiusDialog> createState() => _RadiusDialogState();
}

class _RadiusDialogState extends State<_RadiusDialog> {
  static const int minRadius = 50;
  static const int maxRadius = 300;

  late double _radius =
      widget.course.geofenceRadiusM.clamp(minRadius, maxRadius).toDouble();

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.course.code),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Text('A student can mark attendance only within this '
              'distance of the teacher.'),
          const SizedBox(height: 16),
          Text('${_radius.round()} m',
              style:
                  const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
          Slider(
            value: _radius,
            min: minRadius.toDouble(),
            max: maxRadius.toDouble(),
            divisions: (maxRadius - minRadius) ~/ 10,
            label: '${_radius.round()} m',
            onChanged: (v) => setState(() => _radius = v),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _radius.round()),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
