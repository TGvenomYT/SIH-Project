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
  final _mapController = MapController();
  LocationFix? _fix;
  List<SafePoint> _safePoints = [];
  List<HazardZone> _hazards = [];
  List<StalledPeer> _peers = [];
  List<CommunityShelter> _communityShelters = [];
  List<HazardZone> _hazardsHere = [];
  bool _zoneActive = false;
  Timer? _refreshTimer;
  bool _mapReady = false;
  bool _centredOnFix = false;

  @override
  void initState() {
    super.initState();
    // Paint from whatever is already known — the last fix any screen
    // obtained and the last layers this service fetched — so switching
    // back to this tab is instant. Everything below refreshes it in the
    // background. There is deliberately no full-screen spinner any more:
    // the map itself is the most useful thing on this screen, and it does
    // not need a GPS lock or a network round trip to start drawing.
    _fix = LocationService.lastFix;
    _safePoints = widget.supabaseService.cachedSafePoints ?? const [];
    _hazards = widget.supabaseService.cachedHazardZones ?? const [];
    _applyZoneActive();
    _load();
    // Peers and shelter availability both change on the order of minutes,
    // so a slow refresh is plenty and keeps this off the battery budget
    // that actually matters (the telemetry heartbeat in home_screen).
    _refreshTimer = Timer.periodic(const Duration(seconds: 45), (_) => _refreshLive());
  }

  void _applyZoneActive() {
    final match = _hazards.where((z) => z.zone == widget.zone);
    _zoneActive = match.isNotEmpty && match.first.active;
  }

  @override
  void dispose() {
    _refreshTimer?.cancel();
    _mapController.dispose();
    super.dispose();
  }

  /// Fires every source concurrently and lets each one land as it
  /// arrives. Nothing here is awaited in sequence on purpose: a GPS lock
  /// can take up to 8 seconds (and *throws* on timeout), and chaining the
  /// network fetches behind it meant the whole screen sat on a spinner
  /// for the sum of the two rather than the longer of them.
  void _load() {
    unawaited(_loadLastKnownFix());
    unawaited(_loadFix());
    unawaited(_loadSafePoints());
    unawaited(_loadHazards());
    unawaited(_refreshLive());
  }

  Future<void> _loadLastKnownFix() async {
    if (_fix != null) return; // already have something to draw
    final fix = await _locationService.getLastKnownFix();
    if (fix != null) _onFix(fix);
  }

  Future<void> _loadFix() async {
    try {
      final fix = await _locationService.getCurrentFix();
      if (fix != null) _onFix(fix);
    } catch (_) {
      // No fix (denied, disabled, or timed out). The map still draws, and
      // the India-default fallback below still gives the user something.
    }
  }

  void _onFix(LocationFix fix) {
    if (!mounted) return;
    setState(() => _fix = fix);
    _centreOnFix();
    unawaited(_loadHazardsHere());
  }

  /// The camera only follows the FIRST fix. After that the user owns the
  /// view — silently yanking the map back while someone is panning around
  /// looking for a way out would be worse than a slightly stale centre.
  void _centreOnFix() {
    final fix = _fix;
    if (!_mapReady || fix == null || _centredOnFix) return;
    _centredOnFix = true;
    _mapController.move(LatLng(fix.lat, fix.lng), 14);
  }

  Future<void> _loadSafePoints() async {
    try {
      final points = await widget.supabaseService.fetchSafePoints();
      if (mounted) setState(() => _safePoints = points);
    } catch (_) {
      // keep whatever was cached rather than blanking the map
    }
  }

  Future<void> _loadHazards() async {
    try {
      final zones = await widget.supabaseService.fetchHazardZones();
      if (!mounted) return;
      setState(() {
        _hazards = zones;
        _applyZoneActive();
      });
    } catch (_) {
      // same — a failed refresh must not erase a good previous answer
    }
  }

  Future<void> _loadHazardsHere() async {
    final fix = _fix;
    if (fix == null) return;
    try {
      final here = await widget.supabaseService.hazardAt(fix.lat, fix.lng);
      if (mounted) setState(() => _hazardsHere = here);
    } catch (_) {
      // leave the banner as-is
    }
  }

  /// The parts that change while the screen is open. Each runs
  /// concurrently and is independently guarded: peer awareness failing
  /// must not also wipe the shelter list, and neither should hold up a
  /// redraw of the other.
  Future<void> _refreshLive() async {
    // Keep trying for a position if we still don't have one — location
    // services can be off when the screen opens and switched on a moment
    // later, and without this the map would sit at the country view until
    // the user happened to leave the tab and come back.
    if (_fix == null) unawaited(_loadFix());

    final deviceId = widget.deviceId;
    if (deviceId == null) return;
    await Future.wait([
      _loadPeers(deviceId),
      _loadCommunityShelters(deviceId),
      _loadHazardsHere(),
    ]);
  }

  Future<void> _loadPeers(String deviceId) async {
    try {
      final peers = await widget.supabaseService.fetchNearbyPeers(deviceId);
      if (mounted) setState(() => _peers = peers);
    } catch (_) {
      if (mounted) setState(() => _peers = const []);
    }
  }

  Future<void> _loadCommunityShelters(String deviceId) async {
    try {
      final shelters = await widget.supabaseService.fetchNearbyShelters(deviceId);
      if (mounted) setState(() => _communityShelters = shelters);
    } catch (_) {
      // keep the previous list rather than emptying the map on one blip
    }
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
        if (_fix == null)
          Container(
            width: double.infinity,
            color: Colors.white12,
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
            child: const Row(
              children: [
                SizedBox(
                  width: 12,
                  height: 12,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white38),
                ),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Finding your location — the map is showing the whole country until then.',
                    style: TextStyle(color: Colors.white54, fontSize: 12),
                  ),
                ),
              ],
            ),
          )
        else if (!_fix!.isGpsQuality)
          Container(
            width: double.infinity,
            color: Colors.white12,
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
            child: const Text(
              'Coarse network-based location fix (no GPS lock) — position may be approximate.',
              style: TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
        // Peer awareness only runs inside an armed zone, so say what the
        // screen is doing when it finds nobody — an empty map with no
        // explanation reads as broken, which is exactly how this looked
        // before the visibility gate was fixed.
        if (_zoneActive || _peers.isNotEmpty)
          Container(
            width: double.infinity,
            color: Colors.white10,
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 16),
            child: Text(
              _peers.isEmpty
                  ? 'No one else within 150 m has been still long enough to show up here yet.'
                  : '${_peers.length} other ${_peers.length == 1 ? 'person is' : 'people are'} stuck within '
                      '${_peers.map((p) => p.distanceM).reduce(math.max)} m of you. '
                      'Positions are approximate and anonymous.',
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ),
        Expanded(
          flex: 3,
          child: FlutterMap(
            mapController: _mapController,
            options: MapOptions(
              initialCenter: center,
              initialZoom: _fix != null ? 14 : 5,
              // A fix that arrives after the map is built has to be moved
              // to through the controller — initialCenter only applies on
              // the very first build. Calling move() before the map is
              // attached throws, hence the ready flag.
              onMapReady: () {
                _mapReady = true;
                _centreOnFix();
              },
            ),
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
