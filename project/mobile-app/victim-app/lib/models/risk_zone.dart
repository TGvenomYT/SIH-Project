class RiskZone {
  final String zone;
  final bool active;
  final String severity; // 'watch' | 'warning' | 'severe'

  RiskZone({required this.zone, required this.active, required this.severity});

  factory RiskZone.fromJson(Map<String, dynamic> json) => RiskZone(
        zone: json['zone'] as String,
        active: json['active'] as bool,
        severity: json['severity'] as String,
      );
}

/// The three wards seeded on the backend (see project/db/README.md). A real
/// product would geofence this; a first-launch picker is the MVP stand-in.
const kKnownZones = [
  'Zone A — Riverside Ward',
  'Zone B — Low-Lying Ward',
  'Zone C — Relief Route Ward',
];
