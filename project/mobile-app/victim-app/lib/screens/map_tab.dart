import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../models/community_shelter.dart';
import '../models/hazard_zone.dart';
import '../models/safe_point.dart';
import '../services/location_service.dart';
import '../services/supabase_service.dart';

/// "You are here" minimap: live/fallback position, the drawn flood-hazard
/// footprints an authority has declared, nearby shelters/hospitals with
/// distances, neighbours' homes offered as shelter, and — when this phone
/// is itself stalled inside an armed zone — the anonymised positions of
/// other people stuck nearby. Raw OSM tiles for MVP (paid tile provider
/// key intentionally left blank — see .env.example).
class MapTab extends StatefulWidget {
  final SupabaseService supabaseService;
  final String zone;
  final String? deviceId;
  const MapTab({super.key, required this.supabaseService, required this.zone, this.deviceId});

  @override
  State<MapTab> createState() => _MapTabState();
}

class _MapTabState extends State<MapTab> {
  final _locationService = LocationService();
  LocationFix? _fix;
  List<SafePoint> _safePoints = [];
  List<HazardZone> _hazards = [];
  List<StalledPeer> _peers = [];
  List<CommunityShelter> _communityShelters = [];
  List<HazardZone> _hazardsHere = [];
  bool _zoneActive = false;
  bool _loading = true;
  Timer? _refreshTimer;

  @override
  void initState() {
    super.initState();
    _load();
    // Peers and shelter availability both change on the order of minutes,
    // so a slow refresh is plenty and keeps this off the battery budget
    // that actually matters (the telemetry heartbeat in home_screen).
    _refreshTimer = Timer.periodic(const Duration(seconds: 45), (_) => _refreshLive());
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    LocationFix? fix;
    try {
      fix = await _locationService.getCurrentFix();
    } catch (_) {
      fix = null; // never let a missing fix blank the whole map
    }

    List<SafePoint> safePoints = const [];
    List<HazardZone> hazards = const [];
    bool zoneActive = false;
    try {
      final results = await Future.wait([
        widget.supabaseService.fetchSafePoints(),
        widget.supabaseService.fetchHazardZones(),
      ]);
      safePoints = results[0] as List<SafePoint>;
      hazards = results[1] as List<HazardZone>;
      final match = hazards.where((z) => z.zone == widget.zone);
      zoneActive = match.isNotEmpty && match.first.active;
    } catch (_) {
      // Offline: still draw the map and whatever position we have.
    }

    if (!mounted) return;
    setState(() {
      _fix = fix;
      _safePoints = safePoints;
      _hazards = hazards;
      _zoneActive = zoneActive;
      _loading = false;
    });
    await _refreshLive();
  }

  /// The parts that change while the screen is open. Each is independently
  /// guarded: peer awareness failing must not also wipe the shelter list.
  Future<void> _refreshLive() async {
    final deviceId = widget.deviceId;
    final fix = _fix;

    List<StalledPeer> peers = _peers;
    List<CommunityShelter> shelters = _communityShelters;
    List<HazardZone> here = _hazardsHere;

    if (deviceId != null) {
      try {
        peers = await widget.supabaseService.fetchNearbyPeers(deviceId);
      } catch (_) {
        peers = const [];
      }
      try {
        shelters = await widget.supabaseService.fetchNearbyShelters(deviceId);
      } catch (_) {
        // keep the previous list rather than emptying the map on one blip
      }
    }
    if (fix != null) {
      try {
        here = await widget.supabaseService.hazardAt(fix.lat, fix.lng);
      } catch (_) {
        here = const [];
      }
    }

    if (!mounted) return;
    setState(() {
      _peers = peers;
      _communityShelters = shelters;
      _hazardsHere = here;
    });
  }

  double _distanceM(LocationFix from, double lat, double lng) {
    const R = 6371000.0;
    double toRad(double d) => d * math.pi / 180;
    final dLat = toRad(lat - from.lat);
    final dLng = toRad(lng - from.lng);
    final a = math.pow(math.sin(dLat / 2), 2) +
        math.cos(toRad(from.lat)) * math.cos(toRad(lat)) * math.pow(math.sin(dLng / 2), 2);
    return 2 * R * math.asin(math.sqrt(a));
  }

  static const _severityColor = {
    'severe': Color(0xFFEF5B5B),
    'warning': Color(0xFFE2934A),
    'watch': Color(0xFFE2C24A),
  };

