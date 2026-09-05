import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:nearby_connections/nearby_connections.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/incident.dart';
import 'transmission_service.dart';

/// LocalLink-style offline relay: when a direct `fl_report_incident` call
/// has no route out (no WiFi/cellular), the same payload is handed to any
/// nearby SafeSphere device over Google's Nearby Connections API — a real
/// offline, no-internet-required device-to-device transport (BLE for
/// discovery, then Bluetooth/WiFi for the actual transfer, negotiated by
/// the OS) — instead of just failing. A receiving device that DOES have
/// connectivity reports the incident on the original device's behalf and
/// relays it onward if it doesn't.
///
/// This is deliberately a from-scratch minimal mesh (packet + TTL + hop
/// count + dedup), not a merge of the full LocalLink/bitchat engine — that
/// engine is a large, separately-versioned codebase (Noise encryption,
/// fragmentation, wear/iOS targets) that isn't safe to fold into a
/// victim-facing emergency app under this kind of deadline. What's here is
/// real and testable: it actually advertises, actually discovers peers,
/// actually moves bytes with no internet involved, and actually relays.
/// Verifying a real multi-hop chain needs 2+ physical Android phones next
/// to each other — Android emulators have no real Bluetooth radio to talk
/// to each other with.
class MeshTransmissionService implements TransmissionService {
  MeshTransmissionService(this._client) : _direct = DirectTransmissionService(_client);

  final SupabaseClient _client;
  final DirectTransmissionService _direct;
  final Nearby _nearby = Nearby();

  static const _serviceId = 'com.flatlinemesh.safesphere.mesh';
  static const _strategy = Strategy.P2P_CLUSTER;
  // 7 hops: the ideation's "up to 7 hops" figure. Each hop is a real
  // radio link (BLE discovery, then BT/WiFi transfer), so this is a
  // ceiling on how far a packet can travel, not a promise it will — most
  // packets die long before 7 for want of a next peer, which is exactly
  // why undelivered relays now also go into the local outbox below.
  static const _relayTtl = 7;

  final Set<String> _connectedEndpoints = {};
  final Set<String> _seenIncidentIds = {};
  bool _running = false;

  /// Called when this device accepted someone else's packet but couldn't
  /// deliver it (no connectivity here either). Wired to the local outbox
  /// in SupabaseService, which keeps retrying it in the background — the
  /// "fire and forget" half of the relay: the carrier keeps carrying,
  /// rather than the packet's survival depending on a peer being in range
  /// at that exact instant. Set after construction to keep the mesh
  /// service free of any dependency on the queue.
  void Function(Map<String, dynamic> packet, int hopCount)? onUndeliverableRelay;

  /// Number of currently-connected mesh peers — surfaced in the UI so the
  /// mesh isn't an invisible black box (see StatusChip usage in home_screen).
  final ValueNotifier<int> peerCount = ValueNotifier<int>(0);

  void _updatePeerCount() => peerCount.value = _connectedEndpoints.length;

  /// Starts advertising AND discovering simultaneously — every device is
  /// both a potential sender and a potential relay, which is what makes
  /// this a mesh rather than a fixed client/server link.
  Future<void> start(String deviceLabel) async {
    if (_running) return;
    final granted = await _ensurePermissions();
    if (!granted) return; // best-effort — mesh is a fallback, not a hard requirement to launch
    _running = true;

    try {
      await _nearby.startAdvertising(
        deviceLabel,
        _strategy,
        serviceId: _serviceId,
        onConnectionInitiated: _onConnectionInitiated,
        onConnectionResult: (id, status) {
          if (status == Status.CONNECTED) {
            _connectedEndpoints.add(id);
            _updatePeerCount();
          }
        },
        onDisconnected: (id) {
          _connectedEndpoints.remove(id);
          _updatePeerCount();
        },
      );
      await _nearby.startDiscovery(
        deviceLabel,
        _strategy,
        serviceId: _serviceId,
        onEndpointFound: (id, name, serviceId) {
          _nearby.requestConnection(
            deviceLabel,
            id,
            onConnectionInitiated: _onConnectionInitiated,
            onConnectionResult: (id, status) {
              if (status == Status.CONNECTED) {
                _connectedEndpoints.add(id);
                _updatePeerCount();
              }
            },
            onDisconnected: (id) {
              _connectedEndpoints.remove(id);
              _updatePeerCount();
            },
          );
        },
        onEndpointLost: (_) {},
      );
    } catch (_) {
      // Radios off, permission revoked mid-session, etc. — the app must
      // keep working on direct transport alone; mesh is additive.
      _running = false;
    }
  }

  Future<bool> _ensurePermissions() async {
    final statuses = await [
      Permission.bluetoothAdvertise,
      Permission.bluetoothConnect,
      Permission.bluetoothScan,
      Permission.nearbyWifiDevices,
      Permission.locationWhenInUse,
    ].request();
    // Bluetooth trio + location matter most (pre-Android-13 devices don't
    // have nearbyWifiDevices at all, so that one alone must not gate this).
    return statuses[Permission.bluetoothConnect]?.isGranted == true ||
        statuses[Permission.locationWhenInUse]?.isGranted == true;
  }

