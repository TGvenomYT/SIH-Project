import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:victim_app/services/motion_detector.dart';

/// Gravity resolved onto the three axes for a phone held perfectly still
/// at [pitch]/[roll] radians — i.e. what the accelerometer actually
/// reports for a motionless phone in that posture.
List<double> gravityAt(double pitch, double roll) => [
      kGravityMs2 * math.sin(roll) * math.cos(pitch),
      kGravityMs2 * math.sin(pitch),
      kGravityMs2 * math.cos(roll) * math.cos(pitch),
    ];

void main() {
  group('isRealMotion', () {
    test('a phone lying flat and still is not motion', () {
      expect(isRealMotion(0, 0, kGravityMs2), isFalse);
    });

    // THE REGRESSION (2026-09-09). The old L1 gate (|x|+|y|+|z|) read
    // 13.86 here — comfortably over the 1.5 threshold — so a phone
    // merely propped at an angle looked like it was being moved on every
    // single sample, forever. last_motion_at never aged and Layer 1
    // never fired for it.
    test('a phone propped at 45 degrees and still is not motion', () {
      final g = gravityAt(0, math.pi / 4);
      expect(g[0].abs() + g[1].abs() + g[2].abs(), greaterThan(11.3),
          reason: 'the old L1 sum did clear the threshold — that was the bug');
      expect(isRealMotion(g[0], g[1], g[2]), isFalse);
    });

    test('a still phone is not motion in ANY orientation', () {
      for (var pitchDeg = -90; pitchDeg <= 90; pitchDeg += 5) {
        for (var rollDeg = -180; rollDeg <= 180; rollDeg += 5) {
          final g = gravityAt(pitchDeg * math.pi / 180, rollDeg * math.pi / 180);
          expect(isRealMotion(g[0], g[1], g[2]), isFalse,
              reason: 'still phone at pitch $pitchDeg, roll $rollDeg read as moving');
        }
      }
    });

    test('a real shake is motion', () {
      expect(isRealMotion(0, 0, kGravityMs2 + 4), isTrue);
      expect(isRealMotion(5, 5, kGravityMs2), isTrue);
    });

    test('free fall is motion', () {
      // A dropped phone reads ~0 total. That is a real event, not rest.
      expect(isRealMotion(0, 0, 0), isTrue);
    });

    test('a jostle below the gate is ignored', () {
      // Deliberately coarse: this is a moved/not-moved gate, and small
      // vibration (a passing vehicle, a table knock) must not keep a
      // victim's phone looking "awake".
      expect(isRealMotion(0, 0, kGravityMs2 + 1.0), isFalse);
    });
  });
}
