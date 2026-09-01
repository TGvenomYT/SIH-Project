import 'package:flutter/material.dart';

import '../models/risk_zone.dart';
import '../theme/app_theme.dart';

/// First-launch only. A real product would geofence this from GPS; a picker
/// is the honest MVP stand-in (see project/mobile-app/victim-app/README.md).
class ZonePickerScreen extends StatelessWidget {
  final void Function(String zone) onChosen;
  const ZonePickerScreen({super.key, required this.onChosen});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: AppBackground(
        child: SafeArea(
        child: SingleChildScrollView(
          // Same overflow risk (and fix) confirmed on-device for
          // sos_tab.dart in landscape — see its build() for detail. This
          // screen has the same fixed-height, no-scroll-fallback shape.
          padding: const EdgeInsets.fromLTRB(24, 32, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const BrandMark(),
                  const SizedBox(width: 14),
                  Text('SafeSphere', style: Theme.of(context).textTheme.headlineMedium),
                ],
              ),
              const SizedBox(height: 32),
              const Text(
                'SET YOUR LOCATION',
                style: TextStyle(
                  color: AppColors.inkFaint,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.2,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'Which ward are you currently in? This is used to know when '
                'authorities have flagged your area as an active flood-risk zone.',
                style: TextStyle(color: AppColors.inkSoft, height: 1.4),
              ),
              const SizedBox(height: 24),
              ...kKnownZones.asMap().entries.map(
                (entry) => Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: FadeSlideIn(
                    delay: Duration(milliseconds: 90 * entry.key),
                    child: _ZoneCard(label: entry.value, onTap: () => onChosen(entry.value)),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              const Text(
                'Your zone stays on this device and is only used to check flood-risk status.',
                style: TextStyle(color: AppColors.inkFaint, fontSize: 12, height: 1.4),
              ),
            ],
          ),
        ),
        ),
      ),
    );
  }
}

class _ZoneCard extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _ZoneCard({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
        decoration: BoxDecoration(
          color: AppColors.panel.withValues(alpha: 0.9),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white.withValues(alpha: 0.06)),
          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 16, offset: const Offset(0, 6))],
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: AppColors.sos.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
              ),
              alignment: Alignment.center,
              child: const Icon(Icons.location_on_rounded, color: AppColors.sos, size: 18),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                label,
                style: const TextStyle(color: AppColors.ink, fontWeight: FontWeight.w600, fontSize: 15),
              ),
            ),
            const Icon(Icons.chevron_right_rounded, color: AppColors.inkFaint),
          ],
        ),
      ),
    );
  }
}
