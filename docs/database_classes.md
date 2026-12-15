# Database classes and schema (Smart Attendance)

The app's only backend is **Supabase**: Auth, PostgreSQL with Row Level
Security (RLS), RPC functions, Realtime and one Edge Function. Screens never
call Supabase themselves (apart from reading the logged-in user's id): they
call **service classes** in `lib/services/`, and the server decides what is
allowed.

Schema facts in sections 4 and 5 were read from the live database with
read-only queries on 2026-12-14.

---

## 1. Supabase setup

**Where:** `lib/main.dart`, in `main()`, before the app starts.

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Supabase.initialize(
    url: supabaseUrl,
    publishableKey: supabaseAnonKey,
  );
  ...
}
```

- `supabaseUrl` is the project URL (`https://roqofpqikwjhrdviicio.supabase.co`).
- `supabaseAnonKey` is the **publishable (anon) key**, a public key that is
  safe to ship in the app. It only gives the rights of the `anon` /
  `authenticated` database roles, so every request is still limited by RLS
  and by the function permissions. (The key itself is not printed here.)
- The **service_role key is never in the app**. Only the admin Edge
  Function uses it, on the server, read from its environment
  (`SUPABASE_SERVICE_ROLE_KEY`).
- `lib/core/supabase_client.dart` gives a short name to the client:
  `SupabaseClient get supabase => Supabase.instance.client;`
- After login, Supabase Auth adds the user's JWT to every request
  automatically, so `auth.uid()` in SQL is the logged-in user.

---

## 2. Classes that talk to Supabase

Legend: **Feature** = Supabase feature used. **R/W** = read or write.

### 2.1 `AuthService` — `lib/services/auth_service.dart`
Login, logout, and loading the logged-in user's own profile (which holds the role).

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `signIn(email, password)` | Logs in with email and password | Auth (`signInWithPassword`) | Supabase Auth | R |
| `signOut()` | Logs out | Auth (`signOut`) | Supabase Auth | W (session) |
| `getMyProfile()` | Reads the logged-in user's row | Table select | `profiles` | R |

### 2.2 `AuthProvider` — `lib/providers/auth_provider.dart`
App-wide state (Provider) of the logged-in user's `Profile`; it uses `AuthService`.

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| constructor | Listens for logout to clear the profile | Auth (`onAuthStateChange`) | Supabase Auth | R |
| `loadProfile()` | Loads the profile through `AuthService.getMyProfile()` | Table select | `profiles` | R |
| `signOut()` | Logs out through `AuthService.signOut()` | Auth | Supabase Auth | W (session) |

### 2.3 `SessionService` — `lib/services/session_service.dart`
Starting, refreshing and ending a class session; location lock for classes started on the web.

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `startSession(courseId, {location})` | Starts (or resumes) today's class; returns the session id and the first QR token | RPC | `start_session` | W |
| `refreshQrToken(sessionId)` | New QR token (every 30 s) | RPC | `refresh_qr_token` | W |
| `endSession(sessionId)` | Ends the class | RPC | `end_session` | W |
| `lockLocation(sessionId, location)` | Phone saves the classroom location of a web class, then tells the web screen | RPC + Realtime broadcast | `lock_session_location`; channel `session-location-<id>` (event `locked`) | W |
| `saveLaptopLocation(sessionId, location)` | Web: saves the laptop's browser location as a backup | RPC | `save_laptop_location` | W |
| `getLocation(sessionId)` | How students are checked now (phone / pending / laptop / unverified / none) | RPC | `get_session_location` | R |
| `getActiveSessions(courseIds)` | Running classes of the teacher's courses (location pending?) | Table select | `sessions` | R |
| `listenForLock(sessionId, onLocked)` | Web: hears the phone's "locked" signal | Realtime broadcast | channel `session-location-<id>` | R |
| `stopListening(channel)` | Closes the channel | Realtime | — | — |
| `_sendLockedSignal(sessionId)` (private) | Sends the "locked" signal (no data) | Realtime broadcast | channel `session-location-<id>` | W |
| `_callRpc(name, params)` (private) | Calls an RPC; throws `RpcException` when `ok` is not true | RPC | any of the above | — |

