/// A row from the `fl_hazard_zones()` RPC: a risk zone plus the drawn
/// footprint it covers and whether that footprint is hot right now.
///
/// `hazardNow` is computed server-side (zone armed AND inside its optional
/// daily IST window) so the app, the dashboard and the DB can never
/// disagree about what "active" means.
class HazardZone {
  HazardZone({
    required this.zone,
    required this.active,
    required this.severity,
    required this.hazardNow,
    this.geojson,
  });

  final String zone;
  final bool active;
  final String severity; // 'watch' | 'warning' | 'severe'
  final bool hazardNow;
  final Map<String, dynamic>? geojson;

  factory HazardZone.fromJson(Map<String, dynamic> json) => HazardZone(
        zone: json['zone'] as String,
        active: json['active'] as bool? ?? false,
        severity: json['severity'] as String? ?? 'watch',
        hazardNow: json['hazard_now'] as bool? ?? false,
        geojson: json['geojson'] as Map<String, dynamic>?,
      );

  /// Every outer ring of this footprint as [lat, lng] pairs — GeoJSON
  /// stores [lng, lat], the map wants the opposite, and getting that
  /// backwards silently draws a polygon in the wrong hemisphere.
  ///
  /// Holes are ignored: flutter_map's Polygon has no multi-ring cutout,
  /// and a hazard area drawn slightly too large is the safe direction to
  /// be wrong in.
  List<List<List<double>>> get outerRings {
    final geo = geojson;
    if (geo == null) return const [];
    final g = geo['geometry'] is Map<String, dynamic> ? geo['geometry'] as Map<String, dynamic> : geo;
    final type = g['type'];
    final coords = g['coordinates'];
    if (coords is! List) return const [];

    List<List<double>>? ring(dynamic raw) {
      if (raw is! List) return null;
      final out = <List<double>>[];
      for (final pt in raw) {
        if (pt is List && pt.length >= 2 && pt[0] is num && pt[1] is num) {
          out.add([(pt[1] as num).toDouble(), (pt[0] as num).toDouble()]); // [lat, lng]
        }
      }
      return out.length >= 3 ? out : null;
    }

    final rings = <List<List<double>>>[];
    if (type == 'Polygon') {
      final r = coords.isNotEmpty ? ring(coords.first) : null;
      if (r != null) rings.add(r);
    } else if (type == 'MultiPolygon') {
      for (final poly in coords) {
        if (poly is List && poly.isNotEmpty) {
          final r = ring(poly.first);
          if (r != null) rings.add(r);
        }
      }
    }
    return rings;
  }
}

/// One anonymised nearby victim from `fl_nearby_stalled_peers()`.
/// Coordinates arrive already snapped to a ~55m grid server-side and
/// carry no device id — there is deliberately nothing here that could
/// identify a person.
class StalledPeer {
  StalledPeer({required this.lat, required this.lng, required this.distanceM, required this.stillMinutes});

  final double lat;
  final double lng;
  final int distanceM;
  final int stillMinutes;

  factory StalledPeer.fromJson(Map<String, dynamic> json) => StalledPeer(
        lat: (json['lat'] as num).toDouble(),
        lng: (json['lng'] as num).toDouble(),
        distanceM: (json['distance_m'] as num?)?.toInt() ?? 0,
        stillMinutes: (json['still_minutes'] as num?)?.toInt() ?? 0,
      );
}
