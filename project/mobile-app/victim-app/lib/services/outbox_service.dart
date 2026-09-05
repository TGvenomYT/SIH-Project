import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/incident.dart';
import 'transmission_service.dart';

/// Durable store-and-forward queue for anything that must reach the server.
///
/// Why this exists: before it, a report had exactly three outcomes — it
/// went out directly, it was handed to a connected mesh peer, or it was
/// LOST. `MeshTransmissionService.reportIncident` rethrows when there are
/// no peers in range, and the SOS screen turned that into "Status unknown
/// — check your connection", which is honest but useless: the phone then
/// sat there with a perfectly good SOS it never tried again, even after
/// the signal came back or a peer walked into range thirty seconds later.
/// That is the "dying connection zone" case — the one place this app is
/// most likely to actually be used.
///
/// So: every send is queued first and retried on an exponential backoff
/// until the server confirms it. Retrying costs nothing extra in
/// correctness terms because `fl_report_incident`/`fl_cancel_incident` are
/// idempotent on a client-generated id (see project/db/schema.sql) — the
/// tenth delivery of the same SOS collapses into the same single row as
/// the first.
///
/// What this is NOT: a delivery guarantee. Nothing on a phone with no
/// radio path out can promise delivery. It is a promise to keep trying,
/// and to keep telling the user the truth about which of those two
/// states they're in.
class OutboxEntry {
  const OutboxEntry({
    required this.id,
    required this.kind,
    required this.payload,
    required this.queuedAt,
    required this.nextAttemptAt,
    this.attempts = 0,
    this.hopCount,
  });

  /// The incident id — client-generated, stable across every retry, and
  /// what makes repeated delivery safe.
  final String id;

  /// 'report' or 'cancel'.
  final String kind;

  /// Report payload (source/lat/lng/zone/…). Empty for a cancel.
  final Map<String, dynamic> payload;

  final DateTime queuedAt;
  final DateTime nextAttemptAt;
  final int attempts;

  /// Set when this device is carrying SOMEONE ELSE'S packet that arrived
  /// over the mesh and couldn't be delivered yet — the hop count to stamp
  /// on the incident once it finally lands.
  final int? hopCount;

  bool get isRelayed => hopCount != null;

  OutboxEntry copyWith({int? attempts, DateTime? nextAttemptAt}) => OutboxEntry(
        id: id,
        kind: kind,
        payload: payload,
        queuedAt: queuedAt,
        nextAttemptAt: nextAttemptAt ?? this.nextAttemptAt,
        attempts: attempts ?? this.attempts,
        hopCount: hopCount,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind,
        'payload': payload,
        'queued_at': queuedAt.toUtc().toIso8601String(),
        'next_attempt_at': nextAttemptAt.toUtc().toIso8601String(),
        'attempts': attempts,
        'hop_count': hopCount,
      };

  static OutboxEntry fromJson(Map<String, dynamic> json) => OutboxEntry(
        id: json['id'] as String,
        kind: json['kind'] as String,
        payload: Map<String, dynamic>.from(json['payload'] as Map? ?? const {}),
        queuedAt: DateTime.parse(json['queued_at'] as String),
        nextAttemptAt: DateTime.parse(json['next_attempt_at'] as String),
        attempts: json['attempts'] as int? ?? 0,
        hopCount: json['hop_count'] as int?,
      );
}

/// How a queued entry actually gets pushed at the server. Split out from
/// the queue itself so the retry/backoff logic is testable without a
/// Supabase client, a network, or a Bluetooth radio.
abstract class OutboxSender {
  Future<IncidentStatus> send(OutboxEntry entry);
}

class TransmissionOutboxSender implements OutboxSender {
  TransmissionOutboxSender(this._transmission, this._client);

  final TransmissionService _transmission;
  final SupabaseClient? _client;

