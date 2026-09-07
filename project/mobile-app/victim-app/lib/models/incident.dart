/// Mirrors the `fl_incidents` row shape returned by the fl_report_incident /
/// fl_cancel_incident RPCs. Status is always read from the server response —
/// never assumed client-side — see SosController for why.
class IncidentStatus {
  final String id;
  final String status;
  final DateTime? cancelRequestedAt;

  /// False for the one case where a status did NOT come from the server:
  /// a packet handed to mesh peers. The bytes really did leave the phone,
  /// but nobody has acknowledged the incident yet, and showing "Sent" for
  /// that would be exactly the fake instant checkmark this product refuses
  /// to draw. See IncidentStatus.meshHandoff and OutboxService.
  final bool serverConfirmed;

  IncidentStatus({
    required this.id,
    required this.status,
    this.cancelRequestedAt,
    this.serverConfirmed = true,
  });

  /// Handed to at least one nearby device over the mesh; still travelling.
  factory IncidentStatus.meshHandoff(String id) =>
      IncidentStatus(id: id, status: 'relaying', serverConfirmed: false);

  factory IncidentStatus.fromJson(Map<String, dynamic> json) => IncidentStatus(
        id: json['id'] as String,
        status: json['status'] as String,
        cancelRequestedAt: json['cancel_requested_at'] == null
            ? null
            : DateTime.parse(json['cancel_requested_at'] as String),
      );
}
