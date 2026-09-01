import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../models/incident.dart';
import '../theme/app_theme.dart';

const Map<String, Color> sourceColor = {
  'sos': Color(0xFFD6489A),
  'bystander': Color(0xFF5B8DEF),
  'cluster': Color(0xFFE2603F),
};

const Map<String, String> sourceLabel = {
  'sos': 'SOS',
  'bystander': 'Bystander report',
  'cluster': 'Stillness cluster',
};

const Map<String, String> statusLabel = {
  'new': 'New',
  'acknowledged': 'Acknowledged',
  'dispatched': 'Team dispatched',
  'resolved': 'Resolved',
  'cancelled': 'Cancelled',
};

class IncidentTile extends StatelessWidget {
  final Incident incident;
  final VoidCallback onTap;
  const IncidentTile({super.key, required this.incident, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final color = sourceColor[incident.source] ?? Colors.grey;
    final escalated = incident.escalationLevel > 0;
    final lowConfidence = incident.source == 'cluster' && incident.confidence == 'low';

    return Card(
      color: escalated ? AppColors.beacon.withValues(alpha: 0.1) : null,
      shape: escalated
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
              side: BorderSide(color: AppColors.beacon.withValues(alpha: 0.55)),
            )
          : null,
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: ListTile(
        onTap: onTap,
        leading: CircleAvatar(backgroundColor: color, child: _sourceIcon(incident.source)),
        title: Row(
          children: [
            Flexible(
              child: Text(
                sourceLabel[incident.source] ?? incident.source,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (lowConfidence) ...[
              const SizedBox(width: 6),
              _chip('low-confidence', Colors.grey),
            ],
            if (escalated) ...[
              const SizedBox(width: 6),
              _chip('escalated x${incident.escalationLevel}', AppColors.beacon),
            ],
          ],
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('${statusLabel[incident.status] ?? incident.status} · '
                '${incident.zone ?? 'unknown zone'} · '
                '${DateFormat.Hm().format(incident.reportedAt)}'),
            if (incident.transport == 'mesh')
              Text('via mesh relay${incident.hopCount != null ? ", ${incident.hopCount} hops" : ""}',
                  style: const TextStyle(fontSize: 12, color: Colors.orangeAccent)),
            if (incident.hasUnresolvedCancelAttempt)
              Text(
                'Victim attempted to cancel at '
                '${DateFormat.Hm().format(incident.cancelRequestedAt!)}',
                style: const TextStyle(fontSize: 12, color: Colors.amberAccent),
              ),
          ],
        ),
        isThreeLine: incident.transport == 'mesh' || incident.hasUnresolvedCancelAttempt,
      ),
    );
  }

  Widget _sourceIcon(String source) {
    switch (source) {
      case 'sos':
        return const Icon(Icons.sos, color: Colors.white, size: 18);
      case 'bystander':
        return const Icon(Icons.visibility, color: Colors.white, size: 18);
      default:
        return const Icon(Icons.groups, color: Colors.white, size: 18);
    }
  }

  Widget _chip(String label, Color color) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        decoration: BoxDecoration(
          color: color.withValues(alpha: 0.2),
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: color),
        ),
        child: Text(label, style: TextStyle(fontSize: 10, color: color)),
      );
}
