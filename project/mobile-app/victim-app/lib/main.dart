import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'services/supabase_service.dart';
import 'screens/zone_picker_screen.dart';
import 'screens/home_screen.dart';
import 'theme/app_theme.dart';

const _zoneKey = 'fl_zone';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await dotenv.load(fileName: '.env');

  await Supabase.initialize(
    url: dotenv.env['SUPABASE_URL']!,
    // Same value, current parameter name: `anonKey` is deprecated and
    // resolves to exactly this (`publishableKey ?? anonKey!`). police-app
    // already uses it; this stops the two apps drifting on the same call.
    publishableKey: dotenv.env['SUPABASE_ANON_KEY']!,
  );

  final supabaseService = SupabaseService();

  // Nothing before runApp() may depend on the network being up.
  //
  // This app exists precisely for the moment connectivity is bad, so a
  // failed anonymous sign-in must never stop the UI from starting. It used
  // to: `await ensureSignedIn()` was unguarded, so an unreachable backend
  // threw out of main(), runApp() was never called, and the user saw a
  // blank screen and a dead app rather than an error they could act on.
  // Sign-in is re-attempted lazily by the operations that actually need a
  // session (see SupabaseService.uid callers).
  try {
    await supabaseService.ensureSignedIn().timeout(const Duration(seconds: 8));
  } catch (e) {
    debugPrint('startup: anonymous sign-in unavailable, starting offline: $e');
  }

  // Anything left undelivered from a previous run gets picked up here.
  // outbox.load() is local storage, but the retry timer it starts is not,
  // so this is guarded for the same reason.
  try {
    await supabaseService.startOutbox().timeout(const Duration(seconds: 8));
  } catch (e) {
    debugPrint('startup: outbox failed to start, continuing: $e');
  }

  final prefs = await SharedPreferences.getInstance();
  final savedZone = prefs.getString(_zoneKey);

  runApp(FlatlineMeshApp(supabaseService: supabaseService, initialZone: savedZone));
}

class FlatlineMeshApp extends StatefulWidget {
  final SupabaseService supabaseService;
  final String? initialZone;
  const FlatlineMeshApp({super.key, required this.supabaseService, required this.initialZone});

  @override
  State<FlatlineMeshApp> createState() => _FlatlineMeshAppState();
}

class _FlatlineMeshAppState extends State<FlatlineMeshApp> {
  String? _zone;

  @override
  void initState() {
    super.initState();
    _zone = widget.initialZone;
  }

  Future<void> _onZoneChosen(String zone) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_zoneKey, zone);
    setState(() => _zone = zone);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SafeSphere',
      debugShowCheckedModeBanner: false,
      theme: buildSafeSphereTheme(),
      home: _zone == null
          ? ZonePickerScreen(onChosen: _onZoneChosen)
          : HomeScreen(supabaseService: widget.supabaseService, zone: _zone!),
    );
  }
}
