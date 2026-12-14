import 'package:flutter/material.dart';

import '../../core/date_format.dart';
import '../../core/pakistan_time.dart';
import '../../core/rpc_error.dart';
import '../../models/course.dart';
import '../../models/leave_request.dart';
import '../../models/timetable_slot.dart';
import '../../services/course_service.dart';
import '../../services/leave_service.dart';
import '../../services/timetable_service.dart';
import '../../widgets/leave_status_chip.dart';

// Student: "Request Leave".
// Top: a form (course, date, reason). Below: my requests with their
// status; a Pending one can be cancelled. The server checks everything
// again (dates, reason length, duplicates).
class LeaveRequestScreen extends StatefulWidget {
  final String studentId;
  const LeaveRequestScreen({super.key, required this.studentId});

  @override
  State<LeaveRequestScreen> createState() => _LeaveRequestScreenState();
}

class _LeaveRequestScreenState extends State<LeaveRequestScreen> {
  // Same limits as the server (submit_leave_request)
  static const _daysBack = 3;
  static const _daysAhead = 14;
  static const _minReason = 10;
  static const _maxReason = 300;

  final _leaveService = LeaveService();
  final _courseService = CourseService();
  final _timetableService = TimetableService();

  final _formKey = GlobalKey<FormState>();
  final _reasonController = TextEditingController();

  bool _loading = true;
  String? _error;
  List<Course> _courses = [];
  List<TimetableSlot> _slots = [];
  List<LeaveRequest> _requests = [];

  String? _courseId;
  DateTime? _date;
  bool _sending = false;
  String? _cancellingId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _reasonController.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final courses = await _courseService.getStudentCourses(widget.studentId);
      final slots = await _timetableService.getMySlots();
      final requests = await _leaveService.getMyRequests();
      if (!mounted) return;
      setState(() {
        _courses = courses;
        _slots = slots;
        _requests = requests;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(e);
        _loading = false;
      });
    }
  }

  Future<void> _reloadRequests() async {
    try {
      final requests = await _leaveService.getMyRequests();
      if (mounted) setState(() => _requests = requests);
    } catch (e) {
      if (mounted) setState(() => _error = friendlyError(e));
    }
  }

  // Today in Pakistan, as a plain date.
  DateTime get _today {
    final pk = pakistanNow();
    return DateTime(pk.year, pk.month, pk.day);
  }

  // A date can be chosen only if the chosen course has a class that weekday.
  bool _isClassDay(DateTime day) =>
      _slots.any((s) => s.course.id == _courseId && s.dayOfWeek == day.weekday);

  Future<void> _pickDate() async {
    final first = _today.subtract(const Duration(days: _daysBack));
    final last = _today.add(const Duration(days: _daysAhead));

    // The picker needs a start date that can be selected.
    DateTime? initial;
    if (_date != null && _isClassDay(_date!)) {
      initial = _date;
    } else {
      for (var d = _today; !d.isAfter(last); d = d.add(const Duration(days: 1))) {
        if (_isClassDay(d)) {
          initial = d;
          break;
        }
      }
      if (initial == null) {
        for (var d = first; d.isBefore(_today); d = d.add(const Duration(days: 1))) {
          if (_isClassDay(d)) initial = d;
        }
      }
    }
    if (initial == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('This course has no class day in the allowed dates.')));
      return;
    }

    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: first,
      lastDate: last,
      selectableDayPredicate: _isClassDay,
      helpText: 'Class days of this course',
    );
    if (picked != null) setState(() => _date = picked);
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (_date == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Please choose a date.')));
      return;
    }

    setState(() => _sending = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await _leaveService.submit(
        courseId: _courseId!,
        date: _date!,
        reason: _reasonController.text,
      );
      _reasonController.clear();
      setState(() => _date = null);
      messenger.showSnackBar(const SnackBar(
        backgroundColor: Colors.green,
        content: Text('Leave request sent. Your teacher will review it.'),
      ));
      await _reloadRequests();
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: Colors.red,
        content: Text(friendlyError(e)),
      ));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _cancel(LeaveRequest request) async {
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Cancel this request?'),
        content: Text('${request.courseCode} on ${formatDate(request.date)}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Cancel request'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;

    setState(() => _cancellingId = request.id);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await _leaveService.cancel(request.id);
      messenger.showSnackBar(
          const SnackBar(content: Text('Leave request cancelled.')));
      await _reloadRequests();
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: Colors.red,
        content: Text(friendlyError(e)),
      ));
    } finally {
      if (mounted) setState(() => _cancellingId = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Request Leave')),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());

    if (_error != null && _courses.isEmpty) {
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

    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _buildForm(),
          const SizedBox(height: 24),
          const Text(
            'My Requests',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 8),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(_error!, style: const TextStyle(color: Colors.red)),
            ),
          if (_requests.isEmpty)
            const Card(
              child: Padding(
                padding: EdgeInsets.all(16),
                child: Text('You have not requested leave yet.'),
              ),
            ),
          ..._requests.map(_requestCard),
        ],
      ),
    );
  }

  Widget _buildForm() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'New request',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: _courseId,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'Course'),
                items: _courses
                    .map((c) => DropdownMenuItem(
                          value: c.id,
                          child: Text('${c.code} - ${c.name}',
                              overflow: TextOverflow.ellipsis),
                        ))
                    .toList(),
                validator: (value) =>
                    value == null ? 'Please choose a course.' : null,
                onChanged: (value) => setState(() {
                  _courseId = value;
                  // a date of the old course may not be a class day here
                  if (_date != null && !_isClassDay(_date!)) _date = null;
                }),
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                icon: const Icon(Icons.event),
                label: Text(_date == null ? 'Choose date' : formatDate(_date!)),
                onPressed: _courseId == null ? null : _pickDate,
              ),
              const SizedBox(height: 4),
              Text(
                'From $_daysBack days ago up to $_daysAhead days ahead, '
                'only on class days of the course.',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _reasonController,
                maxLength: _maxReason,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Reason',
                  hintText: 'Why do you need leave?',
                ),
                validator: (value) {
                  final length = (value ?? '').trim().length;
                  if (length < _minReason) {
                    return 'Write at least $_minReason characters.';
                  }
                  if (length > _maxReason) {
                    return 'At most $_maxReason characters.';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 8),
              ElevatedButton.icon(
                icon: _sending
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.send),
                label: const Text('Send request'),
                onPressed: _sending ? null : _submit,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _requestCard(LeaveRequest request) {
    final comment = (request.teacherComment ?? '').trim();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${request.courseCode} - ${formatDate(request.date)}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
                LeaveStatusChip(status: request.status),
              ],
            ),
            const SizedBox(height: 6),
            Text(request.reason),
            if (request.reviewedAt != null) ...[
              const SizedBox(height: 6),
              Text(
                '${request.statusLabel} by ${request.reviewedByName ?? 'teacher'}, '
                '${formatPakistanDateTime(request.reviewedAt!)}',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            ],
            if (comment.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text('Comment: $comment',
                  style: const TextStyle(fontStyle: FontStyle.italic)),
            ],
            if (request.isPending)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: _cancellingId == request.id
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.close),
                  label: const Text('Cancel'),
                  onPressed:
                      _cancellingId == null ? () => _cancel(request) : null,
                ),
              ),
          ],
        ),
      ),
    );
  }
}
