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
  /// The most recent fix this app has obtained, from any screen.
  ///
  /// Tab switches destroy and recreate the map (the nav uses an
  /// AnimatedSwitcher, so only the selected tab is mounted), and
  /// re-acquiring a fix from scratch on every visit — up to 8s of blank
  /// spinner each time — is most of what made the map feel slow.
  static LocationFix? lastFix;

  /// The position the OS already had, returned effectively instantly.
  /// Good enough to point the map somewhere real while a precise fix is
  /// still being acquired; never used for an actual SOS, which always
  /// waits for [getCurrentFix].
  Future<LocationFix?> getLastKnownFix() async {
    try {
      final permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied || permission == LocationPermission.deniedForever) {
        return null;
      }
      final pos = await Geolocator.getLastKnownPosition();
      if (pos == null) return null;
      final fix = LocationFix(
        lat: pos.latitude,
        lng: pos.longitude,
        accuracyM: pos.accuracy,
        isGpsQuality: pos.accuracy <= 30,
      );
      lastFix ??= fix;
      return fix;
    } catch (_) {
      return null;
    }
  }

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

    final fix = LocationFix(
      lat: pos.latitude,
      lng: pos.longitude,
      accuracyM: pos.accuracy,
      isGpsQuality: isGpsQuality,
    );
    lastFix = fix;
    return fix;
  }
}
