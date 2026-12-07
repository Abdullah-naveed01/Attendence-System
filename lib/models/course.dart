// Holds one row of the courses table as a Dart object.
class Course {
  final String id;
  final String name;
  final String code;
  final String semester;
  final String? teacherId;
  // Geofence: how far (metres) a student may be from the teacher.
  final int geofenceRadiusM;

  Course({
    required this.id,
    required this.name,
    required this.code,
    required this.semester,
    this.teacherId,
    this.geofenceRadiusM = 100,
  });

  // Converts the Map returned by Supabase into a Course object.
  factory Course.fromMap(Map<String, dynamic> map) {
    return Course(
      id: map['id'] as String,
      name: (map['name'] ?? '') as String,
      code: (map['code'] ?? '') as String,
      // semester may be stored as a number or text; we keep it as text.
      semester: (map['semester'] ?? '').toString(),
      teacherId: map['teacher_id'] as String?,
      // 100 m (the database default) if the query did not select it
      geofenceRadiusM: (map['geofence_radius_m'] as num?)?.toInt() ?? 100,
    );
  }
}
