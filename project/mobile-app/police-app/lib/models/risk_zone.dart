class RiskZone {
  final String zone;
  final bool active;
  final String severity; // watch | warning | severe

  RiskZone({required this.zone, required this.active, required this.severity});

  factory RiskZone.fromJson(Map<String, dynamic> j) => RiskZone(
        zone: j['zone'] as String,
        active: j['active'] as bool,
        severity: j['severity'] as String,
      );
}
