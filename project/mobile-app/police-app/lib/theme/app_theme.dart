import 'package:flutter/material.dart';

/// Design tokens shared with the website and victim-app — same dark ground,
/// same categorical source colors, same "beacon" brand accent (life-vest
/// yellow), with the responder app's teal kept as its own role identity
/// ("calm authority" vs. the victim app's urgent SOS pink).
class AppColors {
  static const bg = Color(0xFF0B1210);
  static const panel = Color(0xFF101A17);
  static const panelBorder = Color(0xFF1D2B27);
  static const ink = Color(0xFFE7EDE9);
  static const inkSoft = Color(0xFF93A39C);
  static const inkFaint = Color(0xFF5C6D66);
  static const responder = Color(0xFF4FB3AE);
  static const responderLight = Color(0xFF7ED4CF);
  static const sos = Color(0xFFD6489A);
  static const bystander = Color(0xFF5B8DEF);
  static const cluster = Color(0xFFE2603F);
  /// Same brand beacon as the website/victim-app. Used here for escalation
  /// — replaces a plain red/orange "escalated" flag that was too close in
  /// hue to --cluster's orange to tell apart at a glance.
  static const beacon = Color(0xFFFDC500);
  static const beaconInk = Color(0xFF1A1400);
}

/// Same pairing as the website and victim-app: a condensed civic-signage
/// display face for headlines/big numbers, a humanist "authority" sans for
/// body/UI text — not the generic geometric sans every AI-generated app
/// reaches for.
const displayFont = 'Big Shoulders Display';
const fontFamily = 'Public Sans';

ThemeData buildResponderTheme() {
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    fontFamily: fontFamily,
    scaffoldBackgroundColor: AppColors.bg,
    colorScheme: ColorScheme.fromSeed(
      seedColor: AppColors.responder,
      brightness: Brightness.dark,
    ).copyWith(
      primary: AppColors.responder,
      surface: AppColors.panel,
      onSurface: AppColors.ink,
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: TextStyle(
        fontFamily: displayFont,
        color: AppColors.ink,
        fontSize: 23,
        fontWeight: FontWeight.w800,
        letterSpacing: 0.2,
      ),
      iconTheme: IconThemeData(color: AppColors.ink),
    ),
    textTheme: const TextTheme(
      headlineMedium: TextStyle(
        fontFamily: displayFont,
        color: AppColors.ink,
        fontWeight: FontWeight.w800,
        fontSize: 30,
        letterSpacing: 0.1,
      ),
      bodyMedium: TextStyle(fontFamily: fontFamily, color: AppColors.inkSoft),
    ),
    cardTheme: CardThemeData(
      color: AppColors.panel,
      elevation: 4,
      shadowColor: Colors.black.withValues(alpha: 0.4),
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: AppColors.panelBorder),
      ),
    ),
    tabBarTheme: const TabBarThemeData(
      labelColor: AppColors.ink,
      unselectedLabelColor: AppColors.inkFaint,
      indicatorColor: AppColors.responder,
      labelStyle: TextStyle(fontFamily: fontFamily, fontWeight: FontWeight.w700, fontSize: 12),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 14),
        textStyle: const TextStyle(fontFamily: fontFamily, fontWeight: FontWeight.w700),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.05),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.panelBorder),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.panelBorder),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: AppColors.responder),
      ),
    ),
  );
}

/// Topographic contour rings — same motif and technique as victim-app's
/// AppBackground and the website's CSS version, teal/beacon-tinted here.
class _ContourPainter extends CustomPainter {
  const _ContourPainter();

  void _rings(Canvas canvas, Offset center, double spacing, Color color, int count) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (var i = 1; i <= count; i++) {
      canvas.drawCircle(center, spacing * i, paint);
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    _rings(canvas, Offset(size.width * 0.06, size.height * 0.04), 32, const Color(0x14E7EDE9), 15);
    _rings(canvas, Offset(size.width * 0.96, size.height * 0.05), 40, const Color(0x224FB3AE), 12);
    _rings(canvas, Offset(size.width * 0.92, size.height * 0.95), 36, const Color(0x1AFDC500), 11);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Atmospheric backdrop — contour texture + a soft teal wash, matching
/// victim-app's technique for this app's own identity.
class AppBackground extends StatelessWidget {
  final Widget child;
  const AppBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        const Positioned.fill(child: CustomPaint(painter: _ContourPainter())),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(-0.9, -1.0),
              radius: 1.3,
              colors: [Color(0x2E4FB3AE), Colors.transparent],
            ),
          ),
        ),
        child,
      ],
    );
  }
}

/// Small branded mark reused on the login screen and home AppBar so this
/// app visually matches the victim-app and the landing page.
class BrandMark extends StatelessWidget {
  final double size;
  const BrandMark({super.key, this.size = 44});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [AppColors.responderLight, AppColors.responder],
        ),
        borderRadius: BorderRadius.circular(size * 0.27),
        boxShadow: [BoxShadow(color: AppColors.responder.withValues(alpha: 0.35), blurRadius: 14, offset: const Offset(0, 4))],
      ),
      alignment: Alignment.center,
      child: Icon(Icons.shield_moon_rounded, color: Colors.white, size: size * 0.5),
    );
  }
}

/// Staggered entrance: fades, rises, and scales a child in after `delay`.
/// Wrap each item in a list with an index-proportional delay for a
/// stagger effect — same easing/overlap technique as victim-app's version.
class FadeSlideIn extends StatefulWidget {
  final Widget child;
  final Duration delay;
  const FadeSlideIn({super.key, required this.child, this.delay = Duration.zero});

  @override
  State<FadeSlideIn> createState() => _FadeSlideInState();
}

class _FadeSlideInState extends State<FadeSlideIn> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 640));
  late final Animation<double> _fade = CurvedAnimation(parent: _controller, curve: const Interval(0.0, 0.65, curve: Curves.easeOut));
  late final Animation<Offset> _slide =
      Tween<Offset>(begin: const Offset(0, 18), end: Offset.zero).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));
  late final Animation<double> _scale =
      Tween<double>(begin: 0.96, end: 1.0).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));

  @override
  void initState() {
    super.initState();
    Future.delayed(widget.delay, () {
      if (mounted) _controller.forward();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) => Opacity(
        opacity: _fade.value,
        child: Transform.translate(
          offset: _slide.value,
          child: Transform.scale(scale: _scale.value, child: child),
        ),
      ),
    );
  }
}
