import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/incident.dart';
import '../models/safe_point.dart';
import '../models/risk_zone.dart';
import 'mesh_transmission_service.dart';

/// Anonymous-session identity + fl_devices telemetry + safe-point/risk-zone
/// reads. Anonymous auth is signed in exactly once and then persists forever
/// (Supabase Flutter SDK persists the session locally) — victims never see a
/// password screen.
class SupabaseService {
  final SupabaseClient client = Supabase.instance.client;
  late final MeshTransmissionService transmission = MeshTransmissionService(client);

  static const _deviceIdKey = 'fl_device_id';

  Future<void> ensureSignedIn() async {
    if (client.auth.currentSession == null) {
      await client.auth.signInAnonymously();
    }
  }

  String get uid => client.auth.currentUser!.id;

  /// One fl_devices row per install. The row id is cached locally (not
  /// re-derived from a query) so repeated upserts always hit the same row
  /// even before the first network round trip completes.
  Future<String> ensureDeviceRow({required String zone, required double lat, required double lng}) async {
    final prefs = await SharedPreferences.getInstance();
    String? deviceId = prefs.getString(_deviceIdKey);

    final nowIso = DateTime.now().toUtc().toIso8601String();

    if (deviceId != null) {
      await client.from('fl_devices').update({
        'zone': zone,
        'lat': lat,
        'lng': lng,
        'last_touch_at': nowIso,
        'last_motion_at': nowIso,
      }).eq('id', deviceId);
      return deviceId;
    }

    final inserted = await client
        .from('fl_devices')
        .insert({
          'owner_id': uid,
          'label': 'Public app',
          'zone': zone,
          'lat': lat,
          'lng': lng,
          'last_touch_at': nowIso,
          'last_motion_at': nowIso,
        })
        .select('id')
        .single();
    deviceId = inserted['id'] as String;
    await prefs.setString(_deviceIdKey, deviceId);
    return deviceId;
  }

  Future<void> touchDevice(
    String deviceId, {
    DateTime? motionAt,
    double? lat,
    double? lng,
    bool? isCharging,
    bool touch = false,
  }) async {
    final nowIso = DateTime.now().toUtc().toIso8601String();
    await client.from('fl_devices').update({
      // LOOPHOLE FIX (2026-09-02, part C): last_touch_at previously got
      // stamped unconditionally on every call — including the 60s
      // background heartbeat tick, regardless of whether the user
      // actually touched the phone. Since that heartbeat runs as long as
      // the app process is alive (the mesh/telemetry foreground service
      // keeps it alive in the background), last_touch_at effectively
      // NEVER went stale for a real running instance — meaning
      // fl_stalled_devices's touch-staleness check could never fire for
      // a genuinely unconscious victim whose phone still had the app
      // running, only for synthetic/seeded demo data. Now `touch` must
      // be explicitly passed true, reserved for a real signal — see
      // didChangeAppLifecycleState in home_screen.dart, the only caller
      // that passes it.
      if (touch) 'last_touch_at': nowIso,
      if (motionAt != null) 'last_motion_at': motionAt.toUtc().toIso8601String(),
      // Layer-1 clustering keys off fl_devices.lat/lng directly — without
      // refreshing this periodically, a victim who moves after opening the
      // app keeps reporting their original position forever, undermining
      // the very data the false-positive/clustering fix depends on.
      if (lat != null) 'lat': lat,
      if (lng != null) 'lng': lng,
      // LOOPHOLE FIX (2026-09-02): a charging phone is excluded from
      // stillness clustering server-side (fl_stalled_devices) — a phone
      // left on a charger, away from its owner, is a weak "victim" signal.
      if (isCharging != null) 'is_charging': isCharging,
    }).eq('id', deviceId);
  }

  Future<List<SafePoint>> fetchSafePoints() async {
    final rows = await client.from('fl_safe_points').select();
    return (rows as List).map((r) => SafePoint.fromJson(r as Map<String, dynamic>)).toList();
  }

  Future<List<RiskZone>> fetchRiskZones() async {
    final rows = await client.from('fl_risk_zones').select();
    return (rows as List).map((r) => RiskZone.fromJson(r as Map<String, dynamic>)).toList();
  }

  /// The victim's confirm/deny action for a check-in-gated cluster
  /// incident — 'help' is the "second SOS button" (see
  /// project/db/schema.sql's fl_respond_checkin for exactly what each
  /// response does server-side).
  Future<IncidentStatus> respondCheckin({
    required String incidentId,
    required String deviceId,
    required String response,
  }) async {
    final row = await client.rpc('fl_respond_checkin', params: {
      'p_incident_id': incidentId,
      'p_device_id': deviceId,
      'p_response': response,
    });
    return IncidentStatus.fromJson(row as Map<String, dynamic>);
  }

  Future<IncidentStatus> fetchIncidentStatus(String id) async {
    final row = await client.from('fl_incidents').select('id, status, cancel_requested_at').eq('id', id).single();
    return IncidentStatus.fromJson(row);
  }

  /// Live status for one incident row — used so the SOS/bystander screens
  /// show the true server-resolved outcome of a report/cancel race instead
  /// of guessing from whichever local RPC call happens to return last.
  RealtimeChannel watchIncident(String id, void Function(IncidentStatus) onChange) {
    final channel = client.channel('incident_$id');
    channel
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'fl_incidents',
          filter: PostgresChangeFilter(type: PostgresChangeFilterType.eq, column: 'id', value: id),
          callback: (payload) {
            final rec = payload.newRecord;
            if (rec.isNotEmpty) onChange(IncidentStatus.fromJson(rec));
          },
        )
        .subscribe();
    return channel;
  }
}
