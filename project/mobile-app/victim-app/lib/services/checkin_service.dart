import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

/// Layer 1.5: human-in-the-loop check-in for an ambiguous stillness
/// cluster (see project/db/schema.sql's fl_detect_stillness_clusters /
/// fl_respond_checkin). This device is watching for a 'cluster' incident
/// that lists its own device id in member_device_ids, has
/// checkin_requested_at set, and is still 'new'/'acknowledged'.
///
/// No FCM/push infrastructure involved — this rides the same live
/// Realtime connection the app already keeps open (e.g. for watching an
/// SOS's status). That's the real constraint to know about: it only
/// fires while this app's process is still alive (foregrounded, or
/// backgrounded but not yet killed by the OS) to receive the event.
/// A phone the OS has fully killed won't show this alert — but a
/// stillness cluster requires 3+ devices, so the odds every one of them
/// gets killed simultaneously are low; the existing escalation timeout
/// (fl_escalate_stale_incidents) still reaches officers either way if
/// nobody answers. A guaranteed wake-a-killed-app mechanism needs FCM,
/// which stays out of scope — see the README's "Known gaps."
class CheckinPrompt {
  final String incidentId;
  final String zone;
  CheckinPrompt({required this.incidentId, required this.zone});
}

class CheckinService {
  final SupabaseClient _client;
  final String _deviceId;
  final _plugin = FlutterLocalNotificationsPlugin();

  // Notified-or-answered this session — avoids re-alerting on every
  // ~25-30s re-poll of the same still-unanswered incident. Doesn't
  // survive an app restart; a re-prompt after a restart is a mild
  // redundancy, not a safety gap (erring toward re-asking beats silently
  // dropping it).
  final _handled = <String>{};

  RealtimeChannel? _channel;
  final _promptController = StreamController<CheckinPrompt>.broadcast();
  Stream<CheckinPrompt> get prompts => _promptController.stream;

  CheckinService(this._client, this._deviceId);

  Future<void> start() async {
    await _initNotifications();
    _channel = _client
        .channel('checkin_watch')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'fl_incidents',
          callback: _onIncidentChange,
        )
        .subscribe();
    // Catch-up query: the live subscription above only sees events from
    // this moment on. If the app process was killed/restarted (OS
    // background kill, or just a fresh launch) while a check-in was
    // requested, that incident would otherwise stay invisible forever —
    // this closes that gap by checking for any already-pending one on
    // every start(), not just relying on the live feed going forward.
    await _checkExistingPrompts();
  }

  Future<void> _checkExistingPrompts() async {
    try {
      final alreadyAnswered = await _client.from('fl_incident_checkins').select('incident_id').eq('device_id', _deviceId);
      final answeredIds = (alreadyAnswered as List).map((r) => r['incident_id'] as String).toSet();

      final rows = await _client
          .from('fl_incidents')
          .select()
          .eq('source', 'cluster')
          .not('checkin_requested_at', 'is', null)
          .inFilter('status', ['new', 'acknowledged']);
      for (final row in (rows as List).cast<Map<String, dynamic>>()) {
        if (answeredIds.contains(row['id'])) continue;
        _handleIncidentRow(row);
      }
    } catch (_) {
      // Best-effort — the live subscription above still covers anything
      // detected from this point forward even if this catch-up fails.
    }
  }

  void dispose() {
    if (_channel != null) _client.removeChannel(_channel!);
    _promptController.close();
  }

  Future<void> _initNotifications() async {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await _plugin.initialize(
      settings: const InitializationSettings(android: androidInit),
      onDidReceiveNotificationResponse: (details) {
        final payload = details.payload;
        if (payload == null) return;
        final parts = payload.split('|');
        if (parts.length < 2) return;
        _promptController.add(CheckinPrompt(incidentId: parts[0], zone: parts.sublist(1).join('|')));
      },
    );
    final androidImpl = _plugin.resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
    await androidImpl?.requestNotificationsPermission();
    await androidImpl?.createNotificationChannel(const AndroidNotificationChannel(
      'checkin_alerts',
      'Safety check-ins',
      description: 'Are-you-safe prompts when a stillness cluster forms nearby',
      importance: Importance.max,
      playSound: true,
      enableVibration: true,
    ));
  }

  void _onIncidentChange(PostgresChangePayload payload) => _handleIncidentRow(payload.newRecord);

  void _handleIncidentRow(Map<String, dynamic> rec) {
    if (rec.isEmpty) return;
    if (rec['source'] != 'cluster') return;
    if (rec['checkin_requested_at'] == null) return;
    final status = rec['status'] as String?;
    if (status != 'new' && status != 'acknowledged') return;

    final id = rec['id'] as String?;
    if (id == null || _handled.contains(id)) return;

    final members = (rec['member_device_ids'] as List?)?.cast<dynamic>().map((e) => e.toString()) ?? const <String>[];
    if (!members.contains(_deviceId)) return;

    _handled.add(id);
    final zone = rec['zone'] as String? ?? 'your area';
    _showNotification(id, zone);
    _promptController.add(CheckinPrompt(incidentId: id, zone: zone));
  }

  /// Call after a response is recorded so a stale duplicate event
  /// (e.g. the next poll's UPDATE, still carrying the same
  /// checkin_requested_at) can't re-open the prompt for this device.
  void markHandled(String incidentId) => _handled.add(incidentId);

  Future<void> _showNotification(String incidentId, String zone) async {
    const androidDetails = AndroidNotificationDetails(
      'checkin_alerts',
      'Safety check-ins',
      channelDescription: 'Are-you-safe prompts when a stillness cluster forms nearby',
      importance: Importance.max,
      priority: Priority.max,
      category: AndroidNotificationCategory.alarm,
      fullScreenIntent: false,
      ongoing: true,
      autoCancel: false,
    );
    await _plugin.show(
      id: incidentId.hashCode,
      title: 'Are you safe?',
      body: 'Several phones near you in $zone have gone still. Tap to confirm.',
      notificationDetails: const NotificationDetails(android: androidDetails),
      payload: '$incidentId|$zone',
    );
  }

  Future<void> dismissNotification(String incidentId) => _plugin.cancel(id: incidentId.hashCode);
}
