import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/material.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../services/checkin_service.dart';
import '../services/location_service.dart';
import '../services/motion_detector.dart';
import '../services/supabase_service.dart';
import 'bystander_tab.dart';
import 'checkin_dialog.dart';
import 'map_tab.dart';
import 'shelter_tab.dart';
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
  CheckinService? _checkinService;
  StreamSubscription<CheckinPrompt>? _checkinSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initDevice();
  }

  Future<void> _initDevice() async {
    // getCurrentFix() can throw (e.g. Geolocator's own timeLimit expiring
    // with no fix). This runs unawaited from initState(), so an uncaught
    // throw here would silently strand the whole app with no deviceId ever
    // set - no SOS, no bystander report, no mesh relay start. A missing fix
    // must degrade to the India-default fallback below, never abort launch.
    LocationFix? fix;
    try {
      fix = await LocationService().getCurrentFix();
    } catch (_) {
      fix = null;
    }
    final id = await widget.supabaseService.ensureDeviceRow(
      zone: widget.zone,
      lat: fix?.lat ?? 20.5937,
      lng: fix?.lng ?? 78.9629,
    );
    if (!mounted) return;
    setState(() => _deviceId = id);

    // LocalLink mesh: every victim-app device also advertises/discovers as
    // a relay node, whether or not it ever needs to send its own SOS —
    // that's what lets a device with connectivity carry someone else's
    // incident the last mile. Best-effort: a device that never grants the
    // Bluetooth/nearby permissions just falls back to direct-only, silently.
    unawaited(widget.supabaseService.transmission.start('SafeSphere-$id'));

    // Layer 1.5: human-in-the-loop check-in — see checkin_service.dart.
    // Started after the device row exists (it needs the device id to know
    // which incidents are "about me") but doesn't block anything else.
    _checkinService = CheckinService(widget.supabaseService.client, id);
    unawaited(_checkinService!.start());
    _checkinSub = _checkinService!.prompts.listen(_onCheckinPrompt);

    // Layer-1 passive telemetry: last_touch_at bumps ONLY on a real app
    // foreground resume (see didChangeAppLifecycleState below) — the 60s
    // timer below intentionally never touches it (LOOPHOLE FIX,
    // 2026-09-02, part C: it used to, which meant last_touch_at never
    // went stale for any live app instance, only synthetic demo data —
    // see touchDevice()'s doc comment in supabase_service.dart).
    // last_motion_at bumps from a lightweight accelerometer threshold on
    // that same ~60s interval, batched so an idle-but-open app doesn't
    // spam the DB with every individual jostle.
    //
    // LOOPHOLE FIX (2026-09-09, tilted-phone blind spot): the threshold
    // used to be computed inline off the L1 sum (|x|+|y|+|z|), which is
    // not orientation-invariant — a tilted-but-motionless phone read as
    // permanently moving, so Layer 1 silently never fired for it. The
    // gate now lives in isRealMotion() (Euclidean norm), with the full
    // explanation and a regression test beside it.
    _accelSub = accelerometerEventStream().listen((e) {
      if (isRealMotion(e.x, e.y, e.z)) {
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
        // GPS fetch/upload this tick — just a heartbeat (motion/charging
        // state only, NOT last_touch_at — see touchDevice()'s doc
        // comment for why that must stay a real-signal-only field).
        widget.supabaseService.touchDevice(
          _deviceId!,
          motionAt: _lastMotionAt,
          isCharging: charging,
        );
        return;
      }

      // Refresh position too, not just the motion timestamp — see
      // touchDevice()'s doc comment for why a stale position undermines
      // Layer-1 clustering. Still not a `touch:` bump — see above.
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

  void _onCheckinPrompt(CheckinPrompt prompt) {
    if (!mounted || _deviceId == null) return;
    showCheckinDialog(
      context,
      supabaseService: widget.supabaseService,
      checkinService: _checkinService!,
      deviceId: _deviceId!,
      prompt: prompt,
    );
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
      // The one real "touch" signal: a human brought this app to the
      // foreground, which a background heartbeat can never fake.
      _lastMotionAt = DateTime.now();
      widget.supabaseService.touchDevice(_deviceId!, motionAt: _lastMotionAt, touch: true);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _accelSub?.cancel();
    _telemetryTimer?.cancel();
    _checkinSub?.cancel();
    _checkinService?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tabs = [
      SosTab(supabaseService: widget.supabaseService, zone: widget.zone, deviceId: _deviceId),
      BystanderTab(supabaseService: widget.supabaseService, zone: widget.zone),
      MapTab(supabaseService: widget.supabaseService, zone: widget.zone, deviceId: _deviceId),
      ShelterTab(supabaseService: widget.supabaseService, zone: widget.zone, deviceId: _deviceId),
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
          NavItem(icon: Icons.holiday_village_rounded, label: 'Shelter'),
        ],
      ),
    );
  }
}
