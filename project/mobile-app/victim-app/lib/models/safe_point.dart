class SafePoint {
  final String id;
  final String type; // 'shelter' | 'hospital'
  final String name;
  final double lat;
  final double lng;
  final int? capacity;

  SafePoint({
    required this.id,
    required this.type,
    required this.name,
    required this.lat,
    required this.lng,
    this.capacity,
  });

  factory SafePoint.fromJson(Map<String, dynamic> json) => SafePoint(
        id: json['id'] as String,
        type: json['type'] as String,
        name: json['name'] as String,
        lat: (json['lat'] as num).toDouble(),
        lng: (json['lng'] as num).toDouble(),
        capacity: json['capacity'] as int?,
      );
}
