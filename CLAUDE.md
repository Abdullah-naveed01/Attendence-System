# Smart Attendance System (Flutter + Supabase)

## Project
Semester project (App Development), 1 month, beginner developer.
Android-only Flutter app. QR attendance with device binding and audit log.
Explain things simply, in professional English only (no Roman Urdu) —
in replies, app UI text, and code comments.

## Fixed decisions (do not change)
- Flutter (Dart), Android only. No web/iOS/desktop work.
- Backend is Supabase ONLY (Auth + PostgreSQL + RLS + RPC + Realtime).
  No Node/Express/MongoDB/Firebase.
- Only the anon key in the app. NEVER the service_role key.
- All attendance verification happens on the server (RPC), never in the app.
- One app, 3 roles from profiles.role: admin, teacher, student.

## Backend status: ALREADY DONE in Supabase
Do NOT recreate or change the database without asking me first.

Supabase URL: https://roqofpqikwjhrdviicio.supabase.co
(anon key goes in lib/main.dart, I add it myself)

Tables:
- profiles(id, full_name, email, role 'admin'|'teacher'|'student', device_id unique)
- courses(id, name, code, semester, teacher_id)
- enrollments(id, student_id, course_id)  UNIQUE(student_id, course_id)
- sessions(id, course_id, started_at, ended_at, is_active, qr_token,
  qr_expires_at, qr_prev_token, qr_prev_expires_at)
- attendance(id, session_id, student_id, course_id, device_id,
  method 'qr'|'manual', marked_at,
  status 'present'|'late'|'absent'|'excused', edited_by, edited_at, edit_reason)
  UNIQUE(session_id, student_id): ONE row per student per session.
  Partial unique index attendance_one_present_per_device ON (session_id,
  device_id) WHERE status IN ('present','late'): one phone can be PRESENT
  for only one student per session. Absent/excused rows keep their
  device_id (evidence) but do not block the phone. (Replaced the old
  UNIQUE(session_id, device_id); sql/proxy_absent_device_fix.sql.)
  Latest action wins: teacher sets absent -> row kept as 'absent'; a later
  valid scan updates the SAME row to 'present'; never a second row.
- audit_logs(id, event_type, severity 'low'|'high', session_id, course_id,
  account_id, device_owner_id, device_id, details, is_read, created_at)

- timetable(id, course_id, day_of_week 1=Mon..7=Sun, start_time, end_time)
  UNIQUE(course_id, day_of_week, start_time). Times are Pakistan time.
  Created/filled by sql/teachers_timetable_lock.sql (already run; that file
  is now outdated and must not be run again).
  Read: admin / course teacher / enrolled student. Write: admin.
  Each lab is its own course (own Start Class + own attendance):
  CS-301/CS-301L ashfaq@test.com, CS-303/CS-303L riaz@test.com,
  CS-304 shahid@test.com, CS-304L adil@test.com, CS-305 sarah@test.com,
  CS-306 maira@test.com, CS-307/CS-307L areeba@test.com (passwords Test@1234).
  There are exactly 10 courses, all on the timetable. CS-302 and
  teacher@test.com no longer exist.
  Labs split by sql/split_labs.sql.

