import 'dart:math' as math;

/// Layer 1's motion gate, kept as a pure function so it can be tested
/// without a sensor, a widget or a device.
///
/// `sensors_plus`' [accelerometerEventStream] reports total proper
/// acceleration, gravity included — so a phone lying perfectly still
/// still reads ~9.8 m/s². Real movement is therefore whatever is left
/// once gravity's magnitude is subtracted.
///
/// The magnitude MUST be the Euclidean norm. The obvious-looking L1 sum
/// (|x|+|y|+|z|) is not orientation-invariant: for a stationary phone it
/// reads 9.8 only when one axis is aligned with gravity and rises toward
/// 9.8·√3 ≈ 16.97 as the phone tilts. Using it (as this code did until
/// 2026-09-09) made any tilted-but-motionless phone look permanently in
/// motion, so `last_motion_at` never aged, `fl_stalled_devices` never
/// returned it, and Layer 1 silently never fired for it — precisely the
/// postures a real victim's phone is in. See home_screen.dart.
const double kGravityMs2 = 9.8;

/// Movement beyond this much acceleration (m/s², gravity removed) counts
/// as the phone having been moved. Deliberately coarse: this is a
/// moved/not-moved gate, not a distress classifier.
const double kMotionThresholdMs2 = 1.5;

/// True when this accelerometer sample represents real movement rather
/// than a phone at rest in some arbitrary orientation.
bool isRealMotion(double x, double y, double z) {
  final magnitude = math.sqrt(x * x + y * y + z * z);
  return (magnitude - kGravityMs2).abs() > kMotionThresholdMs2;
}
