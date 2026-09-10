import 'dart:async';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/community_shelter.dart';
import '../models/hazard_zone.dart';
import '../models/incident.dart';
import '../models/safe_point.dart';
import '../models/risk_zone.dart';
import 'mesh_transmission_service.dart';
import 'outbox_service.dart';

/// Anonymous-session identity + fl_devices telemetry + safe-point/risk-zone
/// reads. Anonymous auth is signed in exactly once and then persists forever
/// (Supabase Flutter SDK persists the session locally) — victims never see a
/// password screen.
class SupabaseService {
  final SupabaseClient client = Supabase.instance.client;
  late final MeshTransmissionService transmission = MeshTransmissionService(client);

  /// Durable retry queue in front of every send — see outbox_service.dart.
  late final OutboxService outbox = OutboxService(TransmissionOutboxSender(transmission, client));

  static const _deviceIdKey = 'fl_device_id';

  /// Last successfully fetched map layers. This service outlives every
  /// screen, so a tab switch back to the map can paint from these
  /// immediately and refresh in the background, instead of showing a
  /// spinner while it re-fetches what it just had.
  List<SafePoint>? cachedSafePoints;
  List<HazardZone>? cachedHazardZones;

  /// Restores anything left queued from a previous run and starts the
  /// retry pump. Called once at launch, before any UI can send: an SOS
  /// the phone failed to deliver yesterday evening is still worth
  /// delivering this morning, and the user should not have to re-tap it.
  Future<void> startOutbox() async {
    await outbox.load();
    outbox.start();
    // A packet this device picked up over the mesh but couldn't pass on
    // stays with it and keeps retrying, instead of dying with the radio
    // link it arrived on.
    transmission.onUndeliverableRelay = (packet, hopCount) {
      final id = packet['id'];
      final lat = packet['lat'];
      final lng = packet['lng'];
      if (id is! String || lat is! num || lng is! num) return;
      unawaited(outbox.enqueueReport(
        id: id,
        source: packet['source'] as String? ?? 'sos',
        lat: lat.toDouble(),
        lng: lng.toDouble(),
        accuracyM: (packet['accuracy_m'] as num?)?.toDouble(),
        zone: packet['zone'] as String?,
        deviceId: packet['device_id'] as String?,
        tags: (packet['tags'] as List?)?.cast<String>(),
        note: packet['note'] as String?,
        hopCount: hopCount,
      ));
    };
    unawaited(outbox.drain());
  }

  Future<void> ensureSignedIn() async {
    if (client.auth.currentSession == null) {
      await client.auth.signInAnonymously();
    }
  }

  /// Throws if there is no session. Callers that need it must
  /// `await ensureSignedIn()` first — startup no longer guarantees a
  /// session, because the app is allowed to launch offline.
  String get uid => client.auth.currentUser!.id;

