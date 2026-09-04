import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../services/location_service.dart';
import '../services/supabase_service.dart';
import '../theme/app_theme.dart';

enum _Stage { form, sending, sent, error }

/// Anyone nearby can report a victim who can't act at all — no login beyond
/// the same anonymous session the app already has. Chip set matches
/// poc-dashboard/src/bystanderApp.js.
class BystanderTab extends StatefulWidget {
  final SupabaseService supabaseService;
  final String zone;
  const BystanderTab({super.key, required this.supabaseService, required this.zone});

  @override
  State<BystanderTab> createState() => _BystanderTabState();
}

class _BystanderTabState extends State<BystanderTab> {
  static const _chips = ['Injured', 'Trapped', 'Unconscious', 'Needs evacuation'];
  static const _chipIcons = {
    'Injured': Icons.healing_rounded,
    'Trapped': Icons.warning_amber_rounded,
    'Unconscious': Icons.airline_seat_flat_rounded,
    'Needs evacuation': Icons.directions_run_rounded,
  };
  final _selected = <String>{};
  final _noteController = TextEditingController();
  final _locationService = LocationService();
  _Stage _stage = _Stage.form;
  // Generated once per report attempt and REUSED across retries (unlike a
  // fresh id per _submit() call) — mirrors the SOS flow's idempotent-id
  // pattern. Without this, a report that actually landed server-side but
  // whose response was lost (timeout) would create a genuine DUPLICATE
  // report on retry instead of fl_report_incident's on-conflict-do-nothing
  // deduping it, defeating the whole point of that design for exactly the
  // flow (anonymous, possibly-flaky connectivity) it matters most for.
  String? _pendingId;

  @override
  void dispose() {
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() => _stage = _Stage.sending);
    _pendingId ??= const Uuid().v4();
    try {
      final fix = await _locationService.getCurrentFix();
      await widget.supabaseService.transmission.reportIncident(
        id: _pendingId!,
        source: 'bystander',
        lat: fix?.lat ?? 20.5937,
        lng: fix?.lng ?? 78.9629,
        accuracyM: fix?.accuracyM,
        zone: widget.zone,
        tags: _selected.toList(),
        note: _noteController.text.trim().isEmpty ? null : _noteController.text.trim(),
      );
      if (!mounted) return;
      setState(() => _stage = _Stage.sent);
    } catch (_) {
      if (!mounted) return;
      setState(() => _stage = _Stage.error);
    }
  }

  void _reset() {
    setState(() {
      _selected.clear();
      _noteController.clear();
      _stage = _Stage.form;
      _pendingId = null; // a genuinely new report gets a fresh id
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_stage == _Stage.sent) {
      // LayoutBuilder + scroll-if-needed: same overflow risk confirmed
      // on-device for sos_tab.dart's equivalent confirmation screen in
      // landscape — see its build() for the full explanation.
      return LayoutBuilder(
        builder: (context, constraints) {
          return SingleChildScrollView(
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.check_circle_outline, size: 48, color: Colors.white70),
                      const SizedBox(height: 12),
                      const Text('Report sent to responders.', style: TextStyle(color: Colors.white, fontSize: 18)),
                      const SizedBox(height: 24),
                      ElevatedButton(onPressed: _reset, child: const Text('Report another')),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
    }

    return SingleChildScrollView(
      // The keyboard opening while typing the note field shrinks available
      // height enough to overflow this form without a scroll wrapper —
      // confirmed by the same bug class found in the SOS tab.
      padding: const EdgeInsets.fromLTRB(20, 20, 20, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: AppColors.bystander.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(11),
                ),
                alignment: Alignment.center,
                child: const Icon(Icons.campaign_rounded, color: AppColors.bystander, size: 20),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Text(
                  'Report a victim nearby',
                  style: TextStyle(fontFamily: displayFont, fontSize: 24, fontWeight: FontWeight.w800, color: Colors.white),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          const Text('No login needed. Use this for someone who cannot use their own phone.',
              style: TextStyle(color: Colors.white54, fontSize: 13)),
          const SizedBox(height: 14),
          GridView.count(
            crossAxisCount: 2,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
            childAspectRatio: 2.1,
            children: _chips.asMap().entries.map((entry) {
              final label = entry.value;
              final active = _selected.contains(label);
              return FadeSlideIn(
                delay: Duration(milliseconds: 70 * entry.key),
                child: _TagCard(
                  label: label,
                  icon: _chipIcons[label]!,
                  selected: active,
                  onTap: () => setState(() => active ? _selected.remove(label) : _selected.add(label)),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _noteController,
            maxLines: 2,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              hintText: 'Optional note (location details, condition, etc.)',
              hintStyle: const TextStyle(color: Colors.white38),
              filled: true,
              fillColor: Colors.white.withValues(alpha: 0.04),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Colors.white12),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: Colors.white12),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: const BorderSide(color: AppColors.bystander),
              ),
            ),
          ),
          if (_stage == _Stage.error) ...[
            const SizedBox(height: 12),
            const Text('Could not send — check your connection and try again.', style: TextStyle(color: Colors.orange)),
          ],
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppColors.bystander),
              onPressed: _stage == _Stage.sending || _selected.isEmpty ? null : _submit,
              child: _stage == _Stage.sending
                  ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : const Text('Send report'),
            ),
          ),
        ],
      ),
    );
  }
}

class _TagCard extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  const _TagCard({required this.label, required this.icon, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? AppColors.bystander.withValues(alpha: 0.18) : Colors.white.withValues(alpha: 0.04),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: selected ? AppColors.bystander : Colors.white.withValues(alpha: 0.08)),
          boxShadow: selected
              ? [BoxShadow(color: AppColors.bystander.withValues(alpha: 0.3), blurRadius: 14, offset: const Offset(0, 4))]
              : null,
        ),
        child: Row(
          children: [
            Icon(icon, size: 18, color: selected ? AppColors.bystander : Colors.white54),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: selected ? Colors.white : Colors.white70,
                  fontSize: 13,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
