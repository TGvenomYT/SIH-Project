import 'dart:async';

import 'package:flutter/material.dart';

import '../models/community_shelter.dart';
import '../services/location_service.dart';
import '../services/supabase_service.dart';
import '../theme/app_theme.dart';

/// Community shelters: neighbours offering their own homes during a
/// flood, and the request/approve handshake that discloses an address to
/// one person at a time.
///
/// The privacy model is enforced server-side, not here (see
/// fl_nearby_shelters in project/db/migrations/2026-09-05_peers-and-
/// community-shelters.sql): until an owner approves your specific
/// request, this screen is *given* a snapped ~220m position and a generic
/// name, so there is nothing precise for it to leak even by accident.
class ShelterTab extends StatefulWidget {
  final SupabaseService supabaseService;
  final String zone;
  final String? deviceId;
  const ShelterTab({super.key, required this.supabaseService, required this.zone, this.deviceId});

  @override
  State<ShelterTab> createState() => _ShelterTabState();
}

class _ShelterTabState extends State<ShelterTab> {
  final _locationService = LocationService();

  MyShelter? _myShelter;
  List<CommunityShelter> _nearby = const [];
  List<ShelterRequest> _incoming = const [];
  bool _loading = true;
  bool _busy = false;
  String? _error;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    _load();
    // A neighbour asking for space is time-critical; push notifications
    // need FCM keys this build doesn't have (see docs/third-party-apis.md),
    // so this polls instead of pretending to be push.
    _pollTimer = Timer.periodic(const Duration(seconds: 20), (_) => _load(silent: true));
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  Future<void> _load({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    MyShelter? mine;
    var nearby = _nearby;
    var incoming = _incoming;
    String? error;

    try {
      mine = await widget.supabaseService.fetchMyShelter();
      incoming = mine == null ? const [] : await widget.supabaseService.fetchMyShelterRequests();
      final deviceId = widget.deviceId;
      if (deviceId != null) {
        nearby = await widget.supabaseService.fetchNearbyShelters(deviceId);
      }
    } catch (e) {
      error = 'Could not reach the network. Showing what was last known.';
    }

    if (!mounted) return;
    setState(() {
      _myShelter = mine;
      _nearby = nearby;
      _incoming = incoming;
      _error = error;
      _loading = false;
    });
  }

  Future<void> _guard(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
      await _load(silent: true);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(_friendly(e))),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Postgres exceptions surface as raw strings; a person in a flood
  /// should not be reading "PostgrestException(message: ...)".
  String _friendly(Object error) {
    final text = error.toString();
    if (text.contains('shelter is closed')) return 'That shelter is no longer taking people.';
    if (text.contains('cannot request your own')) return 'That is your own shelter.';
    if (text.contains('not your')) return 'That is not yours to change.';
    return 'Could not complete that — no network. Try again in a moment.';
  }

  Future<void> _offerHome() async {
    final result = await showModalBottomSheet<_ShelterFormResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1A1730),
      builder: (context) => _ShelterForm(existing: _myShelter),
    );
    if (result == null) return;

