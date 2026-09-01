class SafePoint {
  final String id;
  final String type; // shelter | hospital
  final String name;
  final double lat;
  final double lng;
  final int? capacity;
  final String? contactPhone;

  SafePoint({
    required this.id,
    required this.type,
    required this.name,
    required this.lat,
    required this.lng,
    this.capacity,
    this.contactPhone,
  });

  factory SafePoint.fromJson(Map<String, dynamic> j) => SafePoint(
        id: j['id'] as String,
        type: j['type'] as String,
        name: j['name'] as String,
        lat: (j['lat'] as num).toDouble(),
        lng: (j['lng'] as num).toDouble(),
        capacity: j['capacity'] as int?,
        contactPhone: j['contact_phone'] as String?,
      );
}
