import 'dart:ui';
import 'package:flutter/material.dart';

/// Design tokens shared with the website (project/website/*/src/style.css)
/// — same dark ground, same categorical source colors, same "beacon"
/// brand accent (life-vest yellow) and typography, so switching between
/// the marketing site and this app doesn't feel like a different product.
class AppColors {
  static const bg = Color(0xFF0B1210);
  static const panel = Color(0xFF101A17);
  static const panelBorder = Color(0xFF1D2B27);
  static const ink = Color(0xFFE7EDE9);
  static const inkSoft = Color(0xFF93A39C);
  static const inkFaint = Color(0xFF5C6D66);
  static const sos = Color(0xFFD6489A);
  static const sosLight = Color(0xFFF17FC0);
  static const bystander = Color(0xFF5B8DEF);
  static const cluster = Color(0xFFE2603F);
  /// Dominant brand accent — life-vest yellow. Reserved for "the thing to
  /// notice" (hints, status beacons) so it never competes with --sos, which
  /// stays the one color that means "this is the emergency action."
  static const beacon = Color(0xFFFDC500);
  static const beaconInk = Color(0xFF1A1400);
}

/// Condensed civic-signage display face for headlines/big numbers — the
/// same pairing as the website (Big Shoulders Display + Public Sans), not
/// a generic geometric sans every AI-generated app reaches for.
const displayFont = 'Big Shoulders Display';
const fontFamily = 'Public Sans';

ThemeData buildSafeSphereTheme() {
  return ThemeData(
    useMaterial3: true,
    brightness: Brightness.dark,
    fontFamily: fontFamily,
    scaffoldBackgroundColor: AppColors.bg,
    colorScheme: ColorScheme.fromSeed(
      seedColor: AppColors.sos,
      brightness: Brightness.dark,
    ).copyWith(
      primary: AppColors.sos,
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
        fontSize: 24,
        fontWeight: FontWeight.w800,
        letterSpacing: 0.2,
      ),
      iconTheme: IconThemeData(color: AppColors.ink),
    ),
    cardTheme: CardThemeData(
      color: AppColors.panel,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: AppColors.panelBorder),
      ),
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
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(vertical: 14),
        textStyle: const TextStyle(fontFamily: fontFamily, fontWeight: FontWeight.w700),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.ink,
        textStyle: const TextStyle(fontFamily: fontFamily, fontWeight: FontWeight.w700),
        side: const BorderSide(color: AppColors.panelBorder),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    ),
  );
}

/// Topographic contour rings — the elevation-map motif this whole product
/// is themed around, painted directly instead of faked with blurred
/// gradient blobs. Same device the landing page uses (repeating rings at a
/// few focal points), ported to a CustomPainter since CSS isn't available.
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
    _rings(canvas, Offset(size.width * 0.08, size.height * 0.06), 30, const Color(0x14E7EDE9), 16);
    _rings(canvas, Offset(size.width * 0.95, size.height * 0.02), 38, const Color(0x22FDC500), 12);
    _rings(canvas, Offset(size.width * 0.9, size.height * 0.92), 34, const Color(0x1AD6489A), 12);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Atmospheric backdrop: contour texture + a soft color wash. Every screen
/// in this app should sit on top of it instead of the flat bg color.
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
              colors: [Color(0x28D6489A), Colors.transparent],
            ),
          ),
        ),
        child,
      ],
    );
  }
}

/// Small branded mark reused wherever the app needs to look like the same
/// product as the landing page (zone picker header, home AppBar leading).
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
          colors: [AppColors.sosLight, AppColors.sos],
        ),
        borderRadius: BorderRadius.circular(size * 0.27),
        boxShadow: [BoxShadow(color: AppColors.sos.withValues(alpha: 0.35), blurRadius: 14, offset: const Offset(0, 4))],
      ),
      alignment: Alignment.center,
      child: Icon(Icons.health_and_safety_rounded, color: Colors.white, size: size * 0.5),
    );
  }
}

/// A faint status pill, e.g. "Monitoring · Zone A — Riverside Ward" — tinted
/// with the beacon color since it IS literally a live-monitoring signal.
class StatusChip extends StatelessWidget {
  final String label;
  const StatusChip({super.key, required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.beacon.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.beacon.withValues(alpha: 0.4)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: const BoxDecoration(shape: BoxShape.circle, color: AppColors.beacon),
          ),
          const SizedBox(width: 8),
          Text(
            label,
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.beacon, fontSize: 12, fontWeight: FontWeight.w700),
          ),
        ],
      ),
    );
  }
}

/// A small glass explainer card used to fill dead space with actually
/// useful context instead of leaving it empty.
class HintCard extends StatelessWidget {
  final String text;
  final IconData icon;
  const HintCard({super.key, required this.text, this.icon = Icons.info_outline_rounded});

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 14, sigmaY: 14),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 300),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: Colors.white38, size: 16),
              const SizedBox(width: 10),
              Expanded(child: Text(text, style: const TextStyle(color: Colors.white54, fontSize: 12, height: 1.4))),
            ],
          ),
        ),
      ),
    );
  }
}

/// Staggered entrance: fades, rises, and scales a child in after `delay`.
/// Wrap each item in a list/grid with an index-proportional delay for a
/// stagger effect. The fade finishes slightly before the motion settles
/// (Interval below) — a small overlap that reads as smoother/more premium
/// than opacity and position landing at exactly the same instant.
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
      Tween<Offset>(begin: const Offset(0, 22), end: Offset.zero).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));
  late final Animation<double> _scale =
      Tween<double>(begin: 0.94, end: 1.0).animate(CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic));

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

class NavItem {
  final IconData icon;
  final String label;
  const NavItem({required this.icon, required this.label});
}

/// Floating glass pill nav bar — replaces the stock Material NavigationBar.
class GlassNavBar extends StatelessWidget {
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final List<NavItem> items;
  final Color accent;
  const GlassNavBar({
    super.key,
    required this.selectedIndex,
    required this.onSelected,
    required this.items,
    this.accent = AppColors.sos,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 0, 20, 12 + MediaQuery.of(context).padding.bottom),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(28),
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 20, sigmaY: 20),
          child: Container(
            height: 58,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: AppColors.panel.withValues(alpha: 0.78),
              borderRadius: BorderRadius.circular(28),
              border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
            ),
            child: Row(
              children: List.generate(items.length, (i) {
                final selected = i == selectedIndex;
                return Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => onSelected(i),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      margin: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
                      decoration: BoxDecoration(
                        color: selected ? accent.withValues(alpha: 0.16) : Colors.transparent,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          AnimatedScale(
                            duration: const Duration(milliseconds: 260),
                            curve: Curves.easeOutCubic,
                            scale: selected ? 1.08 : 1.0,
                            child: Icon(items[i].icon, size: 21, color: selected ? accent : AppColors.inkFaint),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            items[i].label,
                            style: TextStyle(
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 0.3,
                              color: selected ? accent : AppColors.inkFaint,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }),
            ),
          ),
        ),
      ),
    );
  }
}
