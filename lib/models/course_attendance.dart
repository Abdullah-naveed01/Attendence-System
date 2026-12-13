// One row of get_my_attendance_summary(): the student's numbers for one course.
// Percentage = (present + late + excused) / (present + late + absent + excused).
// "Not marked" days (nobody marked the student yet) are not counted;
// they are shown separately.
class CourseAttendance {
  static const double minimumPercent = 75;

  final String courseId;
  final String courseName;
  final String courseCode;
  final int totalSessions; // present + late + absent + excused days
  final int attendedSessions; // present + late + excused days
  final int notMarkedCount; // days the student is still "Not marked"

  CourseAttendance({
    required this.courseId,
    required this.courseName,
    required this.courseCode,
    required this.totalSessions,
    required this.attendedSessions,
    required this.notMarkedCount,
  });

  factory CourseAttendance.fromMap(Map<String, dynamic> map) {
    return CourseAttendance(
      courseId: map['course_id'] as String,
      courseName: (map['course_name'] ?? '') as String,
      courseCode: (map['course_code'] ?? '') as String,
      totalSessions: (map['total_sessions'] as num? ?? 0).toInt(),
      attendedSessions: (map['attended_sessions'] as num? ?? 0).toInt(),
      notMarkedCount: (map['not_marked_count'] as num? ?? 0).toInt(),
    );
  }

  bool get hasClasses => totalSessions > 0;

  // attended / total x 100  (0 when no class has been counted yet)
  double get percentage =>
      hasClasses ? attendedSessions / totalSessions * 100 : 0;

  // Show the red warning only when classes exist and we are below 75%.
  bool get isBelowMinimum => hasClasses && percentage < minimumPercent;

  // How many classes in a row the student must attend to reach 75%.
  // From (attended + n) / (total + n) >= 0.75  ->  n >= 3 x total - 4 x attended
  int get classesNeededFor75 {
    final needed = 3 * totalSessions - 4 * attendedSessions;
    return needed > 0 ? needed : 0;
  }

  // "Attended 5 of 6 classes" + " - 1 not marked yet"
  String get attendedText {
    final base = hasClasses
        ? 'Attended $attendedSessions of $totalSessions classes'
        : 'No classes counted yet';
    return notMarkedCount == 0 ? base : '$base - $notMarkedCount not marked yet';
  }
}
