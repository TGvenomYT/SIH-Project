import 'package:flutter_test/flutter_test.dart';
import 'package:police_app/models/incident.dart';

void main() {
  test('Incident.fromJson parses a minimal SOS row', () {
    final incident = Incident.fromJson({
      'id': 'b0000000-0000-0000-0000-000000000001',
      'source': 'sos',
      'status': 'new',
      'confidence': 'high',
      'transport': 'direct',
      'reported_at': '2026-08-31T10:00:00Z',
      'escalation_level': 0,
    });

    expect(incident.source, 'sos');
    expect(incident.isActive, true);
    expect(incident.hasUnresolvedCancelAttempt, false);
  });

  test('hasUnresolvedCancelAttempt reflects a cancel that could not take effect', () {
    final incident = Incident.fromJson({
      'id': 'b0000000-0000-0000-0000-000000000002',
      'source': 'sos',
      'status': 'dispatched',
      'confidence': 'high',
      'transport': 'direct',
      'reported_at': '2026-08-31T10:00:00Z',
      'cancel_requested_at': '2026-08-31T10:05:00Z',
      'escalation_level': 0,
    });

    expect(incident.hasUnresolvedCancelAttempt, true);
  });
}
