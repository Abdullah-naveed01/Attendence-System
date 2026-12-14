import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/rpc_error.dart';
import '../core/supabase_client.dart';
import 'location_service.dart';

// Result of start_session: the session id, the first QR token, and
// whether today's earlier class was reopened (resumed) instead of new.
class StartedSession {
  final String sessionId;
  final String qrToken;
  final bool resumed;
  StartedSession(this.sessionId, this.qrToken, {this.resumed = false});
}

// How students of a running class are checked right now
// (get_session_location; the server decides, sql/web_location_fallback.sql).
//   phone      - centre from the teacher's phone, course radius
//   pending    - web class, waiting for the phone (first 3 minutes)
//   laptop     - fallback: centre from the laptop, radius = course radius
//                + laptop accuracy
//   unverified - fallback: no usable centre, no distance check
//   none       - no geofence (admin class)
class SessionLocation {
  final String mode;
  final double? accuracy; // metres, of the centre (phone / laptop)
  final int? radius; // metres (phone / laptop)
  final double? laptopAccuracy; // the laptop backup, if saved
  final int? fallbackInSeconds; // pending only

  SessionLocation({
    required this.mode,
    this.accuracy,
    this.radius,
    this.laptopAccuracy,
    this.fallbackInSeconds,
  });

  factory SessionLocation.fromMap(Map<String, dynamic> map) => SessionLocation(
        mode: (map['mode'] ?? 'none').toString(),
        accuracy: (map['accuracy_m'] as num?)?.toDouble(),
        radius: (map['radius_m'] as num?)?.toInt(),
        laptopAccuracy: (map['laptop_accuracy_m'] as num?)?.toDouble(),
        fallbackInSeconds: (map['fallback_in_s'] as num?)?.toInt(),
      );
}

// A running class of one of the teacher's courses (Teacher Home).
// locationPending = started from the web, the phone has not locked it yet.
class ActiveSession {
  final String id;
  final String courseId;
  final bool locationPending;
  ActiveSession(this.id, this.courseId, this.locationPending);
}

// All server calls (RPCs) for a class session.
// The server does all the checking; the app only calls and shows the result.
class SessionService {
  // Start a class. The server creates a session and the first QR token.
  // [location] = the teacher's position (geofencing). The phone app always
  // sends it and the server checks it (LOCATION_REQUIRED /
  // LOCATION_INACCURATE). null (web app) = the class starts "location
  // pending" until the teacher's phone locks it (automatically or with
  // "Lock location"); after 3 minutes the server falls back to the laptop
  // backup or "location not verified".
  Future<StartedSession> startSession(String courseId,
      {LocationFix? location}) async {
    final data = await _callRpc('start_session', {
      'p_course_id': courseId,
      'p_lat': location?.lat,
      'p_lng': location?.lng,
      'p_accuracy': location?.accuracy,
    });
    // Response: {ok, code: 'STARTED', session_id, token, expires_at, resumed}
    // resumed = true when today's earlier class of this course was reopened
    // (sql/session_resume_same_day.sql). Missing = a new class.
    return StartedSession(
      _readString(data, 'session_id', 'start_session'),
      _readToken(data, 'start_session'),
      resumed: data['resumed'] == true,
    );
  }

  // Get a new QR token (the teacher screen calls this every 30 seconds).
  Future<String> refreshQrToken(String sessionId) async {
    final data =
        await _callRpc('refresh_qr_token', {'p_session_id': sessionId});
    return _readToken(data, 'refresh_qr_token');
  }

  // End the class.
  Future<void> endSession(String sessionId) async {
    await _callRpc('end_session', {'p_session_id': sessionId});
  }

  // ---------- Location lock (class started from the web) ----------

