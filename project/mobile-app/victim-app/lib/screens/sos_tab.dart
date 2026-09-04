import 'dart:async';

import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../models/incident.dart';
import '../services/location_service.dart';
import '../services/supabase_service.dart';
import '../theme/app_theme.dart';

enum SosPhase { idle, arming, cancelledLocal, relaying, settled }

/// The hold-to-confirm SOS flow. This is where the two loophole fixes the
/// team called out before build actually live:
///
/// 1. The incident id is generated HERE, client-side, at arm time — not by
///    the server — and reused for every RPC call about this one SOS.
/// 2. Cancel is allowed at any point up to and including the whole 1.6s
///    "relaying" phase, and when tapped there it fires fl_cancel_incident
///    CONCURRENTLY with the still-in-flight fl_report_incident call rather
///    than trying to block/serialize them client-side. That's the actual
///    race the team flagged (cancel racing the relay transmission); it's
///    made safe by the server-side idempotent/precedence RPCs, not by any
///    client-side locking, and a live Realtime subscription (not a naive
///    "trust whichever RPC call returns last") shows whatever the server
///    actually settled on.
class SosTab extends StatefulWidget {
  final SupabaseService supabaseService;
  final String zone;
  final String? deviceId;
  const SosTab({super.key, required this.supabaseService, required this.zone, required this.deviceId});

  @override
  State<SosTab> createState() => _SosTabState();
}

class _SosTabState extends State<SosTab> with SingleTickerProviderStateMixin {
  static const _uuid = Uuid();
  static const _armSeconds = 5;
  static const _relayDelay = Duration(milliseconds: 1600);

  final _locationService = LocationService();

  SosPhase _phase = SosPhase.idle;
  int _secondsLeft = _armSeconds;
  Timer? _countdownTimer;
  String? _incidentId;
  Future<LocationFix?>? _fixFuture;
  bool _cancelRequested = false;
  IncidentStatus? _finalStatus;
  RealtimeChannel? _watchChannel;