  /// One fl_devices row per install. The row id is cached locally (not
  /// re-derived from a query) so repeated upserts always hit the same row
  /// even before the first network round trip completes.
  Future<String> ensureDeviceRow({required String zone, required double lat, required double lng}) async {
    final prefs = await SharedPreferences.getInstance();
    String? deviceId = prefs.getString(_deviceIdKey);

    final nowIso = DateTime.now().toUtc().toIso8601String();

    if (deviceId != null) {
      // .select() so we can tell "updated my row" from "updated nothing".
      // RLS makes an update to a row this session doesn't own a silent
      // no-op, not an error, so without this check a phone whose cached
      // id no longer matches its session (anonymous session rotated, app
      // data restored onto a different install, row deleted server-side)
      // would keep pointing at a device row it can't touch: telemetry
      // silently stops updating, and every "what's near me" RPC — which
      // authenticates by device ownership — starts failing with "not your
      // device" forever. Found on-device 2026-09-05 while testing the
      // shelter tab against the public API.
      final updated = await client.from('fl_devices').update({
        'zone': zone,
        'lat': lat,
        'lng': lng,
        'last_touch_at': nowIso,
        'last_motion_at': nowIso,
      }).eq('id', deviceId).select('id');
      if ((updated as List).isNotEmpty) return deviceId;
      await prefs.remove(_deviceIdKey); // stale — fall through and mint a fresh row
    }

    // May be the first successful network call of the session if the app
    // launched offline, so make sure we actually have one before using uid.
    await ensureSignedIn();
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
      'lat': ?lat,
      'lng': ?lng,
      // LOOPHOLE FIX (2026-09-02): a charging phone is excluded from
      // stillness clustering server-side (fl_stalled_devices) — a phone
      // left on a charger, away from its owner, is a weak "victim" signal.
      'is_charging': ?isCharging,
    }).eq('id', deviceId);
  }

  Future<List<SafePoint>> fetchSafePoints() async {
    final rows = await client.from('fl_safe_points').select();
    final points = (rows as List).map((r) => SafePoint.fromJson(r as Map<String, dynamic>)).toList();
    cachedSafePoints = points;
    return points;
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

  /// Two-sided resolution: a responder proposes closing the incident
  /// ('resolve_pending'); the victim confirms here. safe=true registers it
  /// resolved (the "won" path); safe=false sends it back to 'dispatched'
  /// because the victim reports they are still in danger.
  Future<IncidentStatus> confirmResolution({
    required String incidentId,
    required bool safe,
  }) async {
    final row = await client.rpc('fl_confirm_resolution', params: {
      'p_id': incidentId,
      'p_safe': safe,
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

  // ── Dynamic hazard overlay ────────────────────────────────
  /// Zone footprints + whether each is hot right now. Single source of
  /// truth shared with the dashboard (fl_hazard_zones()), so neither has
  /// its own copy of the window/active logic to drift.
  Future<List<HazardZone>> fetchHazardZones() async {
    final rows = await client.rpc('fl_hazard_zones');
    final zones = (rows as List).map((r) => HazardZone.fromJson(r as Map<String, dynamic>)).toList();
    cachedHazardZones = zones;
    return zones;
  }

  /// Which armed hazard footprints (if any) contain this point.
  Future<List<HazardZone>> hazardAt(double lat, double lng) async {
    final rows = await client.rpc('fl_hazard_at', params: {'p_lat': lat, 'p_lng': lng});
    return (rows as List)
        .map((r) => HazardZone.fromJson({...r as Map<String, dynamic>, 'active': true, 'hazard_now': true}))
        .toList();
  }

  // ── Victim-to-victim awareness ────────────────────────────
  /// Anonymised stalled neighbours within ~150m. Returns an empty list
  /// (never an error) whenever the mutual-awareness preconditions aren't
  /// met server-side — this device not stalled, or its zone not armed.
  Future<List<StalledPeer>> fetchNearbyPeers(String deviceId, {int radiusM = 150}) async {
    final rows = await client.rpc('fl_nearby_stalled_peers', params: {
      'p_device_id': deviceId,
      'p_radius_m': radiusM,
    });
    return (rows as List).map((r) => StalledPeer.fromJson(r as Map<String, dynamic>)).toList();
  }

  // ── Community shelters ────────────────────────────────────
  Future<List<CommunityShelter>> fetchNearbyShelters(String deviceId, {int radiusM = 3000}) async {
    final rows = await client.rpc('fl_nearby_shelters', params: {
      'p_device_id': deviceId,
      'p_radius_m': radiusM,
    });
    return (rows as List).map((r) => CommunityShelter.fromJson(r as Map<String, dynamic>)).toList();
  }

  /// This account's own shelter row, or null if they've never offered one.
  Future<MyShelter?> fetchMyShelter() async {
    await ensureSignedIn();
    final rows = await client.from('fl_community_shelters').select().eq('owner_id', uid).limit(1);
    final list = rows as List;
    return list.isEmpty ? null : MyShelter.fromJson(list.first as Map<String, dynamic>);
  }

  Future<MyShelter> registerShelter({
    required String? deviceId,
    required String label,
    required double lat,
    required double lng,
    String? zone,
    int? capacity,
    String? contactNote,
  }) async {
    final row = await client.rpc('fl_register_shelter', params: {
      'p_device_id': deviceId,
      'p_label': label,
      'p_lat': lat,
      'p_lng': lng,
      'p_zone': zone,
      'p_capacity': capacity,
      'p_contact_note': contactNote,
    });
    return MyShelter.fromJson(row as Map<String, dynamic>);
  }

  Future<MyShelter> setShelterStatus(String shelterId, String status) async {
    final row = await client.rpc('fl_set_shelter_status', params: {
      'p_shelter_id': shelterId,
      'p_status': status,
    });
    return MyShelter.fromJson(row as Map<String, dynamic>);
  }

  Future<ShelterRequest> requestShelter({
    required String shelterId,
    required String? deviceId,
    int partySize = 1,
    String? note,
  }) async {
    final row = await client.rpc('fl_request_shelter', params: {
      'p_shelter_id': shelterId,
      'p_device_id': deviceId,
      'p_party_size': partySize,
      'p_note': note,
    });
    return ShelterRequest.fromJson(row as Map<String, dynamic>);
  }

  Future<void> cancelShelterRequest(String requestId) async {
    await client.rpc('fl_cancel_shelter_request', params: {'p_request_id': requestId});
  }

  /// Incoming asks for space at this account's own shelter.
  Future<List<ShelterRequest>> fetchMyShelterRequests() async {
    final rows = await client.rpc('fl_my_shelter_requests');
    return (rows as List).map((r) => ShelterRequest.fromJson(r as Map<String, dynamic>)).toList();
  }

  Future<void> respondShelterRequest(String requestId, {required bool approve}) async {
    await client.rpc('fl_respond_shelter_request', params: {
      'p_request_id': requestId,
      'p_approve': approve,
    });
  }
}
