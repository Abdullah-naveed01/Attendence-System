import 'dart:async';

import 'package:geolocator/geolocator.dart';

// One GPS reading of this phone.
class LocationFix {
  final double lat;
  final double lng;
  final double accuracy; // metres (smaller = better)
  final bool isMocked; // true = a fake GPS app produced this location

  LocationFix(this.lat, this.lng, this.accuracy, this.isMocked);
}

// Why the location could not be read. [message] is shown to the user.
enum LocationProblemKind { serviceOff, denied, deniedForever, timeout, other }

class LocationProblem implements Exception {
  final LocationProblemKind kind;
  final String message;
  LocationProblem(this.kind, this.message);

  @override
  String toString() => message;
}

// Reads the phone's current location (geofencing).
// The app only READS the location; the server decides whether the student
// is close enough (distance is calculated in mark_attendance).
class LocationService {
  // High accuracy, at most 10 seconds. Asks for permission if needed.
  // Throws LocationProblem with a clear message if it is not possible.
  Future<LocationFix> getCurrentLocation() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      throw LocationProblem(LocationProblemKind.serviceOff,
          'Location (GPS) is turned off. Turn it on and try again.');
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.deniedForever) {
      throw LocationProblem(
          LocationProblemKind.deniedForever,
          'Location permission is blocked. Open Settings > Apps > '
          'Smart Attendance > Permissions > Location > Allow.');
    }
    if (permission == LocationPermission.denied) {
      throw LocationProblem(LocationProblemKind.denied,
          'Location permission is needed. Tap Try again and allow it.');
    }

    try {
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 10),
        ),
      );
      // isMocked: Android reports a fake GPS app for this exact reading
      // (Location.isMock on Android 12+, isFromMockProvider before).
      return LocationFix(position.latitude, position.longitude,
          position.accuracy, position.isMocked);
    } on TimeoutException {
      throw LocationProblem(LocationProblemKind.timeout,
          'Could not get your location in time. Move near a window and try again.');
    } on LocationServiceDisabledException {
      throw LocationProblem(LocationProblemKind.serviceOff,
          'Location (GPS) is turned off. Turn it on and try again.');
    } catch (e) {
      throw LocationProblem(
          LocationProblemKind.other, 'Could not read your location: $e');
    }
  }

  // Opens the phone's location (GPS) settings.
  Future<void> openLocationSettings() => Geolocator.openLocationSettings();

  // Opens this app's settings page (to allow the permission).
  Future<void> openAppSettings() => Geolocator.openAppSettings();
}
