import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:victim_app/models/incident.dart';
import 'package:victim_app/services/outbox_service.dart';

/// A stand-in for "the network": each queued send consults [outcomes] for
/// what should happen on that attempt, so retry behaviour can be tested
/// with no Supabase, no radio and no waiting.
class FakeSender implements OutboxSender {
  FakeSender();

  final List<OutboxEntry> sent = [];

  /// Set to throw (no route out), return a mesh handoff, or succeed.
  bool fail = true;
  bool meshHandoff = false;

  @override
  Future<IncidentStatus> send(OutboxEntry entry) async {
    sent.add(entry);
    if (fail) throw Exception('no route out');
    if (meshHandoff) return IncidentStatus.meshHandoff(entry.id);
    return IncidentStatus(id: entry.id, status: entry.kind == 'cancel' ? 'cancelled' : 'new');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late DateTime now;
  late FakeSender sender;
  late OutboxService outbox;

  OutboxService build({String key = 'fl_outbox_test'}) => OutboxService(
        sender,
        clock: () => now,
        random: math.Random(42),
        storageKey: key,
      );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    now = DateTime.utc(2026, 9, 5, 12);
    sender = FakeSender();
    outbox = build();
  });

  tearDown(() => outbox.dispose());

  Future<IncidentStatus?> enqueueSos(String id) => outbox.enqueueReport(
        id: id,
        source: 'sos',
        lat: 13.0182,
        lng: 80.2303,
        zone: 'Zone B — Low-Lying Ward',
        deviceId: 'device-1',
      );

  test('a send that works leaves nothing queued', () async {
    sender.fail = false;
    final events = <OutboxEvent>[];
    outbox.events.listen(events.add);

    final status = await enqueueSos('sos-1');

    expect(status?.status, 'new');
    expect(outbox.pending.value, isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect(events.single.outcome, OutboxOutcome.delivered);
  });

  test('a failed send is kept and retried, not lost', () async {
    final status = await enqueueSos('sos-2');

    expect(status, isNull, reason: 'null means queued — the UI must not show a checkmark');
    expect(outbox.pending.value, hasLength(1));
    expect(outbox.pending.value.single.attempts, 1);

    // Too early: the backoff has not elapsed, so nothing is retried.
    await outbox.drain();
    expect(sender.sent, hasLength(1));

    // Past the backoff, and the network is back.
    now = now.add(const Duration(minutes: 1));
    sender.fail = false;
    await outbox.drain();

    expect(sender.sent, hasLength(2));
    expect(sender.sent.last.id, 'sos-2');
    expect(outbox.pending.value, isEmpty);
  });

  test('backoff grows exponentially and caps at five minutes', () {
    Duration at(int attempts) => outbox.backoffFor(attempts);

    // ±20% jitter, so assert on bounds rather than exact values.
    expect(at(0).inMilliseconds, inInclusiveRange(4000, 6000)); // ~5s
    expect(at(1).inMilliseconds, inInclusiveRange(8000, 12000)); // ~10s
    expect(at(2).inMilliseconds, inInclusiveRange(16000, 24000)); // ~20s
    expect(at(5).inMilliseconds, inInclusiveRange(128000, 192000)); // ~160s
    for (final attempts in [7, 12, 40]) {
      expect(at(attempts).inMilliseconds, inInclusiveRange(240000, 360000), reason: 'capped at ~5 min');
    }
  });

  test('a mesh handoff is not treated as delivery', () async {
    sender.fail = false;
    sender.meshHandoff = true;
    final events = <OutboxEvent>[];
    outbox.events.listen(events.add);

    final status = await enqueueSos('sos-3');

    expect(status, isNull, reason: 'peers having the packet is not the server having the incident');
    expect(outbox.pending.value, hasLength(1), reason: 'keep carrying it until a server confirms');
    await Future<void>.delayed(Duration.zero);
    expect(events.single.outcome, OutboxOutcome.relayed);

    // Once a real server response arrives, it clears.
    sender.meshHandoff = false;
    now = now.add(const Duration(minutes: 1));
    await outbox.drain();
    expect(outbox.pending.value, isEmpty);
  });

  test('cancelling drops the queued report but still sends the cancel', () async {
    await enqueueSos('sos-4');
    expect(outbox.pending.value.single.kind, 'report');

    await outbox.enqueueCancel('sos-4');

    expect(outbox.pending.value.map((e) => e.kind), ['cancel']);
    expect(sender.sent.map((e) => e.kind), ['report', 'cancel']);
  });

  test('the queue survives a restart of the app', () async {
    await enqueueSos('sos-5');
    expect(outbox.pending.value, hasLength(1));

    // A brand-new service instance, as if the process had been killed.
    final revived = build();
    await revived.load();
    expect(revived.pending.value.single.id, 'sos-5');

    now = now.add(const Duration(minutes: 1));
    sender.fail = false;
    await revived.drain();
    expect(revived.pending.value, isEmpty);
    revived.dispose();
  });

  test('a day-old report is dropped loudly rather than retried forever', () async {
    await enqueueSos('sos-6');
    final events = <OutboxEvent>[];
    outbox.events.listen(events.add);

    now = now.add(const Duration(hours: 25));
    await outbox.drain();

    expect(outbox.pending.value, isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect(events.single.outcome, OutboxOutcome.expired);
  });

  test('a relayed packet carries its hop count through to delivery', () async {
    await outbox.enqueueReport(
      id: 'sos-7',
      source: 'sos',
      lat: 13.02,
      lng: 80.23,
      hopCount: 3,
    );
    now = now.add(const Duration(minutes: 1));
    sender.fail = false;
    await outbox.drain();

    expect(sender.sent.last.isRelayed, isTrue);
    expect(sender.sent.last.hopCount, 3);
  });
}
