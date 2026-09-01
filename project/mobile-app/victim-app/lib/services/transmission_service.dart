import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/incident.dart';

/// Abstraction over "how a report/cancel actually leaves the device."
/// Only [DirectTransmissionService] (straight Supabase RPC over
/// WiFi/cellular) is implemented for this MVP — SMS (Exotel) and BLE mesh
/// (LocalLink) are on hold (see project/docs/third-party-apis.md) but the
/// schema already carries `transport`/`hop_count` on fl_incidents, so a
/// future SmsTransmissionService / MeshTransmissionService can implement
/// this same interface without touching the SOS/bystander flow above it.
abstract class TransmissionService {
  Future<IncidentStatus> reportIncident({
    required String id,
    required String source,
    required double lat,
    required double lng,
    double? accuracyM,
    String? zone,
    String? deviceId,
    List<String>? tags,
    String? note,
  });

  Future<IncidentStatus> cancelIncident(String id);
}

class DirectTransmissionService implements TransmissionService {
  final SupabaseClient _client;
  DirectTransmissionService(this._client);

  @override
  Future<IncidentStatus> reportIncident({
    required String id,
    required String source,
    required double lat,
    required double lng,
    double? accuracyM,
    String? zone,
    String? deviceId,
    List<String>? tags,
    String? note,
  }) async {
    final row = await _client.rpc('fl_report_incident', params: {
      'p_id': id,
      'p_source': source,
      'p_lat': lat,
      'p_lng': lng,
      'p_accuracy_m': accuracyM,
      'p_zone': zone,
      'p_device_id': deviceId,
      'p_tags': tags,
      'p_note': note,
      'p_transport': 'direct',
    });
    return IncidentStatus.fromJson(row as Map<String, dynamic>);
  }

  @override
  Future<IncidentStatus> cancelIncident(String id) async {
    final row = await _client.rpc('fl_cancel_incident', params: {'p_id': id});
    return IncidentStatus.fromJson(row as Map<String, dynamic>);
  }
}
