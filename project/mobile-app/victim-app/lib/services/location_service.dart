import 'package:geolocator/geolocator.dart';

class LocationFix {
  final double lat;
  final double lng;
  final double accuracyM;
  final bool isGpsQuality;

  LocationFix({required this.lat, required this.lng, required this.accuracyM, required this.isGpsQuality});
}

/// No fake precision: labels whether a fix is GPS-quality or a coarse
/// network-based one instead of presenting both the same way (same
/// principle already established in the POC's web dashboard).
class LocationService {
  Future<LocationFix?> getCurrentFix() async {
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
      return null;
    }

    if (!await Geolocator.isLocationServiceEnabled()) {
      return null;
    }

    final pos = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(accuracy: LocationAccuracy.high, timeLimit: Duration(seconds: 8)),
    );

    // Rule of thumb: a GPS chip fix is typically <=30m; a network/WiFi/cell
    // fix (or a desktop with no GPS at all) reports much coarser accuracy.
    // This mirrors poc-dashboard's GPS-vs-network-fix distinction.
    final isGpsQuality = pos.accuracy <= 30;

    return LocationFix(lat: pos.latitude, lng: pos.longitude, accuracyM: pos.accuracy, isGpsQuality: isGpsQuality);
  }
}