- Not marked + auto cards (sql/not_marked_and_auto_sessions.sql,
  test: sql/test_not_marked_and_auto_sessions.sql, already run):
  - No attendance row for a class day = status 'not_marked' (grey "Not
    marked"), never 'absent' (view student_daily_attendance). Nothing
    inserts absent rows automatically (end_session / end_old_sessions /
    cron only update sessions).
  - Percentage = (present + late + excused) / (present + late + absent +
    excused). Not marked is not counted; shown separately
    (not_marked_count in get_my_attendance_summary / get_course_class_days).
  - edit_attendance: a not-marked student gets a NEW manual row with any
    status (also 'absent'; the old NO_CHANGE is gone).
  - mark_remaining_absent(p_session_id): all still-not-marked students of
    that course-day -> absent rows (teacher/admin, only after the class
    ended, else SESSION_IS_ACTIVE). A later scan still wins.
  - sessions.auto_created / sessions.not_held (boolean, default false).
    create_auto_sessions(p_now) (internal, like end_old_sessions): for
    TODAY only, a course whose last slot has ended and has no session
    today gets an ended session, no QR, auto_created = true. pg_cron job
    "create-auto-sessions" every 15 min; the app calls
    check_auto_sessions() when Attendance Records opens. Card label:
    "Class not started – mark manually".
  - start_session returns CLASS_CLOSED if today's session is an auto
    card, so it never gets a QR (mark_attendance unchanged).
  - set_class_not_held(p_session_id, p_not_held): only auto cards; hidden
    from students, not counted, edits refused (CLASS_NOT_HELD). Undoable,
    never deleted.
  - get_my_course_history now also returns status.

- announcements(id, course_id, teacher_id, title 1-120 chars,
  message 1-2000 chars, created_at, expires_at = created_at + 7 days)
  (sql/announcements.sql). Teacher: post / edit / delete only for own
  courses. Student: reads only enrolled courses and only before expires_at
  (RPC get_my_announcements). Admin: reads all. Realtime enabled.
  The optional daily cleanup job (PART 2 of that file) is NOT installed:
  expired rows stay in the table but are hidden from students.

Edge Function manage-teacher (supabase/functions/manage-teacher/index.ts):
admin-only (uses service_role on the server only). Actions: create / remove
teacher, add_student, enroll_all, delete_student.
Deployed in Supabase under the name "rapid-task" (dashboard random name).
App calls it through lib/core/admin_function.dart (callAdminFunction).
Needs sql/admin_teachers.sql (courses.teacher_id nullable) and
sql/admin_students.sql (admin_delete_student, callable only by service_role).
Removing a teacher unassigns courses, keeps attendance.
All students are in one class: add_student / enroll_all enroll a student in
every course that has a timetable slot ("class courses").

Attendance is never deleted, with ONE exception: permanently deleting a
student (admin, delete_student) deletes that student's attendance,
enrollments, profile and login account in one transaction. audit_logs rows
are kept (account columns become NULL via ON DELETE SET NULL).

Time lock: start_session returns {ok:false, code:'NOT_SCHEDULED'}
unless Asia/Karachi time is inside a timetable slot (start_time <= now < end_time);
admin always allowed. The check is inside start_session itself (there is no
separate start_session_core function). App mirrors the rule with pakistanNow()
(UTC+5) in lib/core/pakistan_time.dart.

One session per course per day (Asia/Karachi date), never into another day
(sql/session_one_day_only.sql):
- start_session first calls end_old_sessions(course): an ACTIVE session from
  an earlier day is ended (ended_at = its slot end, or the last second of
  that day if it had no slot). Then: same day -> today's session is resumed
  (resumed = true, attendance kept); new day -> a NEW session (empty).
- mark_attendance accepts only a QR whose session started TODAY (else
  INVALID_QR).
- pg_cron job "end-active-sessions-daily" runs at 23:59 Pakistan time
  (cron '59 18 * * *', pg_cron uses UTC) and calls
  end_old_sessions(null, true) to end every session still active.
- end_old_sessions(p_course_id, p_include_today) is internal: anon /
  authenticated cannot execute it.

Geofencing (sql/geofencing.sql, test: sql/test_geofencing.sql):
- Columns: sessions.teacher_lat / teacher_lng / teacher_accuracy,
  courses.geofence_radius_m (default 100, CHECK 50-300),
  attendance.distance_m (student's distance; null = no geofence).
- start_session saves the teacher's location (new, running or resumed
  session); without a location (admin / web) the saved one is kept.
- Web start (sql/web_start_no_geofence.sql, test
  sql/test_web_start_no_geofence.sql): a teacher who sends NO location at
  all (p_lat, p_lng, p_accuracy all null) may start the class; the session
  has no teacher location, so the geofence (and the fake GPS check, which
  is part of it) is skipped, like an admin session. The web app
  (kIsWeb in session_screen) sends none and shows "Started from web –
  location check off". A partial / bad location is still refused. The
  server cannot tell web from phone: "phone = location required" is
  enforced by the phone app. Such sessions have teacher_lat = null.
- mark_attendance: all old checks first (QR/today, enrolled, already
  marked, proxy checks), then - only if the session has a teacher
  location - MOCK_LOCATION (HIGH alert), LOCATION_REQUIRED,
  LOCATION_INACCURATE (> 100 m), OUT_OF_RANGE (distance > course radius,
  LOW alert with distance_m / radius_m / accuracy_m in details). The
  distance is calculated on the server: geo_distance_m() (haversine,
  internal, app cannot call it). No teacher location (admin session) ->
  geofence skipped.
- Exactly ONE version of start_session and mark_attendance (the old
  1-argument / 2-argument versions were dropped).
- App: lib/services/location_service.dart (geolocator, high accuracy,
  10 s timeout; fake GPS = geolocator Position.isMocked). Teacher Start
  Class needs a location ("Location locked (±X m)" badge, "Try again" on
  GPS off / permission denied). Admin > Courses edits the radius.

RLS: student sees own data; teacher sees own courses; admin sees all.
Profiles: teacher/admin can read all profiles. Only admin can update profiles.
Realtime is enabled on attendance, audit_logs and announcements.

Proxy alerts rule: an alert (audit_logs row) goes ONLY to the teacher of
the course where the attempt happened. The admin and other teachers never
see it (no list, no badge, no realtime popup). Enforced by RLS
(policies audit_logs_course_teacher_read / _update, applied by
sql/proxy_absent_device_fix.sql Part A: select/update only for
courses.teacher_id = auth.uid(); the app may update only is_read) and again
in lib/services/alert_service.dart (every query filters courses.teacher_id).
The banner (lib/widgets/alerts_button.dart) exists only on Teacher Home and
shows only while the same teacher is logged in; auth_gate.dart clears open
banners on logout / login.
Alerts are written only by server functions. The admin resets phones from
the admin Students screen, not from alerts.
A trigger creates a profiles row (role 'student') on every signup.

RPC functions (call with supabase.rpc, all return JSON {ok, code, ...}):
(param names verified from the database)
- start_session(p_course_id uuid, p_lat, p_lng, p_accuracy double precision
  default null) -> {ok, code 'STARTED', session_id, token, expires_at, resumed}
  (the QR value is under the key "token", not "qr_token")
  A teacher who sends a location must send a usable one: LOCATION_REQUIRED /
  LOCATION_INACCURATE (accuracy > 100 m). The admin and the web app start
  without one (no geofence for that class).
- refresh_qr_token(p_session_id uuid) -> {ok, token, ...}   (teacher app calls every 30s)
- mark_attendance(p_token text, p_device_id text, p_lat, p_lng, p_accuracy
  double precision default null, p_is_mock boolean default false) -> codes:
  MARKED, INVALID_QR, NOT_ENROLLED, ALREADY_MARKED, NO_DEVICE_ID,
  NOT_AUTHENTICATED, DEVICE_MULTI_STUDENT / DEVICE_MISMATCH /
  DEVICE_ALREADY_BOUND (all shown as "phone not registered" in the app),
  MOCK_LOCATION, LOCATION_REQUIRED, LOCATION_INACCURATE, OUT_OF_RANGE
  (+ distance_m, radius_m).
  Row present/late -> ALREADY_MARKED; row absent/excused -> updated to
  present (MARKED); no row -> inserted (MARKED). DEVICE_MULTI_STUDENT only
  counts another student's present/late row with the same phone.
- end_session(p_session_id uuid) -> {ok}
- edit_attendance(p_session_id, p_student_id, p_status, p_reason)
  -> UPDATED / CREATED / CLASS_NOT_HELD / NOT_ALLOWED / NOT_ENROLLED
- mark_remaining_absent(p_session_id uuid) -> {ok, code 'MARKED_ABSENT', count}
- mark_remaining_present(p_session_id uuid) -> {ok, code 'MARKED_PRESENT', count}
  (same rules as mark_remaining_absent: only after the class ended)
- bulk_set_attendance(p_session_id uuid, p_student_ids uuid[], p_status text,
  p_reason text default null) -> {ok, code 'SAVED', count} / NOT_ALLOWED /
  CLASS_NOT_HELD / NOT_ENROLLED / INVALID_STATUS / NO_STUDENTS / NOT_FOUND
  (sql/bulk_attendance.sql, test sql/test_bulk_attendance.sql). One
  transaction; calls edit_attendance for each student, so the rules are the
  same. All students are checked first: one not enrolled -> nothing saved.
- check_auto_sessions() -> {ok, code 'CHECKED', created} (teacher/admin)
- set_class_not_held(p_session_id uuid, p_not_held boolean) -> UPDATED /
  NOT_AUTO_CREATED
- reset_device(p_student_id uuid) -> {ok}

Device id = Android ID (Settings.Secure.ANDROID_ID), not MAC address.
device_info_plus no longer exposes it, so it is read through a small
MethodChannel "smart_attendance/device" in MainActivity.kt
(lib/services/device_service.dart). device_info_plus is used only for the phone model.
QR content = the qr_token string only.

## Test data
Test users (password Test@1234):
admin@test.com, student1@test.com, student2@test.com, student3@test.com,
teachers ashfaq, riaz, shahid, adil, sarah, maira, areeba (@test.com).
Courses: the 10 timetable courses listed under "timetable" above.
All 3 students are enrolled in all 10 courses.
For tests use ashfaq@test.com as the course teacher and riaz@test.com as
"another teacher". Tests run on temporary ZZ-TEST courses and roll back.

Outdated SQL files (use CS-302 / teacher@test.com, must NOT be run):
sql/timetable.sql, sql/timetable_test_slot.sql, sql/fix_teacher_roles.sql,
sql/teachers_timetable_lock.sql.

## Packages already installed
supabase_flutter, device_info_plus, mobile_scanner, qr_flutter, local_auth,
shared_preferences, geolocator

## Android setup needed
- AndroidManifest: INTERNET, CAMERA, USE_BIOMETRIC, ACCESS_FINE_LOCATION,
  ACCESS_COARSE_LOCATION permissions
- MainActivity must extend FlutterFragmentActivity (for local_auth)

## Folder structure (lib/)
main.dart, core/, models/, services/,
screens/{auth,student,teacher,admin}/, widgets/

## Screens (built)
- Common: splash_screen, auth/login_screen, auth/auth_gate (routes by role)
- Student: student_home (Scan QR button, today's classes, courses),
  scan_qr_screen (biometric first) + scan_result_screen,
  my_attendance_screen (percentage per course, warning below 75%),
  history_screen, course_days_screen, student_announcements_screen
- Teacher: teacher_home (today's classes, Start Class, alerts banner),
  session_screen (QR refreshing every 30s, location lock, End button),
  live_attendance_list (Realtime), manual_attendance_screen,
  (attendance records cards: "Mark all remaining as Present / Absent",
  "Class not held" / "Undo not held" on auto cards; day screen: one-tap
  P / L / A / E per student, long-press multi-select with a bottom bar,
  both "Mark all remaining" buttons; lib/widgets/mark_remaining.dart),
  alerts_screen + alert_detail_screen (high severity in red, mark as read),
  attendance_records_screen + attendance_day_screen, students_screen,
  teacher_announcements_screen
- Admin: admin_home (dashboard), teachers_screen + add_teacher_screen,
  admin_students_screen + add_student_screen (enroll, reset phone, delete),
  student_devices_screen (Reset Device), admin_courses_screen (geofence
  radius only). No Alerts for the admin: proxy alerts are for the
  course's teacher only.
- Not built: a Profile screen, admin Users/Roles and Enrollments screens.

## How to work with me
- Work in small steps. One feature at a time, then stop and tell me how
  to test it on the Android emulator/phone.
- Explain what each new file does in 2-3 lines.
- Don't add packages without asking.
- Keep code simple and readable (I must defend it in front of my teacher).