  @override
  Future<IncidentStatus> send(OutboxEntry entry) async {
    if (entry.kind == 'cancel') {
      return _transmission.cancelIncident(entry.id);
    }
    final p = entry.payload;
    final status = await _transmission.reportIncident(
      id: entry.id,
      source: p['source'] as String,
      lat: (p['lat'] as num).toDouble(),
      lng: (p['lng'] as num).toDouble(),
      accuracyM: (p['accuracy_m'] as num?)?.toDouble(),
      zone: p['zone'] as String?,
      deviceId: p['device_id'] as String?,
      tags: (p['tags'] as List?)?.cast<String>(),
      note: p['note'] as String?,
    );
    // Someone else's packet that this device carried the last mile: mark
    // how it really arrived, same patch _handlePacket does for an
    // immediate relay (fl_report_incident always records 'direct' for the
    // call the relay itself made).
    if (entry.isRelayed && _client != null) {
      try {
        await _client
            .from('fl_incidents')
            .update({'transport': 'mesh', 'hop_count': entry.hopCount})
            .eq('id', entry.id);
      } catch (_) {
        // Cosmetic metadata only — never fail a delivered incident over it.
      }
    }
    return status;
  }
}

enum OutboxOutcome {
  /// The server has the incident.
  delivered,

  /// Handed to nearby devices over the mesh — travelling, not arrived.
  relayed,

  /// Too old to be actionable; dropped.
  expired,
}

class OutboxEvent {
  const OutboxEvent(this.entry, this.outcome, {this.status});
  final OutboxEntry entry;
  final OutboxOutcome outcome;
  final IncidentStatus? status;
}

class OutboxService {
  OutboxService(
    this._sender, {
    DateTime Function()? clock,
    math.Random? random,
    this.storageKey = 'fl_outbox_v1',
    this.maxAge = const Duration(hours: 24),
    this.maxEntries = 50,
  })  : _now = clock ?? DateTime.now,
        _random = random ?? math.Random();

  final OutboxSender _sender;
  final DateTime Function() _now;
  final math.Random _random;
  final String storageKey;

  /// An entry older than this is dropped rather than retried forever — a
  /// day-old SOS is no longer actionable, and silently retrying it into
  /// the next flood would be worse than dropping it loudly.
  final Duration maxAge;
  final int maxEntries;

  /// Retry schedule: 5s, 10s, 20s, 40s, 80s, 160s, then every 5 min.
  /// Jittered ±20% so a room full of phones that all lost signal at the
  /// same moment don't retry in lockstep the instant it returns.
  static const Duration baseDelay = Duration(seconds: 5);
  static const Duration maxDelay = Duration(minutes: 5);

  final ValueNotifier<List<OutboxEntry>> pending = ValueNotifier<List<OutboxEntry>>(const []);
  final _events = StreamController<OutboxEvent>.broadcast();
  Stream<OutboxEvent> get events => _events.stream;

  Timer? _timer;
  bool _draining = false;

  Duration backoffFor(int attempts) {
    final exp = baseDelay * math.pow(2, math.max(0, attempts)).toDouble();
    final capped = exp > maxDelay ? maxDelay : exp;
    final jitter = 1 + (_random.nextDouble() * 0.4 - 0.2); // ±20%
    return Duration(milliseconds: (capped.inMilliseconds * jitter).round());
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(storageKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      pending.value = list.map(OutboxEntry.fromJson).toList();
    } catch (_) {
      // A corrupt queue must never brick app launch — drop it and move on.
      pending.value = const [];
      await prefs.remove(storageKey);
    }
  }

