import '../core/rpc_error.dart';
import '../core/supabase_client.dart';
import '../models/leave_request.dart';

// Leave requests. Every call is an RPC (sql/leave_requests.sql): the
// server checks who the caller is, the dates, the reason and duplicates,
// and on approval sets the attendance to Excused (never over Present/Late).
class LeaveService {
  // ---------- Student ----------

  // My requests, newest first.
  Future<List<LeaveRequest>> getMyRequests() async {
    final rows = await supabase.rpc('get_my_leave_requests') as List;
    return rows
        .map((r) => LeaveRequest.fromMap(Map<String, dynamic>.from(r)))
        .toList();
  }

  // Sends a new request (status Pending).
  Future<void> submit({
    required String courseId,
    required DateTime date,
    required String reason,
  }) async {
    final data = await supabase.rpc('submit_leave_request', params: {
      'p_course_id': courseId,
      'p_date': dateText(date),
      'p_reason': reason.trim(),
    });
    _check(data);
  }

  // Cancels one of my Pending requests.
  Future<void> cancel(String requestId) async {
    final data = await supabase
        .rpc('cancel_leave_request', params: {'p_request_id': requestId});
    _check(data);
  }

  // ---------- Teacher / admin ----------

  // Requests of my courses (admin: all), Pending first.
  Future<List<LeaveRequest>> getRequests() async {
    final rows = await supabase.rpc('get_leave_requests') as List;
    return rows
        .map((r) => LeaveRequest.fromMap(Map<String, dynamic>.from(r)))
        .toList();
  }

  // Number of Pending requests of my courses (Teacher Home badge).
  Future<int> countPending() async {
    final data = await supabase.rpc('count_pending_leave_requests');
    return (data as num? ?? 0).toInt();
  }

  // Approves or rejects. Returns the message to show the teacher.
  Future<String> review({
    required String requestId,
    required bool approve,
    String? comment,
  }) async {
    final data = await supabase.rpc('review_leave_request', params: {
      'p_request_id': requestId,
      'p_approve': approve,
      'p_comment': comment,
    });
    _check(data);
    if (!approve) return 'Leave request rejected.';
    final map = data as Map;
    return approvedMessage(
        (map['attendance'] ?? '').toString(), map['current_status']?.toString());
  }

  // ---------- Helpers ----------

  // What happened to the attendance after an approval.
  static String approvedMessage(String attendance, String? currentStatus) {
    switch (attendance) {
      case 'CREATED':
      case 'UPDATED':
        return 'Approved. The attendance for that day is now Excused.';
      case 'KEPT':
        return 'Approved. The student is already '
            '${currentStatus ?? 'marked'} that day, so the attendance '
            'was not changed.';
      case 'WAITING':
        return 'Approved. It will be marked Excused when the class takes place.';
      case 'CLASS_NOT_HELD':
        return 'Approved. That class is marked "Class not held", '
            'so the attendance was not changed.';
      case 'NOT_ENROLLED':
        return 'Approved, but the student is no longer enrolled in this course.';
      default:
        return 'Leave request approved.';
    }
  }

  // Messages for the leave codes (some codes, like NOT_PENDING, mean
  // something else in other screens, so they are explained here).
  static String message(String code) {
    switch (code) {
      case 'INVALID_DATE':
        return 'Choose a date from 3 days ago up to 14 days ahead.';
      case 'INVALID_REASON':
        return 'The reason must be 10 to 300 characters long.';
      case 'NO_CLASS_ON_DATE':
        return 'This course has no class on that date.';
      case 'DUPLICATE':
        return 'You already have a pending or approved request for this '
            'course on that date.';
      case 'NOT_STUDENT':
        return 'Only students can request leave.';
      case 'NOT_ENROLLED':
        return 'You are not enrolled in this course.';
      case 'NOT_PENDING':
        return 'This request has already been reviewed or cancelled.';
      case 'INVALID_COMMENT':
        return 'The comment can be at most 300 characters long.';
      case 'NOT_FOUND':
        return 'This request no longer exists.';
      default:
        return rpcMessage(code);
    }
  }

  // The server answers {ok, code}; throw a clear message when ok is not true.
  static void _check(Object? data) {
    if (data is Map && data['ok'] == true) return;
    final code =
        (data is Map ? data['code'] : null)?.toString() ?? 'SERVER_ERROR';
    throw RpcException(code, message(code));
  }

  // 2026-12-16 (the format the server expects for a date)
  static String dateText(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}
