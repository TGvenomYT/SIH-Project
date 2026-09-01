/// Mirrors the `fl_incidents` row shape returned by the fl_report_incident /
/// fl_cancel_incident RPCs. Status is always read from the server response —
/// never assumed client-side — see SosController for why.
class IncidentStatus {
  final String id;
  final String status;
  final DateTime? cancelRequestedAt;

  IncidentStatus({required this.id, required this.status, this.cancelRequestedAt});

  factory IncidentStatus.fromJson(Map<String, dynamic> json) => IncidentStatus(
        id: json['id'] as String,
        status: json['status'] as String,
        cancelRequestedAt: json['cancel_requested_at'] == null
            ? null
            : DateTime.parse(json['cancel_requested_at'] as String),
      );
}