### 2.4 `AttendanceService` — `lib/services/attendance_service.dart`
The student's attendance: marking by QR, and reading their own records.

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `markAttendance(token, deviceId, {location})` | Sends QR token, Android ID and location; the server checks everything | RPC | `mark_attendance` | W |
| `getMyLastAttendance()` | Course / teacher / time of the last mark (null on error) | RPC | `get_my_last_attendance` | R |
| `getMyCourseDays(courseId)` | One entry per class day with status | RPC | `get_my_course_days` | R |
| `getMySummary()` | Percentage numbers per enrolled course | RPC | `get_my_attendance_summary` | R |
| `getMyHistory(courseId)` | Class history of one course | RPC | `get_my_course_history` | R |

### 2.5 `LiveAttendanceService` — `lib/services/live_attendance_service.dart`
The live attendance of a running class, and marking a student by hand.

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getPresent(sessionId)` | Students marked in one session, with names | Table select (join `profiles`) | `attendance` | R |
| `getPresentToday(courseId)` | Students present / late in this course today (one per student) | Table select (join `profiles`) | `attendance` | R |
| `countEnrolled(courseId)` | Number of enrolled students | Table select (count) | `enrollments` | R |
| `getEnrolledStudents(courseId)` | Enrolled students with profiles | Table select (join `profiles`) | `enrollments` | R |
| `markManual(sessionId, studentId)` | Marks one student present by hand | RPC | `mark_manual` | W |
| `listen(sessionId, onChange)` | Live changes of one session | Realtime (postgres changes, filter `session_id`) | `attendance` | R |
| `listenCourse(courseId, onChange, {screen})` | Live changes of one course | Realtime (postgres changes, filter `course_id`) | `attendance` | R |
| `stopListening(channel)` | Closes the channel | Realtime | — | — |

### 2.6 `AttendanceRecordsService` — `lib/services/attendance_records_service.dart`
Teacher / admin: day-based attendance records and editing.

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getClassDays(courseId)` | First creates today's "never started" cards, then lists all class dates | RPC ×2 | `check_auto_sessions`, `get_course_class_days` | W + R |
| `getDayRecords(courseId, date)` | Every enrolled student's status on one day | RPC | `get_course_day_records` | R |
| `editAttendance(...)` | Changes one student's status (with reason) | RPC | `edit_attendance` | W |
| `bulkSetAttendance(...)` | One status for many students (one transaction) | RPC | `bulk_set_attendance` | W |
| `markRemainingAbsent(sessionId)` | All "Not marked" students → Absent | RPC | `mark_remaining_absent` | W |
| `markRemainingPresent(sessionId)` | All "Not marked" students → Present | RPC | `mark_remaining_present` | W |
| `setNotHeld(sessionId, notHeld)` | "Class not held" on an auto card (or undo) | RPC | `set_class_not_held` | W |

### 2.7 `CourseService` — `lib/services/course_service.dart`

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getTeacherCourses(teacherId)` | Courses taught by this teacher | Table select | `courses` | R |
| `getStudentCourses(studentId)` | Courses the student is enrolled in | Table select (join `courses`) | `enrollments` | R |
| `getAllCourses()` | Admin: every course | Table select | `courses` | R |
| `updateGeofenceRadius(courseId, radiusM)` | Admin: changes the classroom radius (50–300 m) | Table update | `courses` | W |

### 2.8 `TimetableService` — `lib/services/timetable_service.dart`

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getMySlots()` | Timetable slots this user may see, with their course | Table select (join `courses`) | `timetable` | R |

(The top-level function `slotsForToday()` in the same file only filters a list; no database call.)

