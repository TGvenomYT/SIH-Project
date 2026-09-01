class Incident {
  final String id;
  final String source; // sos | bystander | cluster
  final String status; // new | acknowledged | dispatched | resolved | cancelled
  final String confidence; // low | high
  final String transport; // direct | sms | mesh
  final int? hopCount;
  final double? lat;
  final double? lng;
  final double? accuracyM;
  final String? zone;
  final List<String>? tags;
  final String? note;
  final DateTime reportedAt;
  final DateTime? acknowledgedAt;
  final DateTime? dispatchedAt;
  final DateTime? resolvedAt;
  final DateTime? reopenedAt;
  final DateTime? cancelRequestedAt;
  final DateTime? cancelledAt;
  final int escalationLevel;
  final DateTime? lastEscalatedAt;

  Incident({
    required this.id,
    required this.source,
    required this.status,
    required this.confidence,
    required this.transport,
    this.hopCount,
    this.lat,
    this.lng,
    this.accuracyM,
    this.zone,
    this.tags,
    this.note,
    required this.reportedAt,
    this.acknowledgedAt,
    this.dispatchedAt,
    this.resolvedAt,
    this.reopenedAt,
    this.cancelRequestedAt,
    this.cancelledAt,
    required this.escalationLevel,
    this.lastEscalatedAt,
  });

  factory Incident.fromJson(Map<String, dynamic> j) {
    DateTime? parse(String? v) => v == null ? null : DateTime.parse(v).toLocal();
    return Incident(
      id: j['id'] as String,
      source: j['source'] as String,
      status: j['status'] as String,
      confidence: (j['confidence'] as String?) ?? 'high',
      transport: (j['transport'] as String?) ?? 'direct',
      hopCount: j['hop_count'] as int?,
      lat: (j['lat'] as num?)?.toDouble(),
      lng: (j['lng'] as num?)?.toDouble(),
      accuracyM: (j['accuracy_m'] as num?)?.toDouble(),
      zone: j['zone'] as String?,
      tags: (j['tags'] as List?)?.map((e) => e.toString()).toList(),
      note: j['note'] as String?,
      reportedAt: parse(j['reported_at'] as String?) ?? DateTime.now(),
      acknowledgedAt: parse(j['acknowledged_at'] as String?),
      dispatchedAt: parse(j['dispatched_at'] as String?),
      resolvedAt: parse(j['resolved_at'] as String?),
      reopenedAt: parse(j['reopened_at'] as String?),
      cancelRequestedAt: parse(j['cancel_requested_at'] as String?),
      cancelledAt: parse(j['cancelled_at'] as String?),
      escalationLevel: (j['escalation_level'] as int?) ?? 0,
      lastEscalatedAt: parse(j['last_escalated_at'] as String?),
    );
  }

  bool get isActive => status != 'resolved' && status != 'cancelled';

  /// True when a victim tried to cancel but the incident had already moved
  /// past 'acknowledged' — the cancel can't silently take effect, but the
  /// attempt must stay visible to the responder rather than disappear.
  bool get hasUnresolvedCancelAttempt =>
      cancelRequestedAt != null && status != 'cancelled' && cancelledAt == null;
}