  Future<void> _persist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(storageKey, jsonEncode(pending.value.map((e) => e.toJson()).toList()));
  }

  /// Starts the retry pump. Ticks often; each tick only touches entries
  /// whose own backoff has actually elapsed.
  void start({Duration tick = const Duration(seconds: 5)}) {
    _timer?.cancel();
    _timer = Timer.periodic(tick, (_) => drain());
  }

  void dispose() {
    _timer?.cancel();
    _events.close();
    pending.dispose();
  }

  bool has(String id) => pending.value.any((e) => e.id == id);

  OutboxEntry? entryFor(String id) {
    for (final e in pending.value) {
      if (e.id == id) return e;
    }
    return null;
  }

  Future<void> _put(OutboxEntry entry) async {
    final next = [...pending.value.where((e) => !(e.id == entry.id && e.kind == entry.kind)), entry];
    // Oldest-first eviction if something has gone badly wrong (a phone
    // offline for a very long time in a busy mesh).
    pending.value = next.length > maxEntries ? next.sublist(next.length - maxEntries) : next;
    await _persist();
  }

  Future<void> _remove(OutboxEntry entry) async {
    pending.value = pending.value.where((e) => !(e.id == entry.id && e.kind == entry.kind)).toList();
    await _persist();
  }

  /// Queue a report and try it immediately. Returns the server status if
  /// the first attempt lands, or null if it's now queued for retry —
  /// callers use that null to keep showing "still trying", never a
  /// checkmark.
  Future<IncidentStatus?> enqueueReport({
    required String id,
    required String source,
    required double lat,
    required double lng,
    double? accuracyM,
    String? zone,
    String? deviceId,
    List<String>? tags,
    String? note,
    int? hopCount,
  }) async {
    final entry = OutboxEntry(
      id: id,
      kind: 'report',
      payload: {
        'source': source,
        'lat': lat,
        'lng': lng,
        'accuracy_m': accuracyM,
        'zone': zone,
        'device_id': deviceId,
        'tags': tags,
        'note': note,
      },
      queuedAt: _now(),
      nextAttemptAt: _now(),
      hopCount: hopCount,
    );
    await _put(entry);
    return _attempt(entry);
  }

  /// Queue a cancel for an id. Any still-queued report for the same id is
  /// dropped first: if it never left the device there is nothing to undo.
  /// The cancel itself is still sent, because an EARLIER attempt may have
  /// landed server-side with its response lost — `fl_cancel_incident` is
  /// order-independent and stamps `cancel_requested_at` either way, which
  /// is exactly the "cancel arrived after dispatch" case responders
  /// already see honestly.
  Future<IncidentStatus?> enqueueCancel(String id) async {
    final report = pending.value.where((e) => e.id == id && e.kind == 'report').toList();
    for (final r in report) {
      await _remove(r);
    }
    final entry = OutboxEntry(
      id: id,
      kind: 'cancel',
      payload: const {},
      queuedAt: _now(),
      nextAttemptAt: _now(),
    );
    await _put(entry);
    return _attempt(entry);
  }

  Future<IncidentStatus?> _attempt(OutboxEntry entry) async {
    try {
      final status = await _sender.send(entry);
      if (!status.serverConfirmed) {
        // Mesh handoff: keep carrying it. Re-sending on the next tick also
        // re-broadcasts to whichever peers are in range by then, which is
        // how a packet crosses a mesh whose membership keeps changing.
        final attempts = entry.attempts + 1;
        await _put(entry.copyWith(attempts: attempts, nextAttemptAt: _now().add(backoffFor(attempts))));
        _events.add(OutboxEvent(entry, OutboxOutcome.relayed, status: status));
        return null;
      }
      await _remove(entry);
      _events.add(OutboxEvent(entry, OutboxOutcome.delivered, status: status));
      return status;
    } catch (_) {
      final attempts = entry.attempts + 1;
      await _put(entry.copyWith(attempts: attempts, nextAttemptAt: _now().add(backoffFor(attempts))));
      return null;
    }
  }

  /// Retries every entry whose backoff has elapsed. Safe to call as often
  /// as you like; re-entrant calls are ignored.
  Future<void> drain() async {
    if (_draining) return;
    _draining = true;
    try {
      final now = _now();
      for (final entry in [...pending.value]) {
        if (now.difference(entry.queuedAt) > maxAge) {
          await _remove(entry);
          _events.add(OutboxEvent(entry, OutboxOutcome.expired));
          continue;
        }
        if (entry.nextAttemptAt.isAfter(now)) continue;
        await _attempt(entry);
      }
    } finally {
      _draining = false;
    }
  }
}