### 2.9 `AnnouncementService` — `lib/services/announcement_service.dart`

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getTeacherAnnouncements(teacherName)` | Teacher's own announcements | Table select (join `courses`) | `announcements` | R |
| `post(courseId, title, message)` | New announcement | Table insert | `announcements` | W |
| `edit(id, title, message)` | Change title / message | Table update | `announcements` | W |
| `delete(id)` | Delete an announcement | Table delete | `announcements` | W |
| `getMyAnnouncements()` | Student: not-expired announcements of enrolled courses | RPC | `get_my_announcements` | R |
| `listen(channelName, onChange)` | Live insert / update / delete | Realtime (postgres changes) | `announcements` | R |
| `stopListening(channel)` | Closes the channel | Realtime | — | — |
| `getLastSeen()` / `markAllSeen()` / `countNew()` | "New" badge, saved on the device | — (shared_preferences, not Supabase) | — | — |

### 2.10 `AlertService` — `lib/services/alert_service.dart`
Proxy alerts (`audit_logs`) for the course's teacher only.

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getAlerts()` | Latest 200 alerts of my courses, with names | Table select (joins `profiles` ×2, `courses`) | `audit_logs` | R |
| `getAlert(id)` | One alert of my courses | Table select | `audit_logs` | R |
| `countUnreadHigh()` | Unread high-severity count (badge) | Table select (count) | `audit_logs` | R |
| `markRead(id)` | Sets `is_read = true` | Table update | `audit_logs` | W |
| `listenAll(onChange)` | Any new alert | Realtime (postgres changes, insert) | `audit_logs` | R |
| `listenHigh(onNewAlert)` | New high-severity alert of my courses (banner) | Realtime (insert, filter `severity = high`) + select | `audit_logs` | R |
| `stopListening(channel)` | Closes the channel | Realtime | — | — |

### 2.11 `StudentService` — `lib/services/student_service.dart`

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getStudents()` | Students (RLS: teacher → own students, admin → all) | Table select | `profiles` | R |
| `resetDevice(studentId)` | Removes the student's bound phone (logs `DEVICE_RESET`) | RPC | `reset_device` | W |

### 2.12 `AdminStudentService` — `lib/services/admin_student_service.dart`

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getStudents()` | Students with their number of enrollments | Table select ×2 | `profiles`, `enrollments` | R |
| `getClassCourses()` | Every course that has a timetable slot | Table select (join `courses`) | `timetable` | R |
| `countAttendance(studentId)` | Attendance rows of a student (before delete) | Table select | `attendance` | R |
| `addStudent(fullName, email, password)` | Creates login + profile + enrollments | Edge Function (`add_student`) | `rapid-task` | W |
| `enrollInAllClassCourses(studentId)` | Enrolls in missing class courses | Edge Function (`enroll_all`) | `rapid-task` | W |
| `deleteStudent(studentId)` | Permanently deletes the student | Edge Function (`delete_student`) → RPC `admin_delete_student` | `rapid-task` | W |

### 2.13 `TeacherAdminService` — `lib/services/teacher_admin_service.dart`

| Method | What it does | Feature | Table / RPC | R/W |
|---|---|---|---|---|
| `getAllCourses()` | Every course | Table select | `courses` | R |
| `getTeachers(allCourses)` | Teachers with their courses | Table select | `profiles` | R |
| `createTeacher(...)` | Creates the login, profile and course links | Edge Function (`create`) | `rapid-task` | W |
| `removeTeacher(teacherId)` | Removes the teacher (courses unassigned, attendance kept) | Edge Function (`remove`) | `rapid-task` | W |

### 2.14 `callAdminFunction()` — `lib/core/admin_function.dart`
A top-level function (not a class) used by the two admin services above.

| Function | What it does | Feature | Name | R/W |
|---|---|---|---|---|
| `callAdminFunction(body)` | Calls the admin Edge Function with the admin's token; turns errors into `RpcException` | Edge Function (`functions.invoke`) | `rapid-task` | W |

### 2.15 Screens and widgets that use Supabase directly
Only to read **who is logged in**; no data queries.

