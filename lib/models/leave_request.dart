import 'package:flutter/material.dart';

import '../core/theme.dart';

// One leave request: a student asks to be excused from one course on one
// date. The teacher of that course (or the admin) approves or rejects it.
// Rows come from the RPCs get_my_leave_requests() (student) and
// get_leave_requests() (teacher / admin); the student fields are only
// filled for the teacher / admin list.
class LeaveRequest {
  final String id;
  final String courseId;
  final String courseCode;
  final String courseName;
  final DateTime date; // the day of the leave (date only)
  final String reason;
  final String status; // pending / approved / rejected / cancelled
  final String? teacherComment;
  final String? reviewedByName;
  final DateTime? reviewedAt;
  final DateTime createdAt;

  // Teacher / admin list only
  final String? studentId;
  final String? studentName;
  final String? studentEmail;

  LeaveRequest({
    required this.id,
    required this.courseId,
    required this.courseCode,
    required this.courseName,
    required this.date,
    required this.reason,
    required this.status,
    required this.createdAt,
    this.teacherComment,
    this.reviewedByName,
    this.reviewedAt,
    this.studentId,
    this.studentName,
    this.studentEmail,
  });

  factory LeaveRequest.fromMap(Map<String, dynamic> map) {
    return LeaveRequest(
      id: map['id'] as String,
      courseId: map['course_id'] as String,
      courseCode: (map['course_code'] ?? '').toString(),
      courseName: (map['course_name'] ?? '').toString(),
      // "2026-12-16" -> a plain date (no time zone shift)
      date: DateTime.parse(map['leave_date'].toString()),
      reason: (map['reason'] ?? '').toString(),
      status: (map['status'] ?? 'pending').toString(),
      teacherComment: map['teacher_comment'] as String?,
      reviewedByName: map['reviewed_by_name'] as String?,
      reviewedAt: map['reviewed_at'] == null
          ? null
          : DateTime.parse(map['reviewed_at'].toString()),
      createdAt: DateTime.parse(map['created_at'].toString()),
      studentId: map['student_id'] as String?,
      studentName: map['student_name'] as String?,
      studentEmail: map['student_email'] as String?,
    );
  }

  bool get isPending => status == 'pending';

  // "Pending", "Approved", "Rejected", "Cancelled"
  String get statusLabel => leaveStatusLabel(status);

  Color get statusColor => leaveStatusColor(status);

  // The student's name for the teacher list (email if no name).
  String get studentDisplayName {
    final name = (studentName ?? '').trim();
    return name.isEmpty ? (studentEmail ?? '') : name;
  }
}

String leaveStatusLabel(String status) {
  switch (status) {
    case 'approved':
      return 'Approved';
    case 'rejected':
      return 'Rejected';
    case 'cancelled':
      return 'Cancelled';
    default:
      return 'Pending';
  }
}

Color leaveStatusColor(String status) {
  switch (status) {
    case 'approved':
      return AppColors.success;
    case 'rejected':
      return AppColors.danger;
    case 'cancelled':
      return Colors.grey;
    default:
      return AppColors.warning;
  }
}
