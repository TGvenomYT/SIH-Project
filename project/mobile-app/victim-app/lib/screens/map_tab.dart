import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../models/risk_zone.dart';
import '../models/safe_point.dart';
import '../services/location_service.dart';
import '../services/supabase_service.dart';

/// "You are here" minimap: live/fallback position, nearby shelters/
/// hospitals with distances, and a banner if the victim's own ward is a
/// currently-active flood-risk zone. Raw OSM tiles for MVP (paid tile
/// provider key intentionally left blank — see .env.example).
class MapTab extends StatefulWidget {
  final SupabaseService supabaseService;
  final String zone;
  const MapTab({super.key, required this.supabaseService, required this.zone});

  @override
  State<MapTab> createState() => _MapTabState();
}

class _MapTabState extends State<MapTab> {
  final _locationService = LocationService();
  LocationFix? _fix;
  List<SafePoint> _safePoints = [];
  bool _zoneActive = false;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final results = await Future.wait([
      _locationService.getCurrentFix(),
      widget.supabaseService.fetchSafePoints(),
      widget.supabaseService.fetchRiskZones(),
    ]);
    if (!mounted) return;
    final zones = results[2] as List<RiskZone>;
    final match = zones.where((z) => z.zone == widget.zone);
    setState(() {
      _fix = results[0] as LocationFix?;
      _safePoints = results[1] as List<SafePoint>;
      _zoneActive = match.isNotEmpty && match.first.active;
      _loading = false;
    });
  }

  double _distanceM(LocationFix from, SafePoint to) {
    const R = 6371000.0;
    double toRad(double d) => d * math.pi / 180;
    final dLat = toRad(to.lat - from.lat);
    final dLng = toRad(to.lng - from.lng);
    final a = math.pow(math.sin(dLat / 2), 2) +
        math.cos(toRad(from.lat)) * math.cos(toRad(to.lat)) * math.pow(math.sin(dLng / 2), 2);
    return 2 * R * math.asin(math.sqrt(a));
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

    final center = _fix != null ? LatLng(_fix!.lat, _fix!.lng) : const LatLng(20.5937, 78.9629);
    final sorted = [..._safePoints]
      ..sort((a, b) {
        if (_fix == null) return 0;
        return _distanceM(_fix!, a).compareTo(_distanceM(_fix!, b));
      });

    return Column(
      children: [
        if (_zoneActive)
          Container(
            width: double.infinity,
            color: const Color(0xFFE2603F),
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
            child: Text(
              'Active flood-risk zone: ${widget.zone}',
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
            ),
          ),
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
        Expanded(
          flex: 3,
          child: FlutterMap(
            options: MapOptions(initialCenter: center, initialZoom: _fix != null ? 14 : 5),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'com.flatlinemesh.victim_app',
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
              final dist = _fix != null ? _distanceM(_fix!, sp) : null;
              return ListTile(
                leading: Icon(sp.type == 'shelter' ? Icons.home_work : Icons.local_hospital,
                    color: sp.type == 'shelter' ? const Color(0xFF59C46B) : const Color(0xFFEF5B5B)),
                title: Text(sp.name, style: const TextStyle(color: Colors.white)),
                subtitle: Text(sp.type, style: const TextStyle(color: Colors.white54)),
                trailing: dist != null
                    ? Text('${(dist / 1000).toStringAsFixed(1)} km', style: const TextStyle(color: Colors.white70))
                    : null,
              );
            },
          ),
        ),
      ],
    );
  }
}
