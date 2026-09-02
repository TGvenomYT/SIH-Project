import 'package:flutter/material.dart';

import '../services/checkin_service.dart';
import '../services/supabase_service.dart';
import '../theme/app_theme.dart';

/// The victim's confirm/deny screen for a Layer-1.5 check-in prompt.
/// Deliberately NOT barrier-dismissible-as-a-response: closing this
/// without tapping a button records nothing (the incident stays open,
/// same as if the prompt were never seen — the existing escalation
/// timeout is what fails safe here, not a silent "safe" default).
Future<void> showCheckinDialog(
  BuildContext context, {
  required SupabaseService supabaseService,
  required CheckinService checkinService,
  required String deviceId,
  required CheckinPrompt prompt,
}) {
  return showDialog(
    context: context,
    barrierDismissible: true,
    barrierColor: Colors.black87,
    builder: (context) => _CheckinDialog(
      supabaseService: supabaseService,
      checkinService: checkinService,
      deviceId: deviceId,
      prompt: prompt,
    ),
  );
}

class _CheckinDialog extends StatefulWidget {
  final SupabaseService supabaseService;
  final CheckinService checkinService;
  final String deviceId;
  final CheckinPrompt prompt;
  const _CheckinDialog({
    required this.supabaseService,
    required this.checkinService,
    required this.deviceId,
    required this.prompt,
  });

  @override
  State<_CheckinDialog> createState() => _CheckinDialogState();
}

enum _CheckinPhase { asking, sending, safeSent, helpSent, failed }

class _CheckinDialogState extends State<_CheckinDialog> {
  _CheckinPhase _phase = _CheckinPhase.asking;

  Future<void> _respond(String response) async {
    setState(() => _phase = _CheckinPhase.sending);
    try {
      await widget.supabaseService
          .respondCheckin(incidentId: widget.prompt.incidentId, deviceId: widget.deviceId, response: response)
          .timeout(const Duration(seconds: 15));
      widget.checkinService.markHandled(widget.prompt.incidentId);
      await widget.checkinService.dismissNotification(widget.prompt.incidentId);
      if (!mounted) return;
      setState(() => _phase = response == 'help' ? _CheckinPhase.helpSent : _CheckinPhase.safeSent);
    } catch (_) {
      if (!mounted) return;
      setState(() => _phase = _CheckinPhase.failed);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: AppColors.panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: const BorderSide(color: AppColors.panelBorder)),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: switch (_phase) {
          _CheckinPhase.asking || _CheckinPhase.sending || _CheckinPhase.failed => _buildAsking(),
          _CheckinPhase.safeSent => _buildDone(
              icon: Icons.check_circle_outline,
              color: Colors.white70,
              text: "Thanks — recorded. If everyone in your group checks in safe, this clears automatically.",
            ),
          _CheckinPhase.helpSent => _buildDone(
              icon: Icons.warning_amber_rounded,
              color: AppColors.sos,
              text: 'Responders have been alerted with high priority.',
            ),
        },
      ),
    );
  }

  Widget _buildAsking() {
    final sending = _phase == _CheckinPhase.sending;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Icon(Icons.warning_amber_rounded, size: 40, color: AppColors.beacon),
        const SizedBox(height: 12),
        const Text(
          'Are you safe?',
          textAlign: TextAlign.center,
          style: TextStyle(fontFamily: displayFont, fontSize: 24, fontWeight: FontWeight.w800, color: Colors.white),
        ),
        const SizedBox(height: 8),
        Text(
          'Several phones near you in ${widget.prompt.zone} have gone still for a while. '
          'This could be nothing — but if you need help, tell us now.',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white70, fontSize: 14),
        ),
        if (_phase == _CheckinPhase.failed) ...[
          const SizedBox(height: 8),
          const Text(
            "Couldn't reach the server — check your connection and try again.",
            textAlign: TextAlign.center,
            style: TextStyle(color: AppColors.sos, fontSize: 12),
          ),
        ],
        const SizedBox(height: 20),
        ElevatedButton.icon(
          onPressed: sending ? null : () => _respond('help'),
          icon: const Icon(Icons.sos_rounded),
          label: const Text('I NEED HELP'),
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.sos,
            foregroundColor: Colors.white,
            padding: const EdgeInsets.symmetric(vertical: 14),
          ),
        ),
        const SizedBox(height: 10),
        OutlinedButton(
          onPressed: sending ? null : () => _respond('safe'),
          style: OutlinedButton.styleFrom(
            foregroundColor: Colors.white,
            side: const BorderSide(color: Colors.white38),
            padding: const EdgeInsets.symmetric(vertical: 14),
          ),
          child: sending ? const SizedBox(height: 18, width: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Text("I'M SAFE"),
        ),
      ],
    );
  }

  Widget _buildDone({required IconData icon, required Color color, required String text}) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 40, color: color),
        const SizedBox(height: 12),
        Text(text, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontSize: 15)),
        const SizedBox(height: 20),
        ElevatedButton(onPressed: () => Navigator.of(context).pop(), child: const Text('Close')),
      ],
    );
  }
}