    await _guard(() async {
      double? lat;
      double? lng;
      try {
        final fix = await _locationService.getCurrentFix();
        lat = fix?.lat;
        lng = fix?.lng;
      } catch (_) {
        lat = null;
      }
      // Re-registering without a fresh fix keeps the position already on
      // record instead of dropping the house into the middle of India.
      lat ??= _myShelter?.lat ?? 20.5937;
      lng ??= _myShelter?.lng ?? 78.9629;

      await widget.supabaseService.registerShelter(
        deviceId: widget.deviceId,
        label: result.label,
        lat: lat,
        lng: lng,
        zone: widget.zone,
        capacity: result.capacity,
        contactNote: result.note,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());

    return RefreshIndicator(
      onRefresh: () => _load(silent: true),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
        children: [
          if (_error != null) ...[
            HintCard(text: _error!),
            const SizedBox(height: 12),
          ],
          _myShelterCard(),
          const SizedBox(height: 20),
          const Text(
            'Shelter near you',
            style: TextStyle(fontFamily: displayFont, fontSize: 20, color: Colors.white, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          const Text(
            'Homes offered by people nearby. Exact addresses stay hidden until the owner accepts your request.',
            style: TextStyle(color: Colors.white54, fontSize: 13, height: 1.35),
          ),
          const SizedBox(height: 12),
          if (widget.deviceId == null)
            const HintCard(text: 'Waiting for this phone to register its position…')
          else if (_nearby.isEmpty)
            const HintCard(text: 'No one nearby has offered space yet.')
          else
            ..._nearby.map(_nearbyTile),
        ],
      ),
    );
  }

  Widget _myShelterCard() {
    final shelter = _myShelter;
    final pending = _incoming.where((r) => r.status == 'pending').toList();

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Your home',
            style: TextStyle(fontFamily: displayFont, fontSize: 20, color: Colors.white, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 6),
          if (shelter == null) ...[
            const Text(
              'If you are somewhere safe and dry, you can offer space to people stuck nearby. '
              'Your address is never shown publicly — only to someone you accept.',
              style: TextStyle(color: Colors.white54, fontSize: 13, height: 1.35),
            ),
            const SizedBox(height: 14),
            ElevatedButton.icon(
              onPressed: _busy ? null : _offerHome,
              icon: const Icon(Icons.add_home_outlined),
              label: const Text('Offer my home as shelter'),
            ),
          ] else ...[
            Text(shelter.label, style: const TextStyle(color: Colors.white, fontSize: 16)),
            const SizedBox(height: 4),
            Text(
              shelter.capacity == null ? 'No stated capacity' : 'Space for about ${shelter.capacity}',
              style: const TextStyle(color: Colors.white54, fontSize: 13),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              children: [
                for (final option in const ['available', 'busy', 'closed'])
                  ChoiceChip(
                    label: Text(switch (option) {
                      'available' => 'Available',
                      'busy' => 'Full',
                      _ => 'Closed',
                    }),
                    selected: shelter.status == option,
                    onSelected: _busy
                        ? null
                        : (_) => _guard(() => widget.supabaseService.setShelterStatus(shelter.id, option)),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            TextButton(onPressed: _busy ? null : _offerHome, child: const Text('Edit details')),
            const Divider(color: Colors.white12, height: 24),
            Text(
              pending.isEmpty ? 'No one is waiting on you right now.' : 'People asking for space',
              style: const TextStyle(color: Colors.white70, fontSize: 14),
            ),
            const SizedBox(height: 8),
            ...pending.map(
              (r) => Card(
                color: Colors.white.withValues(alpha: 0.04),
                margin: const EdgeInsets.only(bottom: 8),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${r.partySize} ${r.partySize == 1 ? 'person' : 'people'}'
                        '${r.requesterDistanceM != null ? ' · about ${r.requesterDistanceM} m away' : ''}',
                        style: const TextStyle(color: Colors.white, fontSize: 15),
                      ),
                      if (r.note != null && r.note!.trim().isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(r.note!, style: const TextStyle(color: Colors.white60, fontSize: 13)),
                      ],
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          ElevatedButton(
                            onPressed: _busy
                                ? null
                                : () => _guard(
                                    () => widget.supabaseService.respondShelterRequest(r.id, approve: true)),
                            child: const Text('Let them in'),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: _busy
                                ? null
                                : () => _guard(
                                    () => widget.supabaseService.respondShelterRequest(r.id, approve: false)),
                            style: OutlinedButton.styleFrom(
                              foregroundColor: Colors.white,
                              side: const BorderSide(color: Colors.white24),
                            ),
                            child: const Text('Not now'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _nearbyTile(CommunityShelter shelter) {
    final status = shelter.myRequestStatus;
    final subtitle = switch (status) {
      'approved' => 'Accepted — exact location is now on your map.',
      'pending' => 'Waiting for a reply…',
      'denied' => 'They could not take you this time.',
      _ => shelter.status == 'busy'
          ? 'Currently full'
          : 'Approximate area shown until they accept',
    };

    return Card(
      color: Colors.white.withValues(alpha: 0.04),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  shelter.exact ? Icons.holiday_village : Icons.blur_circular,
                  color: const Color(0xFF59C46B),
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(shelter.label, style: const TextStyle(color: Colors.white, fontSize: 16)),
                ),
                Text('~${shelter.distanceM} m', style: const TextStyle(color: Colors.white70, fontSize: 13)),
              ],
            ),
            const SizedBox(height: 4),
            Text(subtitle, style: const TextStyle(color: Colors.white54, fontSize: 13)),
            if (shelter.contactNote != null && shelter.contactNote!.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(shelter.contactNote!, style: const TextStyle(color: Colors.white70, fontSize: 13)),
            ],
            const SizedBox(height: 10),
            if (status == 'pending')
              OutlinedButton(
                onPressed: _busy ? null : () => _guard(() => _cancelRequest(shelter.id)),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: const BorderSide(color: Colors.white24),
                ),
                child: const Text('Cancel request'),
              )
            else if (status != 'approved')
              ElevatedButton(
                onPressed: _busy || shelter.status == 'busy' ? null : () => _askFor(shelter),
                child: Text(status == 'denied' ? 'Ask again' : 'Ask for space'),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _cancelRequest(String shelterId) async {
    // The requester's own row id isn't returned by fl_nearby_shelters (it
    // deliberately returns nothing about other people's requests), so look
    // up this user's own pending request through RLS-scoped select.
    final rows = await widget.supabaseService.client
        .from('fl_shelter_requests')
        .select('id')
        .eq('shelter_id', shelterId)
        .eq('status', 'pending')
        .limit(1);
    final list = rows as List;
    if (list.isEmpty) return;
    await widget.supabaseService.cancelShelterRequest((list.first as Map<String, dynamic>)['id'] as String);
  }

  Future<void> _askFor(CommunityShelter shelter) async {
    final result = await showModalBottomSheet<_RequestFormResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF1A1730),
      builder: (context) => const _RequestForm(),
    );
    if (result == null) return;
    await _guard(() => widget.supabaseService.requestShelter(
          shelterId: shelter.id,
          deviceId: widget.deviceId,
          partySize: result.partySize,
          note: result.note,
        ));
  }
}

class _ShelterFormResult {
  const _ShelterFormResult(this.label, this.capacity, this.note);
  final String label;
  final int? capacity;
  final String? note;
}

class _ShelterForm extends StatefulWidget {
  const _ShelterForm({this.existing});
  final MyShelter? existing;

  @override
  State<_ShelterForm> createState() => _ShelterFormState();
}

class _ShelterFormState extends State<_ShelterForm> {
  late final _label = TextEditingController(text: widget.existing?.label ?? '');
  late final _capacity = TextEditingController(text: widget.existing?.capacity?.toString() ?? '');
  late final _note = TextEditingController(text: widget.existing?.contactNote ?? '');

  @override
  void dispose() {
    _label.dispose();
    _capacity.dispose();
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 20, 20, MediaQuery.of(context).viewInsets.bottom + 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Offer your home', style: TextStyle(color: Colors.white, fontSize: 18)),
          const SizedBox(height: 4),
          const Text(
            'Your current position is used as the location. It is only ever shown as a rough '
            'area until you accept someone.',
            style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.3),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _label,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'Name people will see once accepted'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _capacity,
            keyboardType: TextInputType.number,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'How many people can you take? (optional)'),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _note,
            maxLines: 2,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'Anything they should know (optional)'),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(
                    context,
                    _ShelterFormResult(
                      _label.text.trim().isEmpty ? 'A neighbour’s home' : _label.text.trim(),
                      int.tryParse(_capacity.text.trim()),
                      _note.text.trim().isEmpty ? null : _note.text.trim(),
                    ),
                  ),
                  child: const Text('Save'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton(
                onPressed: () => Navigator.pop(context),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: const BorderSide(color: Colors.white24),
                ),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _RequestFormResult {
  const _RequestFormResult(this.partySize, this.note);
  final int partySize;
  final String? note;
}

class _RequestForm extends StatefulWidget {
  const _RequestForm();

  @override
  State<_RequestForm> createState() => _RequestFormState();
}

class _RequestFormState extends State<_RequestForm> {
  int _partySize = 1;
  final _note = TextEditingController();

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 20, 20, MediaQuery.of(context).viewInsets.bottom + 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Ask for space', style: TextStyle(color: Colors.white, fontSize: 18)),
          const SizedBox(height: 4),
          const Text(
            'They will see how many of you there are and roughly how far away you are — not who you are.',
            style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.3),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              const Text('People', style: TextStyle(color: Colors.white70)),
              const Spacer(),
              IconButton(
                onPressed: _partySize > 1 ? () => setState(() => _partySize--) : null,
                icon: const Icon(Icons.remove_circle_outline, color: Colors.white70),
              ),
              Text('$_partySize', style: const TextStyle(color: Colors.white, fontSize: 18)),
              IconButton(
                onPressed: _partySize < 20 ? () => setState(() => _partySize++) : null,
                icon: const Icon(Icons.add_circle_outline, color: Colors.white70),
              ),
            ],
          ),
          TextField(
            controller: _note,
            maxLines: 2,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(labelText: 'Anything urgent? (optional)'),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: ElevatedButton(
                  onPressed: () => Navigator.pop(
                    context,
                    _RequestFormResult(_partySize, _note.text.trim().isEmpty ? null : _note.text.trim()),
                  ),
                  child: const Text('Send request'),
                ),
              ),
              const SizedBox(width: 10),
              OutlinedButton(
                onPressed: () => Navigator.pop(context),
                style: OutlinedButton.styleFrom(
                  foregroundColor: Colors.white,
                  side: const BorderSide(color: Colors.white24),
                ),
                child: const Text('Cancel'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