  List<Polygon> _hazardPolygons() {
    final polygons = <Polygon>[];
    for (final zone in _hazards) {
      if (!zone.hazardNow) continue; // only draw what is hot right now
      final color = _severityColor[zone.severity] ?? _severityColor['watch']!;
      for (final ring in zone.outerRings) {
        polygons.add(
          Polygon(
            points: ring.map((p) => LatLng(p[0], p[1])).toList(),
            color: color.withValues(alpha: 0.18),
            borderColor: color.withValues(alpha: 0.9),
            borderStrokeWidth: 2,
          ),
        );
      }
    }
    return polygons;
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

    final center = _fix != null ? LatLng(_fix!.lat, _fix!.lng) : const LatLng(20.5937, 78.9629);
    final sorted = [..._safePoints]
      ..sort((a, b) {
        if (_fix == null) return 0;
        return _distanceM(_fix!, a.lat, a.lng).compareTo(_distanceM(_fix!, b.lat, b.lng));
      });

    return Column(
      children: [
        if (_hazardsHere.isNotEmpty)
          _banner(
            'You are inside an active flood-hazard area (${_hazardsHere.first.zone}).',
            const Color(0xFFC0392B),
          )
        else if (_zoneActive)
          _banner('Active flood-risk zone: ${widget.zone}', const Color(0xFFE2603F)),
        if (_fix != null && !_fix!.isGpsQuality)
          Container(
            width: double.infinity,
            color: Colors.white12,
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
            child: const Text(
              'Coarse network-based location fix (no GPS lock) — position may be approximate.',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
        if (_peers.isNotEmpty)
          Container(
            width: double.infinity,
            color: Colors.white10,
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
            child: Text(
              '${_peers.length} other ${_peers.length == 1 ? 'person is' : 'people are'} stuck within '
              '${_peers.map((p) => p.distanceM).reduce(math.max)} m of you. '
              'Positions are approximate and anonymous.',
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
        Expanded(
          flex: 3,
          child: FlutterMap(
            options: MapOptions(initialCenter: center, initialZoom: _fix != null ? 14 : 5),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'com.flatlinemesh.victim_app',
              ),
              PolygonLayer(polygons: _hazardPolygons()),
              // Anonymised peers and un-approved community shelters are
              // drawn as circles, never pins: a pin claims a precise
              // location the server deliberately did not give us.
              CircleLayer(
                circles: [
                  for (final peer in _peers)
                    CircleMarker(
                      point: LatLng(peer.lat, peer.lng),
                      radius: 55,
                      useRadiusInMeter: true,
                      color: const Color(0xFF7C5CFF).withValues(alpha: 0.28),
                      borderColor: const Color(0xFF7C5CFF),
                      borderStrokeWidth: 1.5,
                    ),
                  for (final shelter in _communityShelters.where((s) => !s.exact))
                    CircleMarker(
                      point: LatLng(shelter.lat, shelter.lng),
                      radius: 220,
                      useRadiusInMeter: true,
                      color: const Color(0xFF59C46B).withValues(alpha: 0.12),
                      borderColor: const Color(0xFF59C46B).withValues(alpha: 0.6),
                      borderStrokeWidth: 1,
                    ),
                ],
              ),
              MarkerLayer(
                markers: [
                  if (_fix != null)
                    Marker(
                      point: center,
                      width: 24,
                      height: 24,
                      child: const Icon(Icons.person_pin_circle, color: Color(0xFFD6489A), size: 28),
                    ),
                  ..._safePoints.map(
                    (sp) => Marker(
                      point: LatLng(sp.lat, sp.lng),
                      width: 24,
                      height: 24,
                      child: Icon(
                        sp.type == 'shelter' ? Icons.home_work : Icons.local_hospital,
                        color: sp.type == 'shelter' ? const Color(0xFF59C46B) : const Color(0xFFEF5B5B),
                      ),
                    ),
                  ),
                  // Only an approved community shelter gets a real pin —
                  // that is the moment its exact address is disclosed.
                  ..._communityShelters.where((s) => s.exact).map(
                        (s) => Marker(
                          point: LatLng(s.lat, s.lng),
                          width: 24,
                          height: 24,
                          child: const Icon(Icons.holiday_village, color: Color(0xFF59C46B)),
                        ),
                      ),
                ],
              ),
            ],
          ),
        ),
        Expanded(
          flex: 2,
          child: sorted.isEmpty
              ? const Center(
                  child: Text('No shelters or hospitals placed yet.', style: TextStyle(color: Colors.white38)),
                )
              : ListView.builder(
                  itemCount: sorted.length,
                  itemBuilder: (context, i) {
                    final sp = sorted[i];
                    final dist = _fix != null ? _distanceM(_fix!, sp.lat, sp.lng) : null;
                    return ListTile(
                      leading: Icon(sp.type == 'shelter' ? Icons.home_work : Icons.local_hospital,
                          color: sp.type == 'shelter' ? const Color(0xFF59C46B) : const Color(0xFFEF5B5B)),
                      title: Text(sp.name, style: const TextStyle(color: Colors.white)),
                      subtitle: Text(sp.type, style: const TextStyle(color: Colors.white54)),
                      trailing: dist != null
                          ? Text('${(dist / 1000).toStringAsFixed(1)} km',
                              style: const TextStyle(color: Colors.white70))
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _banner(String text, Color color) => Container(
        width: double.infinity,
        color: color,
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
        child: Text(text, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      );
}
