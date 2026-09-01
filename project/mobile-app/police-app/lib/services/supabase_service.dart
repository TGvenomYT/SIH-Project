import 'package:supabase_flutter/supabase_flutter.dart';
import '../models/incident.dart';
import '../models/safe_point.dart';
import '../models/risk_zone.dart';

/// Thin wrapper around the Supabase client scoped to this app's contract
/// with the `fl_`-prefixed schema (see project/db/schema.sql). All
/// fl_incidents writes go through RPCs — never a direct table write — so
/// the idempotency/precedence rules encoded server-side can't be bypassed.
class SupabaseService {
  SupabaseService._();
  static final SupabaseService instance = SupabaseService._();

  SupabaseClient get _client => Supabase.instance.client;

  User? get currentUser => _client.auth.currentUser;
  Stream<AuthState> get authStateChanges => _client.auth.onAuthStateChange;

  Future<void> signUpOfficer({
    required String email,
    required String password,
    required String fullName,
    String? badgeId,
    String? station,
  }) async {
    final res = await _client.auth.signUp(email: email, password: password);
    final user = res.user;
    if (user == null) {
      throw Exception('Sign up did not return a user — check email confirmation settings.');
    }
    await _client.from('fl_profiles').insert({
      'id': user.id,
      'full_name': fullName,
      if (badgeId != null && badgeId.isNotEmpty) 'badge_id': badgeId,
      if (station != null && station.isNotEmpty) 'station': station,
    });
  }

  Future<void> signIn({required String email, required String password}) async {
    await _client.auth.signInWithPassword(email: email, password: password);
  }

  Future<void> signOut() => _client.auth.signOut();

  /// True once the signed-in auth user also has an fl_profiles row —
  /// required before any officer-only RPC will succeed
  /// (fl_require_officer() checks this server-side too).
  Future<bool> hasOfficerProfile() async {
    final uid = currentUser?.id;
    if (uid == null) return false;
    final row = await _client.from('fl_profiles').select('id').eq('id', uid).maybeSingle();
    return row != null;
  }

  /// signUpOfficer() inserts the fl_profiles row itself, in a separate
  /// call AFTER auth.signUp() resolves — but _AuthGate's SIGNED_IN handler
  /// (main.dart) can fire and call this before that insert has actually
  /// landed, which would otherwise show a false "profile incomplete, sign
  /// out and sign up again" screen right after a successful signup (same
  /// class of race confirmed and fixed in the sibling web dashboard).
  /// Retry briefly before concluding there's genuinely no profile.
  Future<bool> hasOfficerProfileWithRetry() async {
    for (var attempt = 0; attempt < 5; attempt++) {
      if (await hasOfficerProfile()) return true;
      await Future.delayed(const Duration(milliseconds: 400));
    }
    return false;
  }

  Future<List<Incident>> fetchIncidents() async {
    final rows = await _client
        .from('fl_incidents')
        .select()
        .order('escalation_level', ascending: false)
        .order('reported_at', ascending: false);
    return (rows as List).map((r) => Incident.fromJson(r as Map<String, dynamic>)).toList();
  }

  Future<List<SafePoint>> fetchSafePoints() async {
    final rows = await _client.from('fl_safe_points').select();
    return (rows as List).map((r) => SafePoint.fromJson(r as Map<String, dynamic>)).toList();
  }

  Future<List<RiskZone>> fetchRiskZones() async {
    final rows = await _client.from('fl_risk_zones').select().order('zone');
    return (rows as List).map((r) => RiskZone.fromJson(r as Map<String, dynamic>)).toList();
  }

  Future<void> acknowledge(String id) => _client.rpc('fl_acknowledge_incident', params: {'p_id': id});
  Future<void> dispatch(String id) => _client.rpc('fl_dispatch_incident', params: {'p_id': id});
  Future<void> resolve(String id) => _client.rpc('fl_resolve_incident', params: {'p_id': id});
  Future<void> reopen(String id) => _client.rpc('fl_reopen_incident', params: {'p_id': id});

  /// Idempotent — safe to call redundantly from multiple open clients.
  /// There is no server-side cron on this shared instance, so callers are
  /// expected to poll this (and [escalateStale]) on an interval.
  Future<void> detectStillnessClusters() => _client.rpc('fl_detect_stillness_clusters');
  Future<void> escalateStale() => _client.rpc('fl_escalate_stale_incidents');

  RealtimeChannel subscribeIncidents(void Function() onChange) {
    return _client
        .channel('public:fl_incidents')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'fl_incidents',
          callback: (payload) => onChange(),
        )
        .subscribe();
  }

  RealtimeChannel subscribeRiskZones(void Function() onChange) {
    return _client
        .channel('public:fl_risk_zones')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'fl_risk_zones',
          callback: (payload) => onChange(),
        )
        .subscribe();
  }
}
