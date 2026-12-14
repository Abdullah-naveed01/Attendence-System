import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/csv.dart';
import '../../core/date_format.dart';
import '../../core/rpc_error.dart';
import '../../core/theme.dart';
import '../../models/attendance_record_models.dart';
import '../../models/course.dart';
import '../../services/attendance_records_service.dart';
import '../../services/live_attendance_service.dart';
import '../../widgets/mark_remaining.dart';
import '../../widgets/state_views.dart';
import '../../widgets/status_chip.dart';

// Teacher: every enrolled student's status on ONE class day.
// Fast marking:
// - one-tap P / L / A / E buttons on every row (current status highlighted)
// - long-press a student -> selection mode: checkboxes, "Select all", and a
//   bottom bar that sets one status for all selected students at once
// - "Mark all remaining as Present / Absent" for the not-marked students
// Tap a student to change the status with a reason. The server never
// deletes attendance: it updates the row or adds a manual one, and saves
// who edited it and when (bulk_set_attendance / edit_attendance).
class AttendanceDayScreen extends StatefulWidget {
  final Course course;
  final ClassDay day;

  const AttendanceDayScreen({
    super.key,
    required this.course,
    required this.day,
  });

  @override
  State<AttendanceDayScreen> createState() => _AttendanceDayScreenState();
}

class _AttendanceDayScreenState extends State<AttendanceDayScreen> {
  final _service = AttendanceRecordsService();

  List<DayRecord> _records = [];
  bool _loading = true;
  String? _error;
  String _search = '';
  String? _savingId; // student being saved (one row)
  bool _bulkSaving = false; // a bulk change is being saved

  // Selection mode (started by a long-press)
  final Set<String> _selected = {};
  bool get _selecting => _selected.isNotEmpty;
  bool get _busy => _savingId != null || _bulkSaving;
  bool get _canEdit => !widget.day.notHeld;

  // Realtime: reload when a student scans or a status changes
  // (inserts AND updates), so this list always matches the live list.
  final _liveService = LiveAttendanceService();
  RealtimeChannel? _channel;

  @override
  void initState() {
    super.initState();
    _load();
    _channel = _liveService.listenCourse(widget.course.id, _load,
        screen: 'records-day');
  }