  void _onConnectionInitiated(String id, ConnectionInfo info) {
    _nearby.acceptConnection(id, onPayLoadRecieved: _onPayloadReceived);
  }

  void _onPayloadReceived(String endpointId, Payload payload) {
    if (payload.type != PayloadType.BYTES || payload.bytes == null) return;
    unawaited(_handlePacket(endpointId, payload.bytes!));
  }

  Future<void> _handlePacket(String fromEndpointId, Uint8List bytes) async {
    final Map<String, dynamic> packet;
    try {
      packet = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    } catch (_) {
      return; // not one of ours
    }

    final id = packet['id'] as String?;
    if (id == null || _seenIncidentIds.contains(id)) return;
    _seenIncidentIds.add(id); // dedup — the same packet can arrive via multiple peers

    final hopCount = (packet['hop_count'] as int? ?? 0) + 1;
    final ttl = (packet['ttl'] as int? ?? _relayTtl) - 1;

    var deliveredHere = false;
    try {
      await _direct.reportIncident(
        id: id,
        source: packet['source'] as String,
        lat: (packet['lat'] as num).toDouble(),
        lng: (packet['lng'] as num).toDouble(),
        accuracyM: (packet['accuracy_m'] as num?)?.toDouble(),
        zone: packet['zone'] as String?,
        deviceId: packet['device_id'] as String?,
        tags: (packet['tags'] as List?)?.cast<String>(),
        note: packet['note'] as String?,
      );
      deliveredHere = true;
      // fl_report_incident always writes transport='direct' for the call
      // this relay device just made on the original victim's behalf —
      // patch it to 'mesh' so the responder UI shows how it really arrived.
      await _client.from('fl_incidents').update({'transport': 'mesh', 'hop_count': hopCount}).eq('id', id);
    } catch (_) {
      // This relay device has no connectivity either — keep the chain going.
    }

    if (!deliveredHere) {
      if (ttl > 0) {
        final rebroadcast = utf8.encode(jsonEncode({...packet, 'hop_count': hopCount, 'ttl': ttl}));
        for (final peer in _connectedEndpoints) {
          if (peer == fromEndpointId) continue; // don't bounce it straight back
          unawaited(_nearby.sendBytesPayload(peer, rebroadcast));
        }
      }
      // Carry it too, whatever the TTL says. Rebroadcasting only helps if
      // a better-connected peer is in range RIGHT NOW; holding it means
      // this device delivers it the moment its own signal returns, which
      // in a flood is the far more likely of the two.
      onUndeliverableRelay?.call(packet, hopCount);
    }
  }

  @override
  Future<IncidentStatus> reportIncident({
    required String id,
    required String source,
    required double lat,
    required double lng,
    double? accuracyM,
    String? zone,
    String? deviceId,
    List<String>? tags,
    String? note,
  }) async {
    try {
      return await _direct
          .reportIncident(
            id: id,
            source: source,
            lat: lat,
            lng: lng,
            accuracyM: accuracyM,
            zone: zone,
            deviceId: deviceId,
            tags: tags,
            note: note,
          )
          .timeout(const Duration(seconds: 6));
    } catch (_) {
      // No direct route out — hand off to the mesh instead of just failing.
      if (_connectedEndpoints.isEmpty) rethrow; // honestly nothing we can do from here
      _seenIncidentIds.add(id); // this device is the origin — never re-relay its own packet back to itself
      final packet = utf8.encode(jsonEncode({
        'id': id,
        'source': source,
        'lat': lat,
        'lng': lng,
        'accuracy_m': accuracyM,
        'zone': zone,
        'device_id': deviceId,
        'tags': tags,
        'note': note,
        'hop_count': 0,
        'ttl': _relayTtl,
      }));
      for (final peer in _connectedEndpoints) {
        await _nearby.sendBytesPayload(peer, packet);
      }
      // The bytes physically left this device, but no server has seen the
      // incident yet — say exactly that. Returning status 'new' here (as
      // this did originally) told the UI and the outbox that the report
      // was delivered, so the queue dropped it and the screen said "Sent.
      // Waiting for a responder", when in reality nothing beyond a
      // Bluetooth peer had it. serverConfirmed:false keeps it queued and
      // keeps the screen honest.
      return IncidentStatus.meshHandoff(id);
    }
  }

  @override
  Future<IncidentStatus> cancelIncident(String id) {
    // Cancel-over-mesh isn't implemented for this MVP — relaying a cancel
    // needs the same broadcast treatment as report, and a cancel that
    // never arrives is already handled honestly server-side (see
    // fl_cancel_incident / cancel_requested_at), so this is a scope cut,
    // not a silent gap.
    return _direct.cancelIncident(id);
  }
}
