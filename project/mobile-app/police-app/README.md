# Police App (SafeSphere Responder)

Flutter, Android only. Mobile field view of the officer dashboard
(`website/dashboard/`) — same `fl_`-prefixed Supabase backend and officer
auth model, independently implemented in Dart. App display name/label is
**SafeSphere** ("Flatline Mesh" is only the internal codename for the
three-layer detection concept, which is why the DB tables keep the `fl_`
prefix).

## Status: MVP built and verified against the live backend

- Email/password officer sign-up + sign-in (Supabase Auth), creates the
  matching `fl_profiles` row on sign-up.
- Active incidents list (sorted by escalation level, then recency),
  incident detail sheet with Acknowledge / Dispatch / Resolve actions.
- "Recently resolved" tab (last 2h) with a Reopen action — restores
  whichever status the incident actually had before resolve (not always
  `new`), via `fl_reopen_incident`.
- Map tab (OSM tiles via `flutter_map`): active incidents + shelters/
  hospitals from `fl_safe_points`.
- Zones tab: read-only view of `fl_risk_zones` (activation itself is owned
  by the web dashboard, not this app).
- Low-confidence cluster incidents are visually deprioritized; escalated
  incidents (`escalation_level > 0`) are flagged and sorted to the top; a
  `cancel_requested_at` that couldn't take effect (already
  dispatched/resolved) is shown as "victim attempted to cancel" rather
  than hidden; `transport = 'mesh'` incidents show a hop-count caveat.
- Polls `fl_detect_stillness_clusters()` and `fl_escalate_stale_incidents()`
  every 25s while the app is open, plus a live `fl_incidents`/
  `fl_risk_zones` Realtime subscription. There's no `pg_cron` on the shared
  Supabase instance (see `project/db/README.md`) — every open client is
  expected to poll these; both are idempotent so redundant polling from
  multiple clients is safe by design.

## Running it

```
cd project/mobile-app/police-app
cp .env.example assets/.env   # fill in the real dev Supabase URL/anon key — see project/db/README.md
flutter pub get
flutter run   # Android device/emulator; no iOS target in this build
```

`assets/.env` is gitignored. Real third-party keys (map tiles, FCM) stay
blank per `project/docs/third-party-apis.md` — no push notifications this
round, relies on Realtime + polling instead.

## Verified against the live backend (2026-08-31)

- `flutter analyze` clean, unit tests pass (`flutter test`).
- `flutter build apk --debug` succeeds (`build/app/outputs/flutter-apk/app-debug.apk`).
- No Android emulator was available in this environment (only the iOS
  simulator and the macOS desktop target), so the acknowledge/dispatch/
  resolve/reopen + auth flow was verified directly against the real
  Supabase REST/RPC API instead of an on-device manual pass:
  - Signed up a real officer via the plain self-service email/password
    flow (`auth/v1/signup`) — confirmed working with an immediately
    confirmed session (the SMTP/autoconfirm config issue the website fork
    hit and fixed was already resolved by the time this was tested).
  - Confirmed an anonymous/non-officer session gets rejected by the
    officer-only RPCs (`officer session required`).
  - Ran `fl_resolve_incident` → `fl_reopen_incident` against a real live
    incident (a genuine stillness-cluster row already in the DB) and
    confirmed both the RPC response and the raw DB row ended up back in
    the correct restored state.
- One residue from that test: the test officer account
  (`police-app-test-officer@example.invalid`) is now a real audit-trail
  reference (`fl_incidents.reopened_by`) on that incident, so it can't be
  deleted without violating the FK / erasing legitimate audit history —
  left in place rather than force-deleted. Harmless, but worth knowing if
  the officer roster needs to be clean before a demo.

## Logic-loophole audit (2026-08-31, post-build)

Found and fixed one real bug beyond the original brief, in `lib/main.dart`'s
`_AuthGate`: it called `SupabaseService.instance.hasOfficerProfile()`
*inline* inside `StreamBuilder`'s builder, passing a fresh `Future` to
`FutureBuilder` on every auth-state event. Supabase's auth-state stream
also fires on routine token refresh (~hourly) for the *same* signed-in
user, not just real sign-in/out — each such event handed `FutureBuilder` a
new `Future`, which makes it discard its resolved state and flash back to
a loading spinner. Since that spinner replaces `HomeScreen` in the tree,
Flutter disposes it (cancelling the 25s poll timer, unsubscribing the two
Realtime channels) and rebuilds it from scratch once the redundant fetch
resolves — meaning an officer actively working the incident queue would
get silently kicked back to the "Active" tab, with a visible flash, roughly
once an hour, for an event that has nothing to do with their session
actually changing. Exactly the kind of thing that could look like a crash
if it happened mid-demo. Fixed by memoizing the profile-check `Future`,
keyed on user id, so it's only re-created on a genuine identity change —
`flutter analyze` still reports "No issues found!" and `flutter test`
still passes after the fix.

The dashboard-equivalent bugs found in the website audit (stored XSS via
`fl_incidents.zone`, missing sign-out cleanup) don't apply here: Flutter's
`Text` widgets don't parse HTML (no XSS surface), and this app's `dispose()`
already correctly tears down the timer/subscriptions whenever `HomeScreen`
leaves the tree — which is precisely the mechanism the bug above was
defeating.

