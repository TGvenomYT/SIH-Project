import 'package:flutter/material.dart';
import '../models/incident.dart';
import '../services/supabase_service.dart';
import 'incident_tile.dart';

/// Bottom sheet with incident detail + the acknowledge/dispatch/resolve/
/// reopen actions, each going through the officer-only RPCs.
void showIncidentSheet(BuildContext context, Incident incident, VoidCallback onChanged) {
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => _IncidentSheet(incident: incident, onChanged: onChanged),
  );
}

class _IncidentSheet extends StatefulWidget {
  final Incident incident;
  final VoidCallback onChanged;
  const _IncidentSheet({required this.incident, required this.onChanged});

  @override
  State<_IncidentSheet> createState() => _IncidentSheetState();
}

class _IncidentSheetState extends State<_IncidentSheet> {
  bool _busy = false;
  String? _error;

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
      widget.onChanged();
      if (mounted) Navigator.of(context).pop();
    } catch (e) {
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final i = widget.incident;
    final svc = SupabaseService.instance;

    // isScrollControlled on showModalBottomSheet only lets the SHEET grow
    // to full screen height — it does NOT make its content scrollable.
    // A plain Column here overflows once content is tall enough (landscape,
    // a long note + tags + escalation/mesh/cancel notices + action
    // buttons all at once) — the same overflow-risk shape already found
    // and fixed three times in the sibling victim-app's screens.
    return SingleChildScrollView(
      child: Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 20,
        bottom: MediaQuery.of(context).viewInsets.bottom + 20,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(sourceLabel[i.source] ?? i.source, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 4),
          Text('Status: ${statusLabel[i.status] ?? i.status}'),
          if (i.zone != null) Text('Zone: ${i.zone}'),
          if (i.lat != null && i.lng != null)
            Text('Location: ${i.lat!.toStringAsFixed(5)}, ${i.lng!.toStringAsFixed(5)}'
                '${i.accuracyM != null ? " (±${i.accuracyM!.round()}m)" : ""}'),
          if (i.note != null && i.note!.isNotEmpty) Text('Note: ${i.note}'),
          if (i.tags != null && i.tags!.isNotEmpty) Text('Tags: ${i.tags!.join(", ")}'),
          if (i.source == 'cluster')
            Text('Confidence: ${i.confidence}',
                style: TextStyle(color: i.confidence == 'low' ? Colors.grey : Colors.orangeAccent)),
          if (i.transport == 'mesh')
            Text('Arrived via mesh relay${i.hopCount != null ? ", ${i.hopCount} hop(s)" : ""} — '
                'treat with extra caution, delivery over mesh is not guaranteed and a cancel may be in flight behind it.',
                style: const TextStyle(color: Colors.orangeAccent)),
          if (i.hasUnresolvedCancelAttempt)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                    color: Colors.amber.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(6)),
                child: const Text(
                  'The reporter attempted to cancel this after it was already dispatched/resolved. '
                  'Their status could not be changed automatically — verify in person.',
                ),
              ),
            ),
          const SizedBox(height: 16),
          if (_error != null) ...[
            Text(_error!, style: const TextStyle(color: Colors.redAccent)),
            const SizedBox(height: 8),
          ],
          if (_busy) const Center(child: CircularProgressIndicator()) else _actions(i, svc),
        ],
      ),
      ),
    );
  }

  Widget _actions(Incident i, SupabaseService svc) {
    final buttons = <Widget>[];
    if (i.status == 'new') {
      buttons.add(FilledButton(
        onPressed: () => _run(() => svc.acknowledge(i.id)),
        child: const Text('Acknowledge'),
      ));
    }
    if (i.status == 'new' || i.status == 'acknowledged') {
      buttons.add(FilledButton(
        onPressed: () => _run(() => svc.dispatch(i.id)),
        child: const Text('Dispatch team'),
      ));
    }
    if (i.status == 'new' || i.status == 'acknowledged' || i.status == 'dispatched') {
      buttons.add(OutlinedButton(
        onPressed: () => _run(() => svc.resolve(i.id)),
        child: const Text('Mark resolved'),
      ));
    }
    if (i.status == 'resolved') {
      buttons.add(FilledButton.tonal(
        onPressed: () => _run(() => svc.reopen(i.id)),
        child: const Text('Reopen (undo resolve)'),
      ));
    }
    if (buttons.isEmpty) {
      return const Text('No actions available — incident is cancelled.', style: TextStyle(color: Colors.grey));
    }
    return Wrap(spacing: 8, runSpacing: 8, children: buttons);
  }
}
