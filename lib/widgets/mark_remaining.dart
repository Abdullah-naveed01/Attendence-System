import 'package:flutter/material.dart';

import '../core/date_format.dart';
import '../core/rpc_error.dart';
import '../core/theme.dart';
import '../services/attendance_records_service.dart';
import 'status_chip.dart';

// "Mark all remaining as Present / Absent" for one class day.
// Asks for confirmation, then the server gives every student who is still
// "Not marked" the chosen status (already-marked students are not changed).
// Used by the Attendance Records cards and the day screen.
// Returns true when the server saved it.
Future<bool> confirmMarkRemaining(
  BuildContext context, {
  required String sessionId,
  required DateTime date,
  required int notMarkedCount,
  required String status, // 'present' or 'absent'
}) async {
  final label = statusLabel(status);
  final color = status == 'present' ? AppColors.success : AppColors.danger;

  final yes = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text('Mark all remaining as $label?'),
      content: Text('$notMarkedCount student'
          '${notMarkedCount == 1 ? '' : 's'} not marked on '
          '${formatDate(date)} will be marked $label.\n\n'
          'Students who are already marked are not changed. '
          'You can still change any student later.'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: color),
          onPressed: () => Navigator.pop(context, true),
          child: Text('Mark $label'),
        ),
      ],
    ),
  );
  if (yes != true || !context.mounted) return false;

  final messenger = ScaffoldMessenger.of(context);
  final service = AttendanceRecordsService();
  try {
    final count = status == 'present'
        ? await service.markRemainingPresent(sessionId)
        : await service.markRemainingAbsent(sessionId);
    messenger.showSnackBar(SnackBar(
      backgroundColor: AppColors.success,
      duration: const Duration(seconds: 2),
      content: Text('Saved: $count student${count == 1 ? '' : 's'} '
          'marked $label.'),
    ));
    return true;
  } catch (e) {
    messenger.showSnackBar(SnackBar(
      backgroundColor: AppColors.danger,
      content: Text('Could not save: ${friendlyError(e)}'),
    ));
    return false;
  }
}
