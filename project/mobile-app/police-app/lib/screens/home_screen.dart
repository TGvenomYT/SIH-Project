import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import '../models/incident.dart';
import '../models/safe_point.dart';
import '../models/risk_zone.dart';
import '../services/supabase_service.dart';
import '../widgets/incident_tile.dart';
import '../widgets/incident_actions.dart';
import '../theme/app_theme.dart';

/// No pg_cron on the shared Supabase instance (see project/db/README.md) —
/// this app is one of several clients expected to poll the idempotent
/// cluster-detection/escalation RPCs on an interval while it's open.
const _pollInterval = Duration(seconds: 25);

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _svc = SupabaseService.instance;
  List<Incident> _incidents = [];
  List<SafePoint> _safePoints = [];
  List<RiskZone> _zones = [];
  bool _loading = true;
  String? _error;
  Timer? _pollTimer;
  late final dynamic _incidentsChannel;
  late final dynamic _zonesChannel;

  @override
  void initState() {
    super.initState();
    _refresh();
    _incidentsChannel = _svc.subscribeIncidents(_refresh);
    _zonesChannel = _svc.subscribeRiskZones(_refresh);
    _pollTimer = Timer.periodic(_pollInterval, (_) async {
      try {
        await _svc.detectStillnessClusters();
        await _svc.escalateStale();
      } catch (_) {
        // best-effort background poll; a transient failure here shouldn't
        // interrupt the officer's session, next tick will retry.
      }
      _refresh();
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _incidentsChannel.unsubscribe();
    _zonesChannel.unsubscribe();
    super.dispose();
  }

  Future<void> _refresh() async {
    try {
      final incidents = await _svc.fetchIncidents();
      final safePoints = await _svc.fetchSafePoints();
      final zones = await _svc.fetchRiskZones();
      if (!mounted) return;
      _notifyIncidentChanges(_incidents, incidents);
      setState(() {
        _incidents = incidents;
        _safePoints = safePoints;
        _zones = zones;
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = e.toString();
      });
    }
  }

  /// Diffs against the previous fetch — this runs from the realtime
  /// subscription, the 25s poll, and pull-to-refresh alike, so a full-list
  /// comparison is the only signal that works across all three. Only
  /// toasts a brand-new active incident or a further escalation; skips the
  /// first call after login (`previous` empty) so existing incidents don't
  /// all toast at once, and skips ordinary status changes since those are
  /// the officer's own actions, not new information. Addresses the known
  /// gap where a realtime-triggered rebuild could silently reset the
  /// officer's tab with no visible cue (see this screen's own history).
  void _notifyIncidentChanges(List<Incident> previous, List<Incident> next) {
    if (previous.isEmpty) return;
    final prevById = {for (final i in previous) i.id: i};
    for (final inc in next) {
      final before = prevById[inc.id];
      final zone = (inc.zone?.isNotEmpty ?? false) ? inc.zone! : 'unknown zone';
      if (before == null) {
        if (!inc.isActive) continue;
        switch (inc.source) {
          case 'cluster':
            _showIncidentToast('New distress cluster in $zone', AppColors.cluster);
            break;
          case 'sos':
            _showIncidentToast('New SOS in $zone', AppColors.sos);
            break;
          default:
            _showIncidentToast('New bystander report in $zone', AppColors.bystander);
        }
      } else if (inc.escalationLevel > before.escalationLevel) {
        _showIncidentToast('Escalated ×${inc.escalationLevel} in $zone', AppColors.beacon);
      }
    }
  }

  void _showIncidentToast(String message, Color dotColor) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.panel,
        duration: const Duration(seconds: 5),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(8),
          side: const BorderSide(color: AppColors.panelBorder),
        ),
        content: Row(
          children: [
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(message, style: const TextStyle(color: AppColors.ink))),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: AppColors.panel,
          title: Row(
            children: const [
              BrandMark(size: 28),
              SizedBox(width: 10),
              Expanded(
                child: Text('SafeSphere', overflow: TextOverflow.ellipsis),
              ),
            ],
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.logout),
              tooltip: 'Sign out',
              onPressed: () => _svc.signOut(),
            ),
          ],
          bottom: const TabBar(tabs: [
            Tab(text: 'Active', icon: Icon(Icons.warning_amber)),
            Tab(text: 'Map', icon: Icon(Icons.map)),
            Tab(text: 'Resolved', icon: Icon(Icons.history)),
            Tab(text: 'Zones', icon: Icon(Icons.shield)),
          ]),
        ),
        body: AppBackground(
          child: _loading
              ? const Center(child: CircularProgressIndicator())
              : _error != null
                  ? Center(child: Text('Error: $_error'))
                  : TabBarView(children: [
                      _activeTab(),
                      _mapTab(),
                      _resolvedTab(),
                      _zonesTab(),
                    ]),
        ),
      ),
    );
  }

  Widget _activeTab() {
    final active = _incidents.where((i) => i.isActive).toList();
    if (active.isEmpty) {
      return const _EmptyState(icon: Icons.verified_user_rounded, text: 'No active incidents.');
    }
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView.builder(
        itemCount: active.length,
        itemBuilder: (context, idx) => FadeSlideIn(
          key: ValueKey(active[idx].id),
          delay: Duration(milliseconds: 60 * idx),
          child: IncidentTile(
            incident: active[idx],
            onTap: () => showIncidentSheet(context, active[idx], _refresh),
          ),
        ),
      ),
    );
  }

  Widget _resolvedTab() {
    final cutoff = DateTime.now().subtract(const Duration(hours: 2));
    final resolved = _incidents
        .where((i) => i.status == 'resolved' && (i.resolvedAt?.isAfter(cutoff) ?? false))
        .toList();
    if (resolved.isEmpty) {
      return const _EmptyState(icon: Icons.history_rounded, text: 'No incidents resolved in the last 2 hours.');
    }
    return ListView.builder(
      itemCount: resolved.length,
      itemBuilder: (context, idx) => FadeSlideIn(
        key: ValueKey(resolved[idx].id),
        delay: Duration(milliseconds: 60 * idx),
        child: IncidentTile(
          incident: resolved[idx],
          onTap: () => showIncidentSheet(context, resolved[idx], _refresh),
        ),
      ),
    );
  }

  Widget _mapTab() {
    final markers = <Marker>[];
    for (final i in _incidents.where((i) => i.isActive && i.lat != null && i.lng != null)) {
      markers.add(Marker(
        point: LatLng(i.lat!, i.lng!),
        width: 36,
        height: 36,
        child: GestureDetector(
          onTap: () => showIncidentSheet(context, i, _refresh),
          child: Icon(Icons.location_on, color: sourceColor[i.source] ?? Colors.grey, size: 36),
        ),
      ));
    }
    for (final sp in _safePoints) {
      markers.add(Marker(
        point: LatLng(sp.lat, sp.lng),
        width: 28,
        height: 28,
        child: Icon(
          sp.type == 'hospital' ? Icons.local_hospital : Icons.home_work,
          color: sp.type == 'hospital' ? const Color(0xFFEF5B5B) : const Color(0xFF59C46B),
        ),
      ));
    }
    return FlutterMap(
      options: const MapOptions(initialCenter: LatLng(20.5937, 78.9629), initialZoom: 5),
      children: [
        TileLayer(
          urlTemplate: 'https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png',
          userAgentPackageName: 'com.flatlinemesh.police_app',
        ),
        MarkerLayer(markers: markers),
      ],
    );
  }

  Widget _zonesTab() {
    return ListView(
      children: [
        const Padding(
          padding: EdgeInsets.all(12),
          child: Text(
            'Zone activation is managed from the authority web dashboard. '
            'This is a read-only field view — layer-1 stillness clustering only '
            'arms in zones marked active here.',
            style: TextStyle(color: Colors.grey),
          ),
        ),
        ..._zones.map((z) => ListTile(
              leading: Icon(
                z.active ? Icons.warning : Icons.check_circle_outline,
                color: z.active ? _severityColor(z.severity) : Colors.grey,
              ),
              title: Text(z.zone),
              subtitle: Text(z.active ? 'Active — severity: ${z.severity}' : 'Not currently at risk'),
            )),
      ],
    );
  }

  Color _severityColor(String severity) {
    switch (severity) {
      case 'severe':
        return Colors.redAccent;
      case 'warning':
        return Colors.orangeAccent;
      default:
        return Colors.yellowAccent;
    }
  }
}

class _EmptyState extends StatelessWidget {
  final IconData icon;
  final String text;
  const _EmptyState({required this.icon, required this.text});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 40, color: AppColors.inkFaint),
          const SizedBox(height: 12),
          Text(text, style: const TextStyle(color: AppColors.inkSoft)),
        ],
      ),
    );
  }
}