  // The teacher's PHONE saves its location as the geofence centre of a
  // running class. The server refuses fake GPS (MOCK_LOCATION) and an
  // accuracy worse than 100 m (LOCATION_INACCURATE). Then it tells the
  // web screen (Realtime) so it updates by itself.
  Future<double> lockLocation(String sessionId, LocationFix location) async {
    final data = await _callRpc('lock_session_location', {
      'p_session_id': sessionId,
      'p_lat': location.lat,
      'p_lng': location.lng,
      'p_accuracy': location.accuracy,
      'p_is_mock': location.isMocked,
    });
    await _sendLockedSignal(sessionId);
    return (data['accuracy'] as num? ?? location.accuracy).toDouble();
  }

  // Web only: saves the laptop's browser location as a BACKUP for a class
  // that waits for the phone. The server uses it only if the phone has
  // not locked the class after 3 minutes, and only if it is 500 m or
  // better (sql/web_location_fallback.sql).
  Future<void> saveLaptopLocation(
      String sessionId, LocationFix location) async {
    await _callRpc('save_laptop_location', {
      'p_session_id': sessionId,
      'p_lat': location.lat,
      'p_lng': location.lng,
      'p_accuracy': location.accuracy,
    });
  }

  // How the students of this class are checked right now.
  Future<SessionLocation> getLocation(String sessionId) async {
    final data =
        await _callRpc('get_session_location', {'p_session_id': sessionId});
    return SessionLocation.fromMap(data);
  }

  // Running classes of these courses (RLS: only the teacher's own).
  Future<List<ActiveSession>> getActiveSessions(List<String> courseIds) async {
    if (courseIds.isEmpty) return [];
    final rows = await supabase
        .from('sessions')
        .select('id, course_id, location_pending')
        .eq('is_active', true)
        .inFilter('course_id', courseIds);
    return rows
        .map((r) => ActiveSession(r['id'].toString(),
            r['course_id'].toString(), r['location_pending'] == true))
        .toList();
  }

  // Realtime broadcast "the location of this class was locked".
  // It carries no data: the web screen reads the real state from the
  // server when it hears it (so a fake message changes nothing).
  // Not saved anywhere; nothing in the database is published.
  static String _lockChannel(String sessionId) => 'session-location-$sessionId';

  Future<void> _sendLockedSignal(String sessionId) async {
    final channel = supabase.channel(_lockChannel(sessionId));
    try {
      await channel.sendBroadcastMessage(
          event: 'locked', payload: <String, dynamic>{});
    } catch (_) {
      // Not important: the web screen also re-checks every 30 seconds.
    } finally {
      await supabase.removeChannel(channel);
    }
  }

  // Web session screen: calls onLocked when the phone locks the location.
  RealtimeChannel listenForLock(String sessionId, void Function() onLocked) {
    return supabase
        .channel(_lockChannel(sessionId))
        .onBroadcast(event: 'locked', callback: (_) => onLocked())
        .subscribe();
  }

  Future<void> stopListening(RealtimeChannel channel) =>
      supabase.removeChannel(channel);

  // Every RPC returns JSON like {ok, code, ...}.
  // If ok is not true, we throw an RpcException with the server's code.
  Future<Map<String, dynamic>> _callRpc(
    String functionName,
    Map<String, dynamic> params,
  ) async {
    final result = await supabase.rpc(functionName, params: params);

    if (result is! Map) {
      throw FormatException(
          '$functionName returned an unexpected response: $result');
    }
    final data = Map<String, dynamic>.from(result);

    if (data['ok'] != true) {
      throw RpcException((data['code'] ?? 'UNKNOWN').toString());
    }
    return data;
  }

  // The server sends the QR token under the key "token".
  // "qr_token" is accepted as a fallback in case a function uses that name.
  String _readToken(Map<String, dynamic> data, String function) {
    if (data['token'] != null) return data['token'].toString();
    return _readString(data, 'qr_token', function);
  }

  // Reads a required text field from an RPC response.
  // If it is missing, the error shows the full response so we can fix it.
  String _readString(Map<String, dynamic> data, String key, String function) {
    final value = data[key];
    if (value == null) {
      throw FormatException('$function response has no "$key": $data');
    }
    return value.toString();
  }
}
