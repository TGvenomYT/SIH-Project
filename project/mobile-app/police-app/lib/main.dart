import 'package:flutter/material.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'services/supabase_service.dart';
import 'screens/login_screen.dart';
import 'screens/home_screen.dart';
import 'theme/app_theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await dotenv.load(fileName: 'assets/.env');

  final url = dotenv.env['SUPABASE_URL'];
  final anonKey = dotenv.env['SUPABASE_ANON_KEY'];
  if (url == null || url.isEmpty || anonKey == null || anonKey.isEmpty) {
    runApp(const _ConfigErrorApp());
    return;
  }

  await Supabase.initialize(url: url, publishableKey: anonKey);
  runApp(const PoliceApp());
}

class PoliceApp extends StatelessWidget {
  const PoliceApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'SafeSphere — Responder',
      debugShowCheckedModeBanner: false,
      theme: buildResponderTheme(),
      home: const _AuthGate(),
    );
  }
}

class _AuthGate extends StatefulWidget {
  const _AuthGate();

  @override
  State<_AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<_AuthGate> {
  late final Stream<AuthState> _authStream;
  String? _lastUserId;
  Future<bool>? _profileFuture;

  @override
  void initState() {
    super.initState();
    _authStream = SupabaseService.instance.authStateChanges;
    _lastUserId = SupabaseService.instance.currentUser?.id;
    if (_lastUserId != null) {
      _profileFuture = SupabaseService.instance.hasOfficerProfileWithRetry();
    }
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<AuthState>(
      stream: _authStream,
      builder: (context, snapshot) {
        final session = SupabaseService.instance.currentUser;
        final userId = session?.id;
        // Supabase's auth-state stream also fires on routine token refresh
        // (~hourly), not just real sign-in/out, for the SAME user. Calling
        // hasOfficerProfile() fresh on every event would hand FutureBuilder
        // a new Future each time, which makes it discard its resolved
        // state and flash back to a spinner — tearing down (dispose()) and
        // rebuilding HomeScreen from scratch (losing the selected tab, and
        // re-subscribing realtime/restarting the poll timer) for an event
        // that has nothing to do with the officer's actual session. Only
        // redo the check when the signed-in identity actually changes.
        if (userId != _lastUserId) {
          _lastUserId = userId;
          _profileFuture = userId != null ? SupabaseService.instance.hasOfficerProfileWithRetry() : null;
        }

        if (session == null) return const LoginScreen();
        return FutureBuilder<bool>(
          future: _profileFuture,
          builder: (context, profileSnap) {
            if (!profileSnap.hasData) {
              return const Scaffold(body: Center(child: CircularProgressIndicator()));
            }
            if (profileSnap.data == false) {
              // Auth user exists (e.g. an interrupted signup) but never got
              // an fl_profiles row — every officer-only RPC would 403.
              return LoginScreen(
                incompleteProfileNotice:
                    'Signed in, but your officer profile is incomplete. Sign out and sign up again.',
              );
            }
            return const HomeScreen();
          },
        );
      },
    );
  }
}

class _ConfigErrorApp extends StatelessWidget {
  const _ConfigErrorApp();

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      home: Scaffold(
        body: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Missing SUPABASE_URL / SUPABASE_ANON_KEY.\n'
              'Copy .env.example to assets/.env and fill in the real dev values.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ),
    );
  }
}