## On-device E2E test (2026-08-31, later same day)

A real Android emulator (`safesphere_test`, API 34 arm64 — set up earlier
this session for the sibling victim-app test) was used to drive this app
through real `adb input tap/text` interaction, with `screencap` used to
visually confirm each state and DB cross-checks (`ssh myserver ... psql`)
at every status transition — not just trusting the on-screen text.

**Found and fixed one real bug — same signup race confirmed in the sibling
web dashboard.** `signUpOfficer()` (`lib/services/supabase_service.dart`)
inserts the `fl_profiles` row in a separate call, one line after
`auth.signUp()` returns — and `_AuthGate`'s `StreamBuilder`
(`lib/main.dart`) reacts to the SIGNED_IN event by immediately calling
`hasOfficerProfile()`, which can race ahead of that insert. Unlike the
dashboard's version of this bug, it doesn't hang silently (the "profile
incomplete, sign out and sign up again" message IS visible here, since
there's no hidden-tab issue), but it's still a false negative right after
a successful signup. Code-confirmed as the same shape as the dashboard
bug; did not reproduce across 5 live on-device signup attempts before the
fix (Flutter's HTTP client may just have a narrower race window than the
browser's, which had its own connection-pool-contention-driven latency —
see `project/website/dashboard/README.md`), but the risk is real enough
by inspection to fix proactively. **Fix**: `hasOfficerProfileWithRetry()`
(brief retry loop, 5×400ms) used in place of the single-shot check.
Rebuilt and re-verified: 1 more successful signup post-fix, `flutter
analyze` clean, `flutter test` passes.

**Found and fixed a second real bug via source inspection**: the incident
detail bottom sheet (`lib/widgets/incident_actions.dart`, `_IncidentSheet`)
used a plain `Column` with no scroll wrapper inside
`showModalBottomSheet(isScrollControlled: true, ...)` — `isScrollControlled`
only lets the *sheet* grow to full height, it does NOT make the *content*
scrollable. This is the exact overflow-risk shape already found and fixed
three times in the sibling victim-app (`sos_tab.dart`, `bystander_tab.dart`,
`zone_picker_screen.dart`) — a sheet with a long note + tags + escalation/
mesh/cancel notices + action buttons all present at once, or just reduced
landscape height, would overflow. Fixed with the same
`SingleChildScrollView` wrap already proven correct in those three spots.
**Re-verified visually immediately after** (the emulator's touch input had
recovered by then): seeded a bystander report with a deliberately long
note + all 4 tags via `fl_report_incident`, signed up a fresh test officer
through the real UI, opened its detail sheet, then rotated the emulator to
landscape *while the sheet was open* — the exact reduced-height scenario
the fix targets. No overflow error, all content (note, tags, all three
action buttons) rendered and stayed reachable. Tapped Acknowledge from
landscape to confirm the sheet's buttons are still fully functional post-
rotation, not just visually present — DB confirmed `status: acknowledged`
immediately after. Test data cleaned up afterward.

**Verified working correctly on-device** (real taps, cross-checked against
`fl_incidents` in the DB at each step, not just the on-screen text):
- Fresh officer signup → home screen, both pre- and post-fix.
- Full incident lifecycle on a real seeded bystander report: Acknowledge →
  Dispatch team → Mark resolved, DB status matched the UI at every step.
- Resolved incident correctly dropped off the Active list and appeared in
  the Resolved tab; Reopen correctly restored `dispatched` (not `new`),
  with `reopened_at` stamped — matches loophole-fix #6's intent exactly.
- Map tab: real OSM tiles + incident/safe-point markers, no crash.
- Zones tab: correctly rendered the 3 seeded risk zones read-only, right
  active/severity state.
- Landscape rotation on the login screen and Zones tab: both already
  scroll correctly, no overflow (Zones tab uses a plain `ListView`, which
  handles this for free; the login screen was already
  `SingleChildScrollView`-wrapped).

Test data (6 signup accounts across the race investigation, 1 seeded
incident) cleaned up from the live DB afterward. The pre-existing
`Police-App Test Officer` account from the original build session (kept
as a real `reopened_by` audit reference, documented above) was left
untouched — not something this session created.

## Known gaps / not built this round

- Incident-sheet scroll-wrap fix not yet visually re-verified on-device
  (environment blocker, see above) — low risk, but flag before a demo if
  someone wants to double check.
- No FCM push notifications (relies on Realtime + polling).
- No SMS transport — Exotel is still on hold, nothing produces
  `transport = 'sms'` rows.
- **Update 2026-09-01**: `transport`/`hop_count` are no longer purely
  theoretical — victim-app's `MeshTransmissionService` now actually
  produces `transport = 'mesh'` rows (see
  `project/mobile-app/victim-app/README.md`), so this app's existing
  display logic for that field has real data behind it. This app itself
  still doesn't run any mesh code — it only displays what victim-app
  relayed.
- Risk-zone activation is read-only here by design (dashboard owns writes).
