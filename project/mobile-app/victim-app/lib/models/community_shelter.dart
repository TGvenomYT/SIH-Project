/// A neighbour's home offered as shelter, as returned by
/// `fl_nearby_shelters()`.
///
/// Until the owner approves this specific requester, [lat]/[lng] are
/// snapped to a ~220m grid server-side, [label] is the generic
/// "Community shelter", and [contactNote] is null — [exact] says which of
/// the two you're looking at. The app must never present an obscured
/// position as if it were an address.
class CommunityShelter {
  CommunityShelter({
    required this.id,
    required this.label,
    required this.status,
    required this.lat,
    required this.lng,
    required this.distanceM,
    required this.exact,
    this.capacity,
    this.contactNote,
    this.myRequestStatus,
  });

  final String id;
  final String label;
  final String status; // 'available' | 'busy'
  final double lat;
  final double lng;
  final int distanceM;
  final bool exact;
  final int? capacity;
  final String? contactNote;

  /// 'pending' | 'approved' | 'denied' | null (never asked).
  final String? myRequestStatus;

  factory CommunityShelter.fromJson(Map<String, dynamic> json) => CommunityShelter(
        id: json['id'] as String,
        label: json['label'] as String? ?? 'Community shelter',
        status: json['status'] as String? ?? 'available',
        lat: (json['lat'] as num).toDouble(),
        lng: (json['lng'] as num).toDouble(),
        distanceM: (json['distance_m'] as num?)?.toInt() ?? 0,
        exact: json['exact'] as bool? ?? false,
        capacity: (json['capacity'] as num?)?.toInt(),
        contactNote: json['contact_note'] as String?,
        myRequestStatus: json['my_request_status'] as String?,
      );
}

/// This device's own registered shelter (a full `fl_community_shelters`
/// row — only ever the caller's own, by RLS).
class MyShelter {
  MyShelter({
    required this.id,
    required this.label,
    required this.status,
    required this.lat,
    required this.lng,
    this.capacity,
    this.contactNote,
  });

  final String id;
  final String label;
  final String status;
  final double lat;
  final double lng;
  final int? capacity;
  final String? contactNote;

  factory MyShelter.fromJson(Map<String, dynamic> json) => MyShelter(
        id: json['id'] as String,
        label: json['label'] as String? ?? 'My shelter',
        status: json['status'] as String? ?? 'available',
        lat: (json['lat'] as num).toDouble(),
        lng: (json['lng'] as num).toDouble(),
        capacity: (json['capacity'] as num?)?.toInt(),
        contactNote: json['contact_note'] as String?,
      );
}

/// An incoming ask for space, from `fl_my_shelter_requests()`. Anonymous
/// by construction: how many people, roughly how far away, what they
/// said — never who.
class ShelterRequest {
  ShelterRequest({
    required this.id,
    required this.shelterId,
    required this.partySize,
    required this.status,
    required this.requestedAt,
    this.note,
    this.requesterDistanceM,
  });

  final String id;
  final String shelterId;
  final int partySize;
  final String status;
  final DateTime requestedAt;
  final String? note;
  final int? requesterDistanceM;

  factory ShelterRequest.fromJson(Map<String, dynamic> json) => ShelterRequest(
        id: json['id'] as String,
        shelterId: json['shelter_id'] as String,
        partySize: (json['party_size'] as num?)?.toInt() ?? 1,
        status: json['status'] as String? ?? 'pending',
        requestedAt: DateTime.parse(json['requested_at'] as String),
        note: json['note'] as String?,
        requesterDistanceM: (json['requester_distance_m'] as num?)?.toInt(),
      );
}