  @override
  void dispose() {
    if (_channel != null) _liveService.stopListening(_channel!);
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final records =
          await _service.getDayRecords(widget.course.id, widget.day.date);
      if (!mounted) return;
      setState(() {
        _records = records;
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

  List<DayRecord> get _visible {
    final text = _search.trim().toLowerCase();
    if (text.isEmpty) return _records;
    return _records
        .where((r) =>
            r.fullName.toLowerCase().contains(text) ||
            r.email.toLowerCase().contains(text))
        .toList();
  }

  // ---------- Edit one student's status ----------
  Future<void> _edit(DayRecord record) async {
    final result = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _EditStatusDialog(record: record),
    );
    if (result == null || !mounted) return;
    final (newStatus, reason) = result;
    if (newStatus == record.status) return;

    // Confirm before saving
    final yes = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Save change?'),
        content: Text('${record.displayName} on '
            '${formatDate(widget.day.date)}:\n'
            '${statusLabel(record.status)}  ->  ${statusLabel(newStatus)}'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;

    setState(() => _savingId = record.studentId);
    final messenger = ScaffoldMessenger.of(context);
    try {
      await _service.editAttendance(
        sessionId: record.sessionId,
        studentId: record.studentId,
        status: newStatus,
        reason: reason,
      );
      messenger.showSnackBar(SnackBar(
        backgroundColor: AppColors.success,
        content: Text('${record.displayName}: ${statusLabel(newStatus)}'),
      ));
      await _load();
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: AppColors.danger,
        content: Text('Could not save: ${friendlyError(e)}'),
      ));
    } finally {
      if (mounted) setState(() => _savingId = null);
    }
  }

  // ---------- One status for one or many students (one tap) ----------
  // The server saves all of them in one transaction (all or nothing).
  Future<void> _setStatus(List<String> studentIds, String status) async {
    if (studentIds.isEmpty || _busy) return;
    setState(() {
      _bulkSaving = true;
      if (studentIds.length == 1) _savingId = studentIds.first;
    });
    final messenger = ScaffoldMessenger.of(context);
    try {
      final count = await _service.bulkSetAttendance(
        sessionId: widget.day.sessionId,
        studentIds: studentIds,
        status: status,
      );
      await _load(); // refresh the list and the counts right away
      if (mounted) setState(_selected.clear);
      messenger.hideCurrentSnackBar();
      messenger.showSnackBar(SnackBar(
        backgroundColor: AppColors.success,
        duration: const Duration(seconds: 1),
        content: Text(count == 1
            ? 'Saved: ${statusLabel(status)}'
            : 'Saved: $count students ${statusLabel(status)}'),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: AppColors.danger,
        content: Text('Could not save: ${friendlyError(e)}'),
      ));
    } finally {
      if (mounted) {
        setState(() {
          _bulkSaving = false;
          _savingId = null;
        });
      }
    }
  }

  // ---------- "Mark all remaining as Present / Absent" ----------
  Future<void> _markRemaining(String status, int notMarked) async {
    final saved = await confirmMarkRemaining(
      context,
      sessionId: widget.day.sessionId,
      date: widget.day.date,
      notMarkedCount: notMarked,
      status: status,
    );
    if (saved) await _load();
  }

  // ---------- Selection mode ----------
  void _toggle(DayRecord r) {
    setState(() {
      if (!_selected.remove(r.studentId)) _selected.add(r.studentId);
    });
  }

  void _toggleAll(List<DayRecord> visible) {
    setState(() {
      final allSelected = visible.every((r) => _selected.contains(r.studentId));
      if (allSelected) {
        _selected.removeAll(visible.map((r) => r.studentId));
      } else {
        _selected.addAll(visible.map((r) => r.studentId));
      }
    });
  }

  // ---------- Export this day as CSV ----------
  Future<void> _export() async {
    final rows = _records
        .map((r) => [
              formatDate(widget.day.date),
              r.displayName,
              r.email,
              statusLabel(r.status),
              r.method == null ? '' : (r.method == 'qr' ? 'QR' : 'Manual'),
              r.locationUnverified ? 'Unverified' : '',
              r.editedByName ?? '',
              r.editReason ?? '',
            ])
        .toList();
    final csv = toCsv([
      'Date', 'Student', 'Email', 'Status', 'Method', 'Location',
      'Edited by', 'Reason'
    ], rows);
    // The browser may refuse clipboard access (web): show a message
    // instead of an error.
    final messenger = ScaffoldMessenger.of(context);
    try {
      await Clipboard.setData(ClipboardData(text: csv));
      messenger.showSnackBar(const SnackBar(
        content: Text('Copied as CSV. Paste into Excel or Google Sheets.'),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: AppColors.danger,
        content: Text('Could not copy: ${friendlyError(e)}'),
      ));
    }
  }

  @override
  Widget build(BuildContext context) {
    int count(bool Function(String s) test) =>
        _records.where((r) => test(r.status)).length;
    final present = count((s) => s == 'present' || s == 'late');
    final absent = count((s) => s == 'absent');
    final notMarked = count((s) => s == 'not_marked');
    final visible = _loading || _error != null ? <DayRecord>[] : _visible;

    // Back button in selection mode = leave selection mode
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(_selected.clear);
      },
      child: Scaffold(
        appBar: _selecting
            ? _buildSelectionBar(visible)
            : AppBar(
                title: Text(
                    '${widget.course.code} - ${formatDate(widget.day.date)}'),
                actions: [
                  if (_records.isNotEmpty)
                    IconButton(
                      icon: const Icon(Icons.file_download_outlined),
                      tooltip: 'Copy this day as CSV',
                      onPressed: _export,
                    ),
                ],
              ),
        body: _buildBody(present, absent, notMarked),
        bottomNavigationBar: _selecting ? _buildBulkBar() : null,
      ),
    );
  }

  // Top bar while students are selected: count, close, "Select all"
  AppBar _buildSelectionBar(List<DayRecord> visible) {
    final allSelected = visible.isNotEmpty &&
        visible.every((r) => _selected.contains(r.studentId));
    return AppBar(
      leading: IconButton(
        icon: const Icon(Icons.close),
        tooltip: 'Cancel selection',
        onPressed: () => setState(_selected.clear),
      ),
      title: Text('${_selected.length} selected'),
      actions: [
        TextButton.icon(
          icon: Icon(allSelected
              ? Icons.check_box
              : Icons.check_box_outline_blank),
          label: const Text('Select all'),
          onPressed: _bulkSaving ? null : () => _toggleAll(visible),
        ),
      ],
    );
  }

  // Bottom bar in selection mode: one status for all selected students
  Widget _buildBulkBar() {
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.sm),
        child: _bulkSaving
            ? const LinearProgressIndicator()
            : Row(
                children: [
                  for (final s in attendanceStatuses)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        child: FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: statusColor(s),
                            padding: EdgeInsets.zero,
                          ),
                          onPressed: () =>
                              _setStatus(_selected.toList(), s),
                          child: Text(statusLabel(s)),
                        ),
                      ),
                    ),
                ],
              ),
      ),
    );
  }

  Widget _buildBody(int present, int absent, int notMarked) {
    if (_loading) return const LoadingView(message: 'Loading students...');
    if (_error != null) {
      return ErrorState(
        message: _error!,
        onRetry: () {
          setState(() => _loading = true);
          _load();
        },
      );
    }
    if (_records.isEmpty) {
      return const EmptyState(
        icon: Icons.people_outline,
        message: 'No students are enrolled in this course.',
      );
    }

    // Same rule as the card: only after the class ended
    final canMarkRemaining =
        _canEdit && !widget.day.isActive && notMarked > 0 && !_selecting;

    final list = _visible;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
              AppSpacing.md, AppSpacing.md, AppSpacing.md, AppSpacing.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.day.notHeld || widget.day.autoCreated)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                  child: Text(
                    widget.day.notHeld
                        ? 'Class not held: hidden from students and not '
                            'counted. Undo it in Attendance Records to edit.'
                        : 'Class not started – mark manually.',
                    style: const TextStyle(
                        color: Colors.grey, fontWeight: FontWeight.w600),
                  ),
                ),
              Text(
                  'Present $present / ${_records.length}  •  Absent $absent'
                  '${notMarked > 0 ? '  •  Not marked $notMarked' : ''}',
                  style: Theme.of(context).textTheme.titleMedium),
              if (canMarkRemaining)
                Wrap(
                  spacing: 4,
                  children: [
                    TextButton.icon(
                      style: TextButton.styleFrom(
                          foregroundColor: AppColors.success),
                      icon: const Icon(Icons.how_to_reg_outlined),
                      label: const Text('Mark all remaining as Present'),
                      onPressed: _busy
                          ? null
                          : () => _markRemaining('present', notMarked),
                    ),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                          foregroundColor: AppColors.danger),
                      icon: const Icon(Icons.person_off_outlined),
                      label: const Text('Mark all remaining as Absent'),
                      onPressed: _busy
                          ? null
                          : () => _markRemaining('absent', notMarked),
                    ),
                  ],
                ),
              if (_canEdit && !_selecting)
                Text('Tip: long-press a student to select several.',
                    style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: AppSpacing.sm),
              TextField(
                decoration: const InputDecoration(
                  prefixIcon: Icon(Icons.search),
                  hintText: 'Search student',
                  isDense: true,
                ),
                onChanged: (v) => setState(() => _search = v),
              ),
            ],
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _load,
            child: list.isEmpty
                ? ListView(children: const [
                    SizedBox(height: 80),
                    EmptyState(
                      icon: Icons.search_off,
                      message: 'No student matches your search.',
                    ),
                  ])
                : ListView.separated(
                    itemCount: list.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, i) => _buildTile(list[i]),
                  ),
          ),
        ),
      ],
    );
  }

  Widget _buildTile(DayRecord r) {
    final theme = Theme.of(context);
    final saving = _savingId == r.studentId;
    final selected = _selected.contains(r.studentId);

    final details = <String>[
      r.email,
      if (r.method != null) r.method == 'qr' ? 'QR' : 'Manual',
      if (r.editedAt != null)
        'Edited by ${r.editedByName ?? 'teacher'} on '
            '${formatPakistanDateTime(r.editedAt!)}'
            '${(r.editReason ?? '').isEmpty ? '' : ' - ${r.editReason}'}',
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          selected: selected,
          leading: _selecting
              ? Checkbox(value: selected, onChanged: (_) => _toggle(r))
              : null,
          // "unverified" = scanned without a location check
          title: Row(
            children: [
              Flexible(child: Text(r.displayName)),
              if (r.locationUnverified) ...[
                const SizedBox(width: 6),
                const _UnverifiedTag(),
              ],
            ],
          ),
          subtitle: Text(details.join('\n'),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
          isThreeLine: details.length > 2,
          trailing: saving
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2))
              : StatusChip(status: r.status),
          // A class marked "not held" cannot be edited.
          // Selection mode: tap = select / unselect.
          onTap: !_canEdit || _bulkSaving
              ? null
              : _selecting
                  ? () => _toggle(r)
                  : () => _edit(r),
          onLongPress: !_canEdit || _busy ? null : () => _toggle(r),
        ),
        // One-tap status buttons (hidden while selecting)
        if (_canEdit && !_selecting)
          Padding(
            padding: const EdgeInsets.fromLTRB(
                AppSpacing.md, 0, AppSpacing.md, AppSpacing.sm),
            child: Wrap(
              spacing: 6,
              children: [
                for (final s in attendanceStatuses)
                  _QuickStatusButton(
                    status: s,
                    current: r.status == s,
                    onPressed: _busy || r.status == s
                        ? null
                        : () => _setStatus([r.studentId], s),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

// Small orange "unverified" tag: the student's scan was saved without a
// location check (web class without the phone lock, after 3 minutes).
class _UnverifiedTag extends StatelessWidget {
  const _UnverifiedTag();

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Marked without a location check',
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: Colors.orange.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Text(
          'unverified',
          style: TextStyle(fontSize: 11, color: Colors.orange),
        ),
      ),
    );
  }
}

// A small round P / L / A / E button. Filled in the status colour when it
// is the student's current status.
class _QuickStatusButton extends StatelessWidget {
  final String status;
  final bool current;
  final VoidCallback? onPressed;

  const _QuickStatusButton({
    required this.status,
    required this.current,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final color = statusColor(status);
    final letter = statusLabel(status).substring(0, 1); // P, L, A, E
    return Tooltip(
      message: statusLabel(status),
      child: SizedBox(
        width: 40,
        height: 32,
        child: OutlinedButton(
          style: OutlinedButton.styleFrom(
            padding: EdgeInsets.zero,
            foregroundColor: current ? Colors.white : color,
            backgroundColor: current ? color : null,
            // Keep the highlight visible even though the button is disabled
            disabledForegroundColor: current ? Colors.white : null,
            disabledBackgroundColor: current ? color : null,
            side: BorderSide(color: color),
          ),
          onPressed: onPressed,
          child: Text(letter,
              style: const TextStyle(fontWeight: FontWeight.bold)),
        ),
      ),
    );
  }
}

// Pick the new status (+ optional reason). Pops with (status, reason).
class _EditStatusDialog extends StatefulWidget {
  final DayRecord record;
  const _EditStatusDialog({required this.record});

  @override
  State<_EditStatusDialog> createState() => _EditStatusDialogState();
}

class _EditStatusDialogState extends State<_EditStatusDialog> {
  late String _status = attendanceStatuses.contains(widget.record.status)
      ? widget.record.status
      : 'absent';
  final _reason = TextEditingController();

  @override
  void dispose() {
    _reason.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.record.displayName),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            RadioGroup<String>(
              groupValue: _status,
              onChanged: (v) => setState(() => _status = v ?? _status),
              child: Column(
                children: [
                  for (final s in attendanceStatuses)
                    RadioListTile<String>(
                      value: s,
                      contentPadding: EdgeInsets.zero,
                      title: Row(children: [StatusChip(status: s)]),
                    ),
                ],
              ),
            ),
            TextField(
              controller: _reason,
              maxLength: 500,
              decoration: const InputDecoration(
                labelText: 'Reason (optional)',
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, (_status, _reason.text)),
          child: const Text('Next'),
        ),
      ],
    );
  }
}
