import 'package:flutter/foundation.dart';

import '../core/rpc_error.dart';
import '../core/supabase_client.dart';
import '../models/attendance_record_models.dart';

// Teacher / admin: day-based attendance records of a course.
// Every function on the server checks that the caller is the course's
// teacher or an admin (sql/attendance_records.sql).
class AttendanceRecordsService {
  // All class dates of a course, newest first, with "Present X / Y".
  // First asks the server to create the cards for today's classes that
  // ended without being started (the cron job also does this every
  // 15 minutes, so a failure here is not fatal).
  Future<List<ClassDay>> getClassDays(String courseId) async {
    try {
      await supabase.rpc('check_auto_sessions');
    } catch (e) {
      debugPrint('check_auto_sessions failed: $e');
    }
    final rows = await supabase.rpc('get_course_class_days',
        params: {'p_course_id': courseId}) as List;
    return rows
        .map((r) => ClassDay.fromMap(Map<String, dynamic>.from(r)))
        .toList();
  }

  // Every enrolled student's status on one class day.
  Future<List<DayRecord>> getDayRecords(String courseId, DateTime date) async {
    final rows = await supabase.rpc('get_course_day_records', params: {
      'p_course_id': courseId,
      'p_class_date': _dateText(date),
    }) as List;
    return rows
        .map((r) => DayRecord.fromMap(Map<String, dynamic>.from(r)))
        .toList();
  }

  // Changes one student's status for one class day. The server updates
  // the existing row (never deletes) or adds a manual row, and records
  // who edited, when, and the reason.
  Future<void> editAttendance({
    required String sessionId,
    required String studentId,
    required String status,
    String? reason,
  }) async {
    final data = await supabase.rpc('edit_attendance', params: {
      'p_session_id': sessionId,
      'p_student_id': studentId,
      'p_status': status,
      'p_reason': reason,
    });
    _check(data);
  }

  // One status for many students of one class day, in one server
  // transaction (same rules as editAttendance; all or nothing).
  // Returns how many students were saved.
  Future<int> bulkSetAttendance({
    required String sessionId,
    required List<String> studentIds,
    required String status,
  }) async {
    final data = await supabase.rpc('bulk_set_attendance', params: {
      'p_session_id': sessionId,
      'p_student_ids': studentIds,
      'p_status': status,
    });
    _check(data);
    return _count(data);
  }

  // Every student still "Not marked" on that class day becomes Absent.
  // Returns how many students were marked absent.
  Future<int> markRemainingAbsent(String sessionId) async {
    final data = await supabase
        .rpc('mark_remaining_absent', params: {'p_session_id': sessionId});
    _check(data);
    return _count(data);
  }

  // Same, but the not-marked students become Present.
  Future<int> markRemainingPresent(String sessionId) async {
    final data = await supabase
        .rpc('mark_remaining_present', params: {'p_session_id': sessionId});
    _check(data);
    return _count(data);
  }

  static int _count(Object? data) => ((data as Map)['count'] as num? ?? 0).toInt();

  // "Class not held" on an auto card (or undo it). The class is then
  // hidden from students and not counted. Nothing is deleted.
  Future<void> setNotHeld(String sessionId, bool notHeld) async {
    final data = await supabase.rpc('set_class_not_held', params: {
      'p_session_id': sessionId,
      'p_not_held': notHeld,
    });
    _check(data);
  }

  // The server answers {ok, code}; throw its code when ok is not true.
  static void _check(Object? data) {
    if (data is Map && data['ok'] == true) return;
    throw RpcException(
        (data is Map ? data['code'] : null)?.toString() ?? 'SERVER_ERROR');
  }

  // 2026-11-24 (the format the server expects for a date)
  static String _dateText(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}
