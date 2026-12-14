# Model classes (Smart Attendance)

This document lists every Dart class that holds data read from or sent to
Supabase. Most live in `lib/models/`; a few small result classes live next
to the service that uses them (`lib/services/`).

All classes are **immutable** (every field is `final`). No class has
`toJson` except `NewCourseInput`, and none has `copyWith`: the app never
writes a model back to a table; every change goes through an RPC or a
small `insert` / `update` map in a service.

Notation:
- **Nullable** = the Dart type ends with `?`.
- **Source** = the Supabase table / view / RPC column the value comes
  from. `RPC f() → col` means the column `col` returned by the database
  function `f`. For RPC columns, the underlying table column is given in
  brackets when there is one.
- `student_daily_attendance` is a database **view**: one row per enrolled
  student per course per class day (Pakistan date). A day without an
  attendance row has status `not_marked` (or `in_progress` while the
  class runs).

---

## 1. Core table models

### 1.1 `Profile` — `lib/models/profile.dart`
One row of the `profiles` table (any user: admin, teacher or student).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `id` | `String` | no | `profiles.id` (= the Supabase Auth user id) |
| `fullName` | `String` | no (`''` if null) | `profiles.full_name` |
| `email` | `String` | no (`''` if null) | `profiles.email` |
| `role` | `String` | no (`'student'` if null) | `profiles.role` — `'admin'` \| `'teacher'` \| `'student'` |
| `deviceId` | `String?` | yes | `profiles.device_id` (the bound phone's Android ID; null = no phone bound) |

| Member | Description |
|---|---|
| `Profile({...})` | Constructor; `deviceId` is optional. |
| `factory Profile.fromMap(Map)` | Builds a Profile from a `profiles` row (or a joined `profiles(...)` object). |

### 1.2 `Course` — `lib/models/course.dart`
One row of the `courses` table.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `id` | `String` | no | `courses.id` |
| `name` | `String` | no (`''` if null) | `courses.name` |
| `code` | `String` | no (`''` if null) | `courses.code` (e.g. `CS-301L`) |
| `semester` | `String` | no | `courses.semester` (converted to text) |
| `teacherId` | `String?` | yes | `courses.teacher_id` (null = no teacher assigned) |
| `geofenceRadiusM` | `int` | no (default `100`) | `courses.geofence_radius_m` (50–300 m) |

| Member | Description |
|---|---|
| `Course({...})` | Constructor; `teacherId` optional, `geofenceRadiusM` defaults to 100. |
| `factory Course.fromMap(Map)` | Builds a Course from a `courses` row or a joined `courses(*)` object; uses 100 m if the radius was not selected. |

### 1.3 `TimetableSlot` — `lib/models/timetable_slot.dart`
One row of the `timetable` table, with its course joined in.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `id` | `String` | no | `timetable.id` |
| `course` | `Course` | no | `timetable.course_id` → joined `courses(*)` |
| `dayOfWeek` | `int` | no | `timetable.day_of_week` (1 = Monday … 7 = Sunday) |
| `startMinutes` | `int` | no | `timetable.start_time` (`"08:30:00"` → 510 minutes) |
| `endMinutes` | `int` | no | `timetable.end_time` (minutes since midnight) |

| Member | Description |
|---|---|
| `TimetableSlot({...})` | Constructor (all fields required). |
| `factory TimetableSlot.fromMap(Map)` | Builds a slot from `select('*, courses(*)')`. |
| `static int timeToMinutes(String)` | Converts `"HH:MM:SS"` to minutes since midnight. |
| `SlotStatus statusAt(DateTime now)` | `notToday` / `upcoming` / `open` / `finished` for the given Pakistan time. |
| `bool canStartAt(DateTime now)` | True while the slot is `open` (same rule as `start_session` on the server). |
| `String get timeRange` | e.g. `"08:30 - 11:30"`. |
| `String get dayAndTime` | e.g. `"Mon 08:30 - 11:30"`. |
| `int minutesUntilNextStart(DateTime now)` | Minutes until this slot next starts (0 to 7 days ahead). |

Related, in the same file:
- `enum SlotStatus { notToday, upcoming, open, finished }` — where "now" is compared to a slot.
- `TimetableSlot? nextSlot(List<TimetableSlot>, DateTime)` — the next scheduled slot, or null.
- `String opensText(List<TimetableSlot>, DateTime)` — text for a closed Start Class button, e.g. `"Opens Monday 08:30"`.

### 1.4 `Announcement` — `lib/models/announcement.dart`
One announcement from a teacher to the students of one course (visible to students for 7 days).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `id` | `String` | no | `announcements.id` |
| `courseId` | `String` | no | `announcements.course_id` |
| `courseCode` | `String` | no | student: `RPC get_my_announcements() → course_code` [`courses.code`]; teacher: joined `courses(code)` |
| `courseName` | `String` | no | student: `→ course_name` [`courses.name`]; teacher: joined `courses(name)` |
| `title` | `String` | no | `announcements.title` (1–120 chars) |
| `message` | `String` | no | `announcements.message` (1–2000 chars) |
| `teacherName` | `String` | no | student: `→ teacher_name` [`profiles.full_name` of `announcements.teacher_id`]; teacher: passed in by the app |
| `createdAt` | `DateTime` | no | `announcements.created_at` |
| `expiresAt` | `DateTime` | no | `announcements.expires_at` (= created_at + 7 days) |

| Member | Description |
|---|---|
| `Announcement({...})` | Constructor (all fields required). |
| `factory Announcement.fromStudentRow(Map)` | Builds from a `get_my_announcements()` row (course and teacher already included). |
| `factory Announcement.fromTeacherRow(Map, String teacherName)` | Builds from `announcements select *, courses(code, name)`; the teacher's own name is passed in. |
| `bool isExpiredAt(DateTime now)` | True once `expiresAt` has passed. |
| `String expiresText(DateTime now)` | `"Expires in 6 days"`, `"Expires today"` or `"Expired"`. |

### 1.5 `AuditAlert` — `lib/models/audit_alert.dart`
One row of `audit_logs` (a proxy / security alert), with names looked up. Only the course's teacher can read it (RLS).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `id` | `String` | no | `audit_logs.id` |
| `eventType` | `String` | no | `audit_logs.event_type` (e.g. `DEVICE_MISMATCH`, `OUT_OF_RANGE`) |
| `severity` | `String` | no (`'low'` if null) | `audit_logs.severity` — `'high'` \| `'low'` |
| `isRead` | `bool` | no | `audit_logs.is_read` |
| `createdAt` | `DateTime` | no | `audit_logs.created_at` |
| `accountId` | `String?` | yes | `audit_logs.account_id` (the logged-in student) |
| `accountName` | `String?` | yes | joined `account:profiles!audit_logs_account_id_fkey(full_name)` |
| `ownerId` | `String?` | yes | `audit_logs.device_owner_id` (the phone's registered owner; for `DEVICE_RESET` the person who reset it) |
| `ownerName` | `String?` | yes | joined `owner:profiles!audit_logs_device_owner_id_fkey(full_name)` |
| `courseCode` | `String?` | yes | joined `courses(code)` via `audit_logs.course_id` |
| `deviceId` | `String?` | yes | `audit_logs.device_id` |
| `details` | `Map<String, dynamic>` | no (default `{}`) | `audit_logs.details` (jsonb, e.g. `distance_m`, `radius_m`, `centre`) |

| Member | Description |
|---|---|
| `AuditAlert({...})` | Constructor; the id/name/course/device fields are optional, `details` defaults to `{}`. |
| `factory AuditAlert.fromMap(Map)` | Builds an alert from `audit_logs` plus the three joins above. |
| `static String? _nameOf(String? id, Map?)` (private) | Returns the joined name, or `"Student outside your courses"` if RLS hides it. |
| `bool get isHigh` | True for `severity == 'high'` (shown in red). |
| `int? get distanceM` | `details.distance_m`, rounded (OUT_OF_RANGE). |
| `int? get radiusM` | `details.radius_m`, rounded. |
| `String? get distanceText` | e.g. `"512 m away (limit 100 m)"`, or null. |
| `String get title` | Human-readable event name (calls `alertTitle`). |
| `bool get isDeviceProblem` | True for `DEVICE_MISMATCH`, `DEVICE_ALREADY_BOUND`, `DEVICE_MULTI_STUDENT`. |
| `String get ownerLabel` | `"Reset by"` for `DEVICE_RESET`, otherwise `"Real phone owner"`. |

Related, in the same file: `String alertTitle(String eventType)` — event code → text shown to the teacher.

---

## 2. Attendance models

### 2.1 `LiveAttendee` — `lib/models/live_attendee.dart`
One student who is marked present in the running class (live list, Realtime).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `studentId` | `String` | no | `attendance.student_id` |
| `fullName` | `String` | no (`'Unknown student'` if missing) | joined `profiles!attendance_student_id_fkey(full_name)` |
| `email` | `String` | no | joined `profiles(email)` |
| `method` | `String` | no (`'qr'` if null) | `attendance.method` — `'qr'` \| `'manual'` |
| `markedAt` | `DateTime` | no | `attendance.marked_at` |

| Member | Description |
|---|---|
| `LiveAttendee({...})` | Constructor (all fields required). |
| `factory LiveAttendee.fromMap(Map)` | Builds from `attendance` + the joined student profile. |

### 2.2 `ClassDay` — `lib/models/attendance_record_models.dart`
Teacher's Attendance Records: one class date of one course, with counts.
Read from `RPC get_course_class_days(p_course_id)` (built on the view `student_daily_attendance`).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `date` | `DateTime` | no | `→ class_date` [Pakistan date of `sessions.started_at`] |
| `sessionId` | `String` | no | `→ session_id` [the day's first `sessions.id`] |
| `isActive` | `bool` | no | `→ is_active` [`sessions.is_active`] |
| `attendedCount` | `int` | no | `→ attended_count` (present + late + excused) |
| `countedCount` | `int` | no | `→ counted_count` (present + late + absent + excused) |
| `enrolledCount` | `int` | no | `→ enrolled_count` (rows in `enrollments`) |
| `notMarkedCount` | `int` | no | `→ not_marked_count` (students with no attendance row) |
| `presentCount` | `int` | no | `→ present_count` (present + late) |
| `autoCreated` | `bool` | no | `→ auto_created` [`sessions.auto_created`: the class was never started] |
| `notHeld` | `bool` | no | `→ not_held` [`sessions.not_held`: "Class not held"] |

| Member | Description |
|---|---|
| `ClassDay({...})` | Constructor (all fields required). |
| `factory ClassDay.fromMap(Map)` | Builds from a `get_course_class_days` row; missing counts become 0. |

### 2.3 `DayRecord` — `lib/models/attendance_record_models.dart`
Teacher's Attendance Records: one enrolled student's status on one class day.
Read from `RPC get_course_day_records(p_course_id, p_class_date)`.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `studentId` | `String` | no | `→ student_id` [`enrollments.student_id`] |
| `fullName` | `String` | no | `→ full_name` [`profiles.full_name`] |
| `email` | `String` | no | `→ email` [`profiles.email`] |
| `status` | `String` | no (`'not_marked'` if null) | `→ status` [`attendance.status`, or `not_marked` / `in_progress` when there is no row] |
| `method` | `String?` | yes | `→ method` [`attendance.method`; null = no row] |
| `markedAt` | `DateTime?` | yes | `→ marked_at` [`attendance.marked_at`] |
| `editedByName` | `String?` | yes | `→ edited_by_name` [`profiles.full_name` of `attendance.edited_by`] |
| `editedAt` | `DateTime?` | yes | `→ edited_at` [`attendance.edited_at`] |
| `editReason` | `String?` | yes | `→ edit_reason` [`attendance.edit_reason`] |
| `sessionId` | `String` | no | `→ session_id` [the day's first `sessions.id`] |
| `locationUnverified` | `bool` | no (default `false`) | `→ location_unverified` [`attendance.location_unverified`, true only for a present / late row] |

| Member | Description |
|---|---|
| `DayRecord({...})` | Constructor; the attendance fields are optional, `locationUnverified` defaults to false. |
| `factory DayRecord.fromMap(Map)` | Builds from a `get_course_day_records` row. |
| `String get displayName` | Full name, or the email if the name is empty. |

### 2.4 `StudentDay` — `lib/models/attendance_record_models.dart`
Student's view: one class day of one course with their status.
Read from `RPC get_my_course_days(p_course_id)` (view `student_daily_attendance`, "not held" days hidden).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `date` | `DateTime` | no | `→ class_date` |
| `status` | `String` | no (`'not_marked'` if null) | `→ status` [`attendance.status` or `not_marked` / `in_progress`] |
| `method` | `String?` | yes | `→ method` [`attendance.method`] |
| `markedByTeacher` | `bool` | no | `→ marked_by_teacher` (method = manual, or the row was edited) |
| `markedAt` | `DateTime?` | yes | `→ marked_at` [`attendance.marked_at`] |
| `isActive` | `bool` | no | `→ is_active` [`sessions.is_active`] |

| Member | Description |
|---|---|
| `StudentDay({...})` | Constructor; `method` and `markedAt` optional. |
| `factory StudentDay.fromMap(Map)` | Builds from a `get_my_course_days` row. |

### 2.5 `SessionRecord` — `lib/models/session_record.dart`
Student's history: one class day of one course and the student's status.
Read from `RPC get_my_course_history(p_course_id)` (view `student_daily_attendance`).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `sessionId` | `String` | no | `→ session_id` [the day's first `sessions.id`] |
| `startedAt` | `DateTime` | no | `→ started_at` [first `sessions.started_at` of the day] |
| `endedAt` | `DateTime?` | yes | `→ ended_at` [last `sessions.ended_at`; null while running] |
| `isActive` | `bool` | no | `→ is_active` [`sessions.is_active`] |
| `present` | `bool` | no | `→ present` (status is present or late) |
| `method` | `String?` | yes | `→ method` [`attendance.method`] |
| `markedAt` | `DateTime?` | yes | `→ marked_at` [`attendance.marked_at`] |
| `status` | `String` | no (`'not_marked'` if null) | `→ status` |

| Member | Description |
|---|---|
| `SessionRecord({...})` | Constructor; `endedAt`, `method`, `markedAt` optional. |
| `factory SessionRecord.fromMap(Map)` | Builds from a `get_my_course_history` row. |

### 2.6 `CourseAttendance` — `lib/models/course_attendance.dart`
Student's numbers for one course (My Attendance screen, 75% warning).
Read from `RPC get_my_attendance_summary()` (enrollments + courses + view `student_daily_attendance`).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `minimumPercent` (static const) | `double` | — | constant `75` (not from the database) |
| `courseId` | `String` | no | `→ course_id` [`courses.id`] |
| `courseName` | `String` | no | `→ course_name` [`courses.name`] |
| `courseCode` | `String` | no | `→ course_code` [`courses.code`] |
| `totalSessions` | `int` | no | `→ total_sessions` (present + late + absent + excused days) |
| `attendedSessions` | `int` | no | `→ attended_sessions` (present + late + excused days) |
| `notMarkedCount` | `int` | no | `→ not_marked_count` (days still "Not marked") |

| Member | Description |
|---|---|
| `CourseAttendance({...})` | Constructor (all fields required). |
| `factory CourseAttendance.fromMap(Map)` | Builds from a `get_my_attendance_summary` row; missing counts become 0. |
| `bool get hasClasses` | True when at least one class day is counted. |
| `double get percentage` | attended / total × 100 (0 when nothing is counted). |
| `bool get isBelowMinimum` | True when classes exist and the percentage is below 75. |
| `int get classesNeededFor75` | Classes in a row needed to reach 75% (`3 × total − 4 × attended`, at least 0). |
| `String get attendedText` | e.g. `"Attended 5 of 6 classes - 1 not marked yet"`. |

### 2.7 `MarkedClass` — `lib/models/marked_class.dart`
The class a student's attendance was just marked for (shown on the scan result screen).
Read from `RPC get_my_last_attendance()` (`sql/last_attendance_info.sql`).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `courseCode` | `String` | no | `→ course_code` [`courses.code`] |
| `courseName` | `String` | no | `→ course_name` [`courses.name`] |
| `teacherName` | `String` | no | `→ teacher_name` [`profiles.full_name` of `courses.teacher_id`] |
| `markedAt` | `DateTime` | no | `→ marked_at` [`attendance.marked_at`] |

| Member | Description |
|---|---|
| `MarkedClass({...})` | Constructor (all fields required). |
| `factory MarkedClass.fromMap(Map)` | Builds from a `get_my_last_attendance` row. |

> Note (checked on 2026-12-14): the function `get_my_last_attendance` does
> **not** exist in the Supabase database; `sql/last_attendance_info.sql`
> has not been run. `AttendanceService.getMyLastAttendance()` catches the
> error and returns null, so the result screen currently never shows
> these details.

---

## 3. Admin list models (built in the app, not read directly)

### 3.1 `StudentSummary` — `lib/models/student_summary.dart`
One row of the admin's Students list.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `profile` | `Profile` | no | `profiles` row with `role = 'student'` |
| `courseCount` | `int` | no | counted in the app from `enrollments.student_id` |

| Member | Description |
|---|---|
| `StudentSummary({required profile, required courseCount})` | Constructor. |
| `String get displayName` | Full name, or the email if the name is empty. |
| `bool get hasPhone` | True when `profile.deviceId` is set (a phone is bound). |

### 3.2 `TeacherSummary` — `lib/models/teacher_summary.dart`
One row of the admin's Teachers list: the teacher and the courses they own.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `profile` | `Profile` | no | `profiles` row with `role = 'teacher'` |
| `courses` | `List<Course>` | no | all `courses` rows, filtered in the app by `teacher_id == profile.id` |

| Member | Description |
|---|---|
| `TeacherSummary({required profile, required courses})` | Constructor. |
| `String get displayName` | Full name, or the email if the name is empty. |

### 3.3 `NewCourseInput` — `lib/models/teacher_summary.dart`
A course the admin wants to create while adding a teacher (sent, never read).

| Field | Dart type | Nullable | Target |
|---|---|---|---|
| `name` | `String` | no | `courses.name` (created by the Edge Function `manage-teacher`) |
| `code` | `String` | no | `courses.code` |
| `semester` | `String` | no | `courses.semester` |

| Member | Description |
|---|---|
| `NewCourseInput({...})` | Constructor (all fields required). |
| `Map<String, dynamic> toJson()` | `{name, code, semester}`, sent as `new_course` to the admin Edge Function. |

---

## 4. Result classes inside services

### 4.1 `MarkResult` — `lib/services/attendance_service.dart`
The server's answer to `mark_attendance`.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `code` | `String` | no | `RPC mark_attendance() → code` (`MARKED`, `INVALID_QR`, `OUT_OF_RANGE`, …; `'UNKNOWN'` if missing) |
| `data` | `Map<String, dynamic>` | no | the whole JSON response (e.g. `distance_m`, `radius_m`, `location_unverified`) |

| Member | Description |
|---|---|
| `MarkResult(code, data)` | Positional constructor. |
| `bool get isMarked` | True when `code == 'MARKED'`. |

### 4.2 `StartedSession` — `lib/services/session_service.dart`
Result of `start_session`.

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `sessionId` | `String` | no | `RPC start_session() → session_id` [`sessions.id`] |
| `qrToken` | `String` | no | `→ token` [`sessions.qr_token`] |
| `resumed` | `bool` | no (default `false`) | `→ resumed` (today's earlier session was reopened) |

| Member | Description |
|---|---|
| `StartedSession(sessionId, qrToken, {resumed = false})` | Constructor. |

### 4.3 `SessionLocation` — `lib/services/session_service.dart`
How the students of a running class are checked right now (session screen status).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `mode` | `String` | no (`'none'` if null) | `RPC get_session_location() → mode`: `phone` \| `pending` \| `laptop` \| `unverified` \| `none` |
| `accuracy` | `double?` | yes | `→ accuracy_m` [`sessions.teacher_accuracy` or `sessions.laptop_accuracy`] |
| `radius` | `int?` | yes | `→ radius_m` [`courses.geofence_radius_m`, + laptop accuracy in laptop mode] |
| `laptopAccuracy` | `double?` | yes | `→ laptop_accuracy_m` [`sessions.laptop_accuracy`] |
| `fallbackInSeconds` | `int?` | yes | `→ fallback_in_s` (pending only; seconds until the 3-minute fallback) |

| Member | Description |
|---|---|
| `SessionLocation({required mode, ...})` | Constructor; all other fields optional. |
| `factory SessionLocation.fromMap(Map)` | Builds from the `get_session_location` response. |

### 4.4 `ActiveSession` — `lib/services/session_service.dart`
A running class of one of the teacher's courses (Teacher Home, phone auto-lock).

| Field | Dart type | Nullable | Source |
|---|---|---|---|
| `id` | `String` | no | `sessions.id` |
| `courseId` | `String` | no | `sessions.course_id` |
| `locationPending` | `bool` | no | `sessions.location_pending` (started on the web, phone has not locked it) |

| Member | Description |
|---|---|
| `ActiveSession(id, courseId, locationPending)` | Positional constructor (built in `SessionService.getActiveSessions`). |

### 4.5 `LocationFix` — `lib/services/location_service.dart`
One GPS / browser location reading. Not read from Supabase; it is **sent**
as RPC parameters.

| Field | Dart type | Nullable | Target |
|---|---|---|---|
| `lat` | `double` | no | `p_lat` of `start_session`, `mark_attendance`, `lock_session_location`, `save_laptop_location` |
| `lng` | `double` | no | `p_lng` (same functions) |
| `accuracy` | `double` | no | `p_accuracy` (metres) |
| `isMocked` | `bool` | no | `p_is_mock` (fake GPS app detected) |

| Member | Description |
|---|---|
| `LocationFix(lat, lng, accuracy, isMocked)` | Positional constructor. |

Not data models (listed for completeness): `RpcException` (`lib/core/rpc_error.dart`)
carries a server error `code` and optional `detail`; `LocationProblem`
(`lib/services/location_service.dart`) describes why a location could not be read.

---

## 5. Relationships

```mermaid
classDiagram
    Profile "1" <-- "0..*" Course : teacherId
    Course "1" *-- "0..*" TimetableSlot : course
    Course "1" <-- "0..*" Announcement : courseId
    Profile "1" <-- "0..*" AuditAlert : accountId / ownerId
    Profile "1" *-- "1" StudentSummary : profile
    Profile "1" *-- "1" TeacherSummary : profile
    TeacherSummary "1" *-- "0..*" Course : courses
    ClassDay "1" .. "0..*" DayRecord : same course + date
    Profile "1" <-- "0..*" DayRecord : studentId
    Profile "1" <-- "0..*" LiveAttendee : studentId
    Course "1" <-- "0..*" CourseAttendance : courseId
    StartedSession ..> ActiveSession : same sessions row
    ActiveSession ..> SessionLocation : same session
```

In words:
- **Course → Profile (teacher):** `Course.teacherId` points to a teacher's `Profile.id` (`courses.teacher_id`).
- **TimetableSlot → Course:** every slot *contains* its `Course` object (joined `courses(*)`).
- **Announcement → Course** (`courseId`) and → the teacher (`teacherName`, from `announcements.teacher_id`).
- **AuditAlert → Profile** twice: `accountId` (the logged-in student) and `ownerId` (the phone's owner); `courseCode` comes from its course.
- **StudentSummary / TeacherSummary → Profile:** both *wrap* one `Profile`; `TeacherSummary` also holds the teacher's `List<Course>`.
- **Attendance (one row per student per session):** belongs to a **session** and a **student** (`attendance.session_id`, `attendance.student_id`) and to a **course** (`attendance.course_id`). In the app it appears as:
  - `LiveAttendee` — one attendance row + the student's profile (running class);
  - `DayRecord` — one student on one class day (`studentId` → `Profile`, `sessionId` → the day's session);
  - `StudentDay` / `SessionRecord` — the logged-in student's own days for one course;
  - `CourseAttendance` — the logged-in student's totals for one `Course`;
  - `MarkedClass` — the logged-in student's latest attendance row with its course and teacher.
- **ClassDay ↔ DayRecord:** a `ClassDay` (one course, one date) is opened to list its `DayRecord`s (one per enrolled student); both carry the same `sessionId`.
- **Session classes:** `StartedSession`, `ActiveSession` and `SessionLocation` all describe one `sessions` row (start result, running-class flag, current location mode).

---

## 6. Tables, views and functions each model is read from

| Model | Read from | How |
|---|---|---|
| `Profile` | table `profiles` | `AuthService` (own profile), `StudentService`, `AdminStudentService`, `TeacherAdminService`; also joined from `enrollments` (`LiveAttendanceService.getEnrolledStudents`) |
| `Course` | table `courses` | `CourseService`, `TeacherAdminService`; joined from `enrollments` (`courses(*)`) and `timetable` (`courses(*)`) |
| `TimetableSlot` | table `timetable` + `courses` | `TimetableService.getMySlots` (`select('*, courses(*)')`) |
| `Announcement` | teacher: table `announcements` + `courses`; student: RPC `get_my_announcements` (announcements + enrollments + courses + profiles) | `AnnouncementService` |
| `AuditAlert` | table `audit_logs` + `profiles` (×2) + `courses` | `AlertService` (filtered to `courses.teacher_id = me`; RLS does the same) |
| `LiveAttendee` | table `attendance` + `profiles` (Realtime on `attendance`) | `LiveAttendanceService` |
| `ClassDay` | RPC `get_course_class_days` → view `student_daily_attendance` | `AttendanceRecordsService.getClassDays` |
| `DayRecord` | RPC `get_course_day_records` → view `student_daily_attendance` + `profiles` + `attendance` + `sessions` | `AttendanceRecordsService.getDayRecords` |
| `StudentDay` | RPC `get_my_course_days` → view `student_daily_attendance` | `AttendanceService.getMyCourseDays` |
| `SessionRecord` | RPC `get_my_course_history` → view `student_daily_attendance` | `AttendanceService` (course history) |
| `CourseAttendance` | RPC `get_my_attendance_summary` → `enrollments` + `courses` + view `student_daily_attendance` | `AttendanceService.getMySummary` |
| `MarkedClass` | RPC `get_my_last_attendance` → `attendance` + `courses` + `profiles` (**function not installed**, see 2.7) | `AttendanceService.getMyLastAttendance` |
| `StudentSummary` | tables `profiles` + `enrollments` | `AdminStudentService` |
| `TeacherSummary` | tables `profiles` + `courses` | `TeacherAdminService` |
| `NewCourseInput` | — (sent to Edge Function `manage-teacher`, which writes `courses`) | `TeacherAdminService` |
| `MarkResult` | RPC `mark_attendance` (writes `attendance`, `profiles.device_id`, `audit_logs`) | `AttendanceService.markAttendance` |
| `StartedSession` | RPC `start_session` (writes `sessions`) | `SessionService.startSession` |
| `SessionLocation` | RPC `get_session_location` → `sessions` + `courses` | `SessionService.getLocation` |
| `ActiveSession` | table `sessions` (`id, course_id, location_pending`, `is_active = true`) | `SessionService.getActiveSessions` |
| `LocationFix` | — (device GPS / browser; sent as RPC parameters) | `LocationService` |

Tables with no model of their own: `enrollments` (only used for joins and
counts) and `attendance` (read through the view and RPCs above, or as
`LiveAttendee`).
