import 'package:flutter/material.dart';

import '../models/leave_request.dart';

// A small colored pill for a leave request: Pending (orange),
// Approved (green), Rejected (red), Cancelled (grey).
class LeaveStatusChip extends StatelessWidget {
  final String status;
  const LeaveStatusChip({super.key, required this.status});

  @override
  Widget build(BuildContext context) {
    final color = leaveStatusColor(status);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withValues(alpha: 0.5)),
      ),
      child: Text(
        leaveStatusLabel(status),
        style: TextStyle(color: color, fontWeight: FontWeight.w600),
      ),
    );
  }
}