  // Purely visual: a slow breathing pulse behind the idle SOS button so the
  // flagship screen doesn't read as a static image. No effect on any of the
  // arm/cancel/relay state machine above.
  late final AnimationController _pulseController =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1900))..repeat(reverse: true);

  @override
  void dispose() {
    _countdownTimer?.cancel();
    _pulseController.dispose();
    if (_watchChannel != null) {
      widget.supabaseService.client.removeChannel(_watchChannel!);
    }
    super.dispose();
  }

  void _arm() {
    final id = _uuid.v4();
    _fixFuture = _locationService.getCurrentFix();
    _watchChannel = widget.supabaseService.watchIncident(id, _onLiveUpdate);

    setState(() {
      _incidentId = id;
      _phase = SosPhase.arming;
      _secondsLeft = _armSeconds;
      _cancelRequested = false;
      _finalStatus = null;
    });

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (t) {
      setState(() => _secondsLeft--);
      if (_secondsLeft <= 0) {
        t.cancel();
        _beginRelay();
      }
    });
  }

  void _onLiveUpdate(IncidentStatus status) {
    if (!mounted || status.id != _incidentId) return;
    setState(() {
      _finalStatus = status;
      if (_phase != SosPhase.idle && _phase != SosPhase.cancelledLocal) {
        _phase = SosPhase.settled;
      }
    });
  }

  /// Arming-phase cancel: the report call was never fired, so there's
  /// nothing server-side to cancel either — a pure local abort.
  void _cancelDuringArming() {
    _countdownTimer?.cancel();
    if (_watchChannel != null) {
      widget.supabaseService.client.removeChannel(_watchChannel!);
      _watchChannel = null;
    }
    setState(() => _phase = SosPhase.cancelledLocal);
  }

  Future<void> _beginRelay() async {
    setState(() => _phase = SosPhase.relaying);
    final id = _incidentId!;

    // getCurrentFix() can throw (e.g. Geolocator's own timeLimit expiring
    // with no fix) - that must never block the report itself. Treat a
    // failed/late fix exactly like a null one: fall through to the
    // India-default coordinates below rather than leaving the user stuck
    // on "Relaying SOS..." with no rescue path.
    LocationFix? fix;
    try {
      fix = await _fixFuture;
    } catch (_) {
      fix = null;
    }

    try {
      final reportFuture = widget.supabaseService.transmission
          .reportIncident(
            id: id,
            source: 'sos',
            lat: fix?.lat ?? 20.5937,
            lng: fix?.lng ?? 78.9629,
            accuracyM: fix?.accuracyM,
            zone: widget.zone,
            deviceId: widget.deviceId,
          )
          .timeout(const Duration(seconds: 15));
      final minDelay = Future<void>.delayed(_relayDelay);

      final results = await Future.wait([reportFuture, minDelay.then((_) => null)]);
      if (!mounted) return;
      // If a cancel is in flight (or already settled), IT owns the final
      // state now — this report response was captured before the cancel
      // may have taken effect server-side and could be stale (this is the
      // exact race the team flagged: cancel racing the relay). Applying it
      // anyway could regress the UI from a correct "cancelled" back to a
      // stale "sent, waiting for acknowledgement".
      if (_cancelRequested) return;
      final status = results[0] as IncidentStatus;
      setState(() {
        _finalStatus = status;
        _phase = SosPhase.settled;
      });
    } catch (_) {
      if (!mounted || _cancelRequested) return;
      // Report failed to confirm (network drop, timeout). The honest state
      // is "we don't know", not an indefinite spinner — the live realtime
      // subscription is still watching this id, so if the report actually
      // landed despite the local error, the UI still catches up.
      setState(() {
        _finalStatus = null;
        _phase = SosPhase.settled;
      });
    }
  }

  /// Relaying-phase cancel: THE race case. fl_report_incident may already
  /// be in flight (or may complete a moment after this) — fire the cancel
  /// concurrently rather than trying to wait/serialize; the server resolves
  /// whichever order they actually arrive in.
  Future<void> _cancelDuringRelay() async {
    setState(() => _cancelRequested = true);
    try {
      final status = await widget.supabaseService.transmission
          .cancelIncident(_incidentId!)
          .timeout(const Duration(seconds: 15));
      if (!mounted) return;
      setState(() {
        _finalStatus = status;
        _phase = SosPhase.settled;
      });
    } catch (_) {
      if (!mounted) return;
      // Don't strand the user on "Cancelling…" forever with no way out —
      // reset so the cancel button reappears and they can retry (or the
      // still-active realtime subscription catches up if the cancel
      // actually landed despite the local error).
      setState(() => _cancelRequested = false);
    }
  }

  void _reset() {
    if (_watchChannel != null) {
      widget.supabaseService.client.removeChannel(_watchChannel!);
      _watchChannel = null;
    }
    setState(() {
      _phase = SosPhase.idle;
      _incidentId = null;
      _finalStatus = null;
      _cancelRequested = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    // LayoutBuilder + scroll-if-needed: in landscape (or on a small/short
    // screen) the countdown text + button don't always fit vertically —
    // confirmed on-device, a plain Center+Column overflows with a visible
    // red/yellow error banner if the phone is rotated during the SOS
    // countdown. ConstrainedBox(minHeight) keeps content centered when it
    // DOES fit, same as before.
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: switch (_phase) {
                  SosPhase.idle => _buildIdle(),
                  SosPhase.arming => _buildArming(),
                  SosPhase.relaying => _buildRelaying(),
                  SosPhase.cancelledLocal => _buildCancelledLocal(),
                  SosPhase.settled => _buildSettled(),
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildIdle() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        StatusChip(label: 'Monitoring · ${widget.zone}'),
        const SizedBox(height: 10),
        ValueListenableBuilder<int>(
          valueListenable: widget.supabaseService.transmission.peerCount,
          builder: (context, count, _) => StatusChip(
            label: count > 0
                ? 'LocalLink mesh · $count peer${count == 1 ? '' : 's'} nearby'
                : 'LocalLink mesh · scanning for peers',
          ),
        ),
        const SizedBox(height: 24),
        AnimatedBuilder(
          animation: _pulseController,
          builder: (context, child) {
            final t = Curves.easeInOut.transform(_pulseController.value);
            return Transform.scale(
              scale: 1.0 + t * 0.035,
              child: Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFFD6489A).withValues(alpha: 0.25 + t * 0.2),
                      blurRadius: 36 + t * 26,
                      spreadRadius: 2 + t * 10,
                    ),
                  ],
                ),
                child: child,
              ),
            );
          },
          child: GestureDetector(
            onLongPress: _arm,
            child: Container(
              width: 172,
              height: 172,
              decoration: const BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(colors: [Color(0xFFE85CAE), Color(0xFFD6489A)]),
              ),
              alignment: Alignment.center,
              child: const Text(
                'SOS',
                style: TextStyle(fontFamily: displayFont, fontSize: 40, fontWeight: FontWeight.w800, color: Colors.white, letterSpacing: 1),
              ),
            ),
          ),
        ),
        const SizedBox(height: 20),
        const Text('Hold to send an SOS', style: TextStyle(color: Colors.white70, fontSize: 15)),
        const SizedBox(height: 24),
        const HintCard(
          text: 'Hold the button for 5 seconds to alert nearby responders. '
              'You can cancel any time before it sends.',
        ),
      ],
    );
  }

  Widget _buildArming() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Stack(
          alignment: Alignment.center,
          children: [
            SizedBox(
              width: 160,
              height: 160,
              child: CircularProgressIndicator(
                value: _secondsLeft / _armSeconds,
                strokeWidth: 6,
                backgroundColor: Colors.white12,
                valueColor: const AlwaysStoppedAnimation(Color(0xFFD6489A)),
              ),
            ),
            Text(
              '$_secondsLeft',
              style: const TextStyle(fontFamily: displayFont, fontSize: 64, fontWeight: FontWeight.w800, color: Colors.white),
            ),
          ],
        ),
        const SizedBox(height: 20),
        const Text('Sending SOS unless cancelled…', style: TextStyle(color: Colors.white70)),
        const SizedBox(height: 24),
        _cancelButton(_cancelDuringArming),
      ],
    );
  }

  Widget _buildRelaying() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const CircularProgressIndicator(color: Color(0xFFD6489A)),
        const SizedBox(height: 16),
        Text(
          _cancelRequested ? 'Cancelling…' : 'Relaying SOS…',
          style: const TextStyle(fontSize: 20, color: Colors.white),
        ),
        const SizedBox(height: 24),
        if (!_cancelRequested) _cancelButton(_cancelDuringRelay),
      ],
    );
  }

  Widget _buildCancelledLocal() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Icon(Icons.check_circle_outline, size: 48, color: Colors.white70),
        const SizedBox(height: 12),
        const Text('Cancelled — no report was sent.', style: TextStyle(color: Colors.white)),
        const SizedBox(height: 24),
        ElevatedButton(onPressed: _reset, child: const Text('Back')),
      ],
    );
  }

  Widget _buildSettled() {
    final status = _finalStatus?.status ?? 'unknown';
    final label = switch (status) {
      'cancelled' => 'Cancelled — no responders were dispatched.',
      'new' => 'Sent. Waiting for a responder to acknowledge.',
      'acknowledged' => 'Acknowledged — responders are coordinating.',
      'dispatched' => 'Team dispatched — help is on the way.',
      'resolved' => 'Marked resolved by a responder.',
      _ => 'Status unknown — check your connection.',
    };
    final cancelButNotCancelled = _cancelRequested && status != 'cancelled';

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          status == 'cancelled' ? Icons.check_circle_outline : Icons.warning_amber_rounded,
          size: 48,
          color: status == 'cancelled' ? Colors.white70 : const Color(0xFFD6489A),
        ),
        const SizedBox(height: 12),
        Text(label, textAlign: TextAlign.center, style: const TextStyle(fontSize: 18, color: Colors.white)),
        if (cancelButNotCancelled) ...[
          const SizedBox(height: 8),
          const Text(
            'Your cancel request was recorded, but responders were already alerted before it arrived.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white54, fontSize: 13),
          ),
        ],
        const SizedBox(height: 24),
        ElevatedButton(onPressed: _reset, child: const Text('Back')),
      ],
    );
  }

  Widget _cancelButton(VoidCallback onPressed) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(foregroundColor: Colors.white, side: const BorderSide(color: Colors.white38)),
      child: const Text('Cancel'),
    );
  }
}
