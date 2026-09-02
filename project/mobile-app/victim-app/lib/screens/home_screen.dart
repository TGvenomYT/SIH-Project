import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../services/location_service.dart';
import '../services/supabase_service.dart';
import 'bystander_tab.dart';
import 'map_tab.dart';
import 'sos_tab.dart';
import '../theme/app_theme.dart';

class HomeScreen extends StatefulWidget {
  final SupabaseService supabaseService;
  final String zone;
  const HomeScreen({super.key, required this.supabaseService, required this.zone});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  int _tab = 0;
  String? _deviceId;
  StreamSubscription<AccelerometerEvent>? _accelSub;
  DateTime _lastMotionAt = DateTime.now();
  Timer? _telemetryTimer;
  final Battery _battery = Battery();
  // PRIVACY FIX (2026-09-02): full-precision, 60s GPS uploads only happen
  // while this device's own zone is a declared flood risk — see
  // _refreshZoneActive(). Layer-1 clustering never even runs for an
  // inactive zone server-side (fl_risk_zones gating), so continuous
  // precise tracking outside that window served no detection purpose,
  // only privacy cost.
  bool _zoneActive = false;
  int _telemetryTick = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initDevice();
  }

  Future<void> _initDevice() async {
    final fix = await LocationService().getCurrentFix();
    final id = await widget.supabaseService.ensureDeviceRow(
      zone: widget.zone,
      lat: fix?.lat ?? 13.02,
      lng: fix?.lng ?? 80.22,
    );
    if (!mounted) return;
    setState(() => _deviceId = id);

    // LocalLink mesh: every victim-app device also advertises/discovers as
    // a relay node, whether or not it ever needs to send its own SOS —
    // that's what lets a device with connectivity carry someone else's
    // incident the last mile. Best-effort: a device that never grants the
    // Bluetooth/nearby permissions just falls back to direct-only, silently.
    unawaited(widget.supabaseService.transmission.start('SafeSphere-$id'));

    // Layer-1 passive telemetry: last_touch_at bumps on real app foreground
    // interaction (see didChangeAppLifecycleState below); last_motion_at
    // bumps from a lightweight accelerometer threshold, both on a shared
    // ~60s upload interval so an idle-but-open app doesn't spam the DB.
    _accelSub = accelerometerEventStream().listen((e) {
      final magnitude = e.x.abs() + e.y.abs() + e.z.abs();
      if ((magnitude - 9.8).abs() > 1.5) {
        _lastMotionAt = DateTime.now();
      }
    });

    await _refreshZoneActive();

    _telemetryTimer = Timer.periodic(const Duration(seconds: 60), (_) async {
      if (_deviceId == null) return;
      _telemetryTick++;
      // Re-check whether this zone is a declared flood risk every ~5
      // minutes (not every tick) rather than once at launch, so the
      // switch flips promptly if an authority arms/disarms mid-session.
      if (_telemetryTick % 5 == 0) await _refreshZoneActive();

      final charging = await _isCharging();

      if (!_zoneActive) {
        // PRIVACY FIX: no active flood risk in this zone, so no precise
        // GPS fetch/upload this tick — just a touch bump so the device
        // row doesn't look abandoned. See field doc comment above.
        widget.supabaseService.touchDevice(
          _deviceId!,
          motionAt: _lastMotionAt,
          isCharging: charging,
        );
        return;
      }

      // Refresh position too, not just the touch/motion timestamps — see
      // touchDevice()'s doc comment for why a stale position undermines
      // Layer-1 clustering.
      final fix = await LocationService().getCurrentFix();
      widget.supabaseService.touchDevice(
        _deviceId!,
        motionAt: _lastMotionAt,
        lat: fix?.lat,
        lng: fix?.lng,
        isCharging: charging,
      );
    });
  }

  Future<void> _refreshZoneActive() async {
    try {
      final zones = await widget.supabaseService.fetchRiskZones();
      _zoneActive = zones.any((z) => z.zone == widget.zone && z.active);
    } catch (_) {
      // Fail safe on a transient network error: keep whatever state was
      // already known rather than silently going fully passive.
    }
  }

  Future<bool> _isCharging() async {
    try {
      final state = await _battery.batteryState;
      return state == BatteryState.charging || state == BatteryState.full;
    } catch (_) {
      return false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _deviceId != null) {
      _lastMotionAt = DateTime.now();
      widget.supabaseService.touchDevice(_deviceId!, motionAt: _lastMotionAt);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _accelSub?.cancel();
    _telemetryTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tabs = [
      SosTab(supabaseService: widget.supabaseService, zone: widget.zone, deviceId: _deviceId),
      BystanderTab(supabaseService: widget.supabaseService, zone: widget.zone),
      MapTab(supabaseService: widget.supabaseService, zone: widget.zone),
    ];

    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        title: Row(
          children: [
            const BrandMark(size: 32),
            const SizedBox(width: 10),
            const Text('SafeSphere'),
          ],
        ),
      ),
      body: AppBackground(
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.only(top: kToolbarHeight),
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 260),
              switchInCurve: Curves.easeOut,
              switchOutCurve: Curves.easeIn,
              transitionBuilder: (child, animation) => FadeTransition(
                opacity: animation,
                child: SlideTransition(
                  position: Tween<Offset>(begin: const Offset(0, 0.02), end: Offset.zero).animate(animation),
                  child: child,
                ),
              ),
              child: KeyedSubtree(key: ValueKey(_tab), child: tabs[_tab]),
            ),
          ),
        ),
      ),
      bottomNavigationBar: GlassNavBar(
        selectedIndex: _tab,
        onSelected: (i) => setState(() => _tab = i),
        items: const [
          NavItem(icon: Icons.sos_rounded, label: 'SOS'),
          NavItem(icon: Icons.campaign_rounded, label: 'Report'),
          NavItem(icon: Icons.map_rounded, label: 'Map'),
        ],
      ),
    );
  }
}