| File | Call | Feature |
|---|---|---|
| `lib/screens/auth/auth_gate.dart` (`AuthGate`) | `supabase.auth.onAuthStateChange`, `supabase.auth.currentSession` | Auth (shows Login or the role's Home) |
| `lib/screens/student/history_screen.dart` | `supabase.auth.currentUser!.id` | Auth |
| `lib/screens/student/student_announcements_screen.dart` | `supabase.auth.currentUser!.id` | Auth |
| `lib/widgets/alerts_button.dart` | `supabase.auth.currentUser?.id` | Auth (banner only for the same teacher) |

Services that do **not** use Supabase: `DeviceService` (Android ID through a
MethodChannel), `BiometricService` (fingerprint / PIN), `LocationService`
(GPS / browser location). Their results are *sent* to Supabase by the
services above.

---

## 3. Screen → Database classes

| Screen / widget | Service methods called |
|---|---|
| `LoginScreen` | `AuthService.signIn` |
| `AuthGate` / `RoleRouter` | Supabase Auth stream; `AuthProvider.loadProfile`, `AuthProvider.signOut` |
| **Admin** | |
| `AdminHome` | `AuthProvider.signOut` |
| `TeachersScreen` | `TeacherAdminService.getAllCourses`, `getTeachers`, `removeTeacher` |
| `AddTeacherScreen` | `TeacherAdminService.createTeacher` |
| `AdminStudentsScreen` | `AdminStudentService.getStudents`, `enrollInAllClassCourses`, `countAttendance`, `deleteStudent`; `StudentService.resetDevice` (reset dialog) |
| `AddStudentScreen` | `AdminStudentService.getClassCourses`, `addStudent` |
| `StudentDevicesScreen` | `StudentService.getStudents`, `resetDevice` (reset dialog) |
| `AdminCoursesScreen` | `CourseService.getAllCourses`, `updateGeofenceRadius` |
| **Teacher** | |
| `TeacherHome` | `CourseService.getTeacherCourses`; `TimetableService.getMySlots`; `SessionService.getActiveSessions`, `lockLocation`; `AuthProvider.signOut` |
| `AlertsButton` (on Teacher Home) | `AlertService.countUnreadHigh`, `listenHigh`, `stopListening` |
| `SessionScreen` | `SessionService.startSession`, `refreshQrToken`, `endSession`, `getLocation`, `saveLaptopLocation`, `listenForLock`, `stopListening` |
| `LiveAttendanceList` (inside `SessionScreen`) | `LiveAttendanceService.getPresentToday`, `countEnrolled`, `listenCourse`, `stopListening` |
| `ManualAttendanceScreen` | `LiveAttendanceService.getEnrolledStudents`, `getPresentToday`, `markManual`, `listenCourse`, `stopListening` |
| `AttendanceRecordsScreen` | `CourseService.getTeacherCourses`; `AttendanceRecordsService.getClassDays`, `getDayRecords`, `setNotHeld`, `markRemainingPresent` / `markRemainingAbsent` (via `lib/widgets/mark_remaining.dart`); `LiveAttendanceService.listenCourse`, `stopListening` |
| `AttendanceDayScreen` | `AttendanceRecordsService.getDayRecords`, `editAttendance`, `bulkSetAttendance`, `markRemainingPresent` / `markRemainingAbsent`; `LiveAttendanceService.listenCourse`, `stopListening` |
| `AlertsScreen` | `AlertService.getAlerts`, `listenAll`, `stopListening` |
| `AlertDetailScreen` | `AlertService.markRead` |
| `StudentsScreen` | `StudentService.getStudents` |
| `TeacherAnnouncementsScreen` | `CourseService.getTeacherCourses`; `AnnouncementService.getTeacherAnnouncements`, `post`, `edit`, `delete` |
| **Student** | |
| `StudentHome` | `CourseService.getStudentCourses`; `TimetableService.getMySlots`; `AnnouncementService.getMyAnnouncements`, `getLastSeen`, `listen`, `stopListening`; `AuthProvider.signOut` |
| `ScanQrScreen` | `AttendanceService.markAttendance`, `getMyLastAttendance` (plus device, fingerprint and location services, which are not Supabase) |
| `MyAttendanceScreen` | `AttendanceService.getMySummary` |
| `HistoryScreen` | `CourseService.getStudentCourses`; `AttendanceService.getMyHistory` |
| `CourseDaysScreen` | `AttendanceService.getMyCourseDays` |
| `StudentAnnouncementsScreen` | `CourseService.getStudentCourses`; `AnnouncementService.getMyAnnouncements`, `markAllSeen`, `listen`, `stopListening` |
| `ScanResultScreen`, `SplashScreen` | none |

---

## 4. Database schema (schema `public`)

### 4.1 Tables

#### `profiles` — one row per user (created by a trigger on signup)
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | — |
| `full_name` | text | NOT NULL | `''` |
| `email` | text | NOT NULL | — |
| `role` | text | NOT NULL | `'student'` |
| `device_id` | text | null | — |
| `created_at` | timestamptz | null | `now()` |

- **PK** `id` · **FK** `id → auth.users(id)` ON DELETE CASCADE
- **UNIQUE** `device_id` (one phone per student)
- **CHECK** `role IN ('admin','teacher','student')`

#### `courses`
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `name` | text | NOT NULL | — |
| `code` | text | NOT NULL | — |
| `semester` | text | NOT NULL | — |
| `teacher_id` | uuid | null | — |
| `created_at` | timestamptz | null | `now()` |
| `geofence_radius_m` | integer | NOT NULL | `100` |

- **PK** `id` · **FK** `teacher_id → profiles(id)`
- **UNIQUE** `code` · **CHECK** `geofence_radius_m BETWEEN 50 AND 300`

#### `enrollments`
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `student_id` | uuid | NOT NULL | — |
| `course_id` | uuid | NOT NULL | — |

- **PK** `id` · **FK** `student_id → profiles(id)` ON DELETE CASCADE, `course_id → courses(id)` ON DELETE CASCADE
- **UNIQUE** `(student_id, course_id)`

#### `timetable`
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `course_id` | uuid | NOT NULL | — |
| `day_of_week` | smallint | NOT NULL | — |
| `start_time` | time | NOT NULL | — |
| `end_time` | time | NOT NULL | — |

- **PK** `id` · **FK** `course_id → courses(id)` ON DELETE CASCADE
- **UNIQUE** `(course_id, day_of_week, start_time)`
- **CHECK** `day_of_week BETWEEN 1 AND 7`, `end_time > start_time` (times are Pakistan time)

#### `sessions` — one class session (one per course per day)
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `course_id` | uuid | NOT NULL | — |
| `started_at` | timestamptz | null | `now()` |
| `ended_at` | timestamptz | null | — |
| `is_active` | boolean | NOT NULL | `true` |
| `qr_token` | text | null | — |
| `qr_expires_at` | timestamptz | null | — |
| `qr_prev_token` | text | null | — |
| `qr_prev_expires_at` | timestamptz | null | — |
| `teacher_lat` | double precision | null | — |
| `teacher_lng` | double precision | null | — |
| `teacher_accuracy` | double precision | null | — |
| `auto_created` | boolean | NOT NULL | `false` |
| `not_held` | boolean | NOT NULL | `false` |
| `location_pending` | boolean | NOT NULL | `false` |
| `location_pending_since` | timestamptz | null | — |
| `laptop_lat` | double precision | null | — |
| `laptop_lng` | double precision | null | — |
| `laptop_accuracy` | double precision | null | — |

- **PK** `id` · **FK** `course_id → courses(id)` ON DELETE CASCADE
- **UNIQUE INDEX** `one_active_session_per_course` on `(course_id) WHERE is_active`

#### `attendance` — one row per student per session
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `session_id` | uuid | NOT NULL | — |
| `student_id` | uuid | NOT NULL | — |
| `course_id` | uuid | NOT NULL | — |
| `device_id` | text | null | — |
| `method` | text | NOT NULL | `'qr'` |
| `marked_at` | timestamptz | null | `now()` |
| `status` | text | NOT NULL | `'present'` |
| `edited_by` | uuid | null | — |
| `edited_at` | timestamptz | null | — |
| `edit_reason` | text | null | — |
| `distance_m` | double precision | null | — |
| `location_unverified` | boolean | NOT NULL | `false` |

- **PK** `id`
- **FK** `session_id → sessions(id)` ON DELETE CASCADE, `student_id → profiles(id)`,
  `course_id → courses(id)`, `edited_by → profiles(id)` ON DELETE SET NULL
- **UNIQUE** `(session_id, student_id)`
- **UNIQUE INDEX** `attendance_one_present_per_device` on `(session_id, device_id) WHERE status IN ('present','late')` (one phone = one present student per session)
- **CHECK** `method IN ('qr','manual')`, `status IN ('present','late','absent','excused')`, `edit_reason` ≤ 500 chars

#### `audit_logs` — proxy / security alerts
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `event_type` | text | NOT NULL | — |
| `severity` | text | NOT NULL | — |
| `session_id` | uuid | null | — |
| `course_id` | uuid | null | — |
| `account_id` | uuid | null | — |
| `device_owner_id` | uuid | null | — |
| `device_id` | text | null | — |
| `details` | jsonb | NOT NULL | `'{}'` |
| `is_read` | boolean | NOT NULL | `false` |
| `created_at` | timestamptz | null | `now()` |

- **PK** `id`
- **FK** (all ON DELETE SET NULL, so alerts are kept): `session_id → sessions(id)`,
  `course_id → courses(id)`, `account_id → profiles(id)`, `device_owner_id → profiles(id)`
- **CHECK** `severity IN ('low','high')`

#### `announcements`
| Column | Type | Null | Default |
|---|---|---|---|
| `id` | uuid | NOT NULL | `gen_random_uuid()` |
| `course_id` | uuid | NOT NULL | — |
| `teacher_id` | uuid | null | — |
| `title` | text | NOT NULL | — |
| `message` | text | NOT NULL | — |
| `created_at` | timestamptz | NOT NULL | `now()` |
| `expires_at` | timestamptz | NOT NULL | `now() + 7 days` |

- **PK** `id` · **FK** `course_id → courses(id)` ON DELETE CASCADE, `teacher_id → profiles(id)` ON DELETE SET NULL
- **CHECK** title 1–120 chars, message 1–2000 chars (after trimming)

### 4.2 Views
Both views use `security_invoker = true`, so the reader's RLS rules apply.

| View | What it gives |
|---|---|
| `student_daily_attendance` | One row per **enrolled student × course × class day** (Pakistan date): the day's first session, status (`present` / `late` / `absent` / `excused`, or `not_marked` / `in_progress` when there is no row), method, marked_at, edited_by / edited_at / reason, `marked_by_teacher`, `auto_created`, `not_held`. Used by most read RPCs. |
| `attendance_summary` | Per student and course: total counted days, attended days and percentage (not used by the app). |

### 4.3 RPC functions
"Who can call": **logged in** = role `authenticated`; **internal** = no app user (only other functions, cron or service_role). `anon` (not logged in) can execute **none** of them. Most return JSON `{ok, code, ...}`.

| Function | Parameters | Returns | Security definer | Who can call |
|---|---|---|---|---|
| `start_session` | `p_course_id uuid, p_lat, p_lng, p_accuracy double precision` | jsonb | yes | logged in (teacher of course / admin) |
| `refresh_qr_token` | `p_session_id uuid` | jsonb | yes | logged in |
| `end_session` | `p_session_id uuid` | jsonb | yes | logged in |
| `mark_attendance` | `p_token text, p_device_id text, p_lat, p_lng, p_accuracy double precision, p_is_mock boolean` | jsonb | yes | logged in (student) |
| `lock_session_location` | `p_session_id uuid, p_lat, p_lng, p_accuracy double precision, p_is_mock boolean` | jsonb | yes | logged in |
| `save_laptop_location` | `p_session_id uuid, p_lat, p_lng, p_accuracy double precision` | jsonb | yes | logged in |
| `get_session_location` | `p_session_id uuid` | jsonb | yes | logged in |
| `mark_manual` | `p_session_id uuid, p_student_id uuid` | jsonb | yes | logged in |
| `manual_mark` | `p_session_id uuid, p_student_id uuid, p_status text` | jsonb | yes | logged in (older; not used by the app) |
| `edit_attendance` | `p_session_id uuid, p_student_id uuid, p_status text, p_reason text` | jsonb | yes | logged in |
| `bulk_set_attendance` | `p_session_id uuid, p_student_ids uuid[], p_status text, p_reason text` | jsonb | yes | logged in |
| `mark_remaining_absent` | `p_session_id uuid` | jsonb | yes | logged in |
| `mark_remaining_present` | `p_session_id uuid` | jsonb | yes | logged in |
| `check_auto_sessions` | — | jsonb | yes | logged in (teacher / admin) |
| `set_class_not_held` | `p_session_id uuid, p_not_held boolean` | jsonb | yes | logged in |
| `reset_device` | `p_student_id uuid` | jsonb | yes | logged in (admin / the student's teacher) |
| `set_user_role` | `p_user_id uuid, p_role text` | jsonb | yes | logged in (checks admin; not used by the app) |
| `get_course_class_days` | `p_course_id uuid` | table (class_date, session_id, is_active, counts…, auto_created, not_held) | yes | logged in |
| `get_course_day_records` | `p_course_id uuid, p_class_date date` | table (student_id, full_name, email, status, method, marked_at, edited_by_name, edited_at, edit_reason, session_id, location_unverified) | yes | logged in |
| `get_my_course_days` | `p_course_id uuid` | table (class_date, status, method, marked_by_teacher, marked_at, is_active) | yes | logged in |
| `get_my_course_history` | `p_course_id uuid` | table (session_id, started_at, ended_at, is_active, present, method, marked_at, status) | yes | logged in |
| `get_my_attendance_summary` | — | table (course_id, course_name, course_code, total_sessions, attended_sessions, not_marked_count) | yes | logged in |
| `get_my_announcements` | — | table (id, course_id, course_code, course_name, title, message, teacher_name, created_at, expires_at) | yes | logged in |
| `course_report` | `p_course_id uuid, p_from, p_to timestamptz` | table (student_id, full_name, email, total_sessions, present_count, percentage) | no (RLS applies) | logged in (not used by the app) |
| `get_my_last_attendance` | — | table (course_code, course_name, teacher_name, marked_at) — the student's newest attendance row | yes | logged in (own rows only) |
| `admin_delete_student` | `p_student_id uuid` | jsonb (`DELETED` + `attendance_deleted` / `NOT_A_STUDENT` / `NOT_FOUND`) | yes | **service_role only** (called by the `rapid-task` Edge Function) |
| `my_role` | — | text | yes | logged in (helper for RLS) |
| `teaches_course` | `p_course_id uuid` | boolean | yes | logged in (helper for RLS) |
| `teaches_student` | `p_student_id uuid` | boolean | yes | logged in (helper for RLS) |
| `is_enrolled` | `p_course_id uuid` | boolean | yes | logged in (helper for RLS) |
| `session_location` | `p_session_id uuid` | table (location_mode, center_lat, center_lng, radius_m, accuracy_m, fallback_at) | no | internal |
| `geo_distance_m` | `p_lat1, p_lng1, p_lat2, p_lng2 double precision` | double precision | no | internal |
| `log_event` | `p_event_type, p_severity, p_session_id, p_course_id, p_account_id, p_device_owner_id, p_device_id, p_details` | void | yes | internal (writes `audit_logs`) |
| `end_old_sessions` | `p_course_id uuid, p_include_today boolean` | integer | no | internal (cron + `start_session`) |
| `create_auto_sessions` | `p_now timestamptz` | integer | no | internal (cron + `check_auto_sessions`) |
| `handle_new_user` | — | trigger | yes | internal: trigger `on_auth_user_created` AFTER INSERT on `auth.users` creates the `profiles` row |
| `rls_auto_enable` | — | event_trigger | yes | internal (event trigger) |

### 4.4 pg_cron jobs (times in UTC; Pakistan = UTC+5)

| Job | Schedule | Command | Meaning |
|---|---|---|---|
| `create-auto-sessions` | `*/15 * * * *` (every 15 min) | `select public.create_auto_sessions();` | Today's classes that ended without being started get an ended "auto card" |
| `end-active-sessions-daily` | `59 18 * * *` (23:59 Pakistan time) | `select public.end_old_sessions(null, true);` | Ends every session still active at the end of the day |

### 4.5 Realtime
Tables in the `supabase_realtime` publication: **`attendance`**, **`audit_logs`**, **`announcements`**.
Realtime respects RLS, so each user only receives rows they may read.
`sessions` is **not** published on purpose (it holds `qr_token`); the web
location lock uses a **broadcast** channel (`session-location-<id>`, no data) instead.

### 4.6 Edge Functions

| Name (deployed) | Source | Used by the app | Notes |
|---|---|---|---|
| `rapid-task` | `supabase/functions/manage-teacher/index.ts` | **yes** (`callAdminFunction`) | Admin only. Actions: `create` / `remove` teacher, `add_student`, `enroll_all`, `delete_student`. Uses the service_role key on the server. Gateway JWT check is off (`verify_jwt: false`), but the function checks the caller's token itself (`auth.getUser`) and then requires `profiles.role = 'admin'` (otherwise 403 `NOT_ADMIN`). |
| `send-push` | not on `main` | no | Deployed from the push-notification work kept on the `major-modules-backup` branch |
| `ai-insights` | not on `main` | no | Deployed earlier; not called by the app on `main` |

> **Note:** `delete_student` calls the SQL function `admin_delete_student`
> (`sql/admin_students.sql`). It deletes the student's attendance,
> enrollments, profile and login account in one transaction (leave requests
> go by cascade; `audit_logs` rows are kept with the account columns set to
> NULL). `sql/admin_students.sql` and `sql/last_attendance_info.sql` were
> installed on 2026-12-14 and tested with
> `sql/test_admin_delete_and_last_attendance.sql` (28/28 PASS, rolled back).

---

## 5. Security summary

- **RLS is enabled on all 8 tables**: `profiles`, `courses`, `enrollments`,
  `timetable`, `sessions`, `attendance`, `audit_logs`, `announcements`.
  Policies (all for role `authenticated`; `anon` gets nothing):

  | Table | Read | Write from the app |
  |---|---|---|
  | `profiles` | own row, admin all, teacher their students (`teaches_student`) | own row, column `full_name` only (column grant) |
  | `courses` | own (teacher), enrolled (student), admin all | admin only |
  | `enrollments` | own (student), course teacher, admin | admin only |
  | `timetable` | course teacher, enrolled student, admin | admin only |
  | `sessions` | course teacher, enrolled student, admin | none (only through RPCs) |
  | `attendance` | own (student), course teacher, admin | **none** (only through RPCs) |
  | `audit_logs` | **only the course's teacher** (not the admin) | that teacher, column `is_read` only |
  | `announcements` | course teacher; enrolled student while not expired; admin | course teacher: insert / update `title`, `message` / delete |

- **All attendance checks run on the server inside `SECURITY DEFINER`
  functions** (`start_session`, `mark_attendance`, `refresh_qr_token`,
  `end_session`, `lock_session_location`, `save_laptop_location`,
  `mark_manual`, `edit_attendance`, `bulk_set_attendance`,
  `mark_remaining_*`, `set_class_not_held`, `reset_device`). They run with
  the owner's rights, but every one of them first checks `auth.uid()` and
  the caller's role (course teacher / admin / enrolled student). The app
  only sends a request and shows the answer. Because no app role can insert
  or update `attendance` or `sessions` directly, these functions are the
  **only** way to change attendance.
- `mark_attendance` checks, in this order: QR token valid and from today →
  location mode → enrolled → not already marked → phone binding (one phone
  per student, one present student per phone) → fake GPS → distance to the
  classroom. Every rejected attempt of interest is written to `audit_logs`
  by `log_event`.
- Internal helpers (`geo_distance_m`, `session_location`, `log_event`,
  `end_old_sessions`, `create_auto_sessions`) cannot be called by app users.
- Creating / deleting login accounts needs the service_role key, which
  exists only inside the Edge Function on the server.
- Known open point: students can read `sessions.qr_token` through the
  `sessions` read policy (enrolled students may select their courses'
  sessions).

---

## 6. Code examples (copied from the app)

### 6.1 RPC call — marking attendance (`lib/services/attendance_service.dart`)

```dart
  Future<MarkResult> markAttendance(String qrToken, String? deviceId,
      {LocationFix? location}) async {
    final result = await supabase.rpc('mark_attendance', params: {
      'p_token': qrToken,
      'p_device_id': deviceId,
      'p_lat': location?.lat,
      'p_lng': location?.lng,
      'p_accuracy': location?.accuracy,
      'p_is_mock': location?.isMocked ?? false,
    });

    if (result is! Map) {
      throw FormatException(
          'mark_attendance returned an unexpected response: $result');
    }
    final data = Map<String, dynamic>.from(result);
    return MarkResult((data['code'] ?? 'UNKNOWN').toString(), data);
  }
```

The app sends only the QR token, the Android ID and the location; the
server decides and answers with a code such as `MARKED`, `INVALID_QR` or
`OUT_OF_RANGE`.

### 6.2 Realtime subscription — live attendance of a session (`lib/services/live_attendance_service.dart`)

```dart
  RealtimeChannel listen(String sessionId, void Function() onChange) {
    return supabase
        .channel('attendance-$sessionId')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'attendance',
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'session_id',
            value: sessionId,
          ),
          callback: (_) => onChange(),
        )
        .subscribe();
  }
```

Whenever a student's attendance row for this session is inserted or
updated, the teacher's screen reloads its list. The screen closes the
channel with `stopListening()` in `dispose()`.
