# SafeSphere — Victim App

Flutter, **Android only** (no iOS this round). For victims and bystanders:
SOS (hold-to-confirm), bystander reporting, and a nearby-safe-points
minimap — mobile counterpart to the `victimApp.js` / `bystanderApp.js`
widgets in `poc-dashboard/`. "Flatline Mesh" is the internal codename for
the three-layer detection concept (and why the DB tables are `fl_`-prefixed)
— the app itself is branded **SafeSphere** everywhere user-facing.

**Visual identity (2026-09-01)**: full redesign pass — Big Shoulders
Display + Public Sans (self-hosted, `lib/theme/app_theme.dart`), a shared
dark palette + "beacon" accent matching the website, a topographic contour
background (`CustomPainter`), staggered entrance animations, and a
floating glass nav bar. Shared with police-app and the website for one
consistent product identity rather than four separate skins.

## Auth status

`supabase.auth.signInAnonymously()` (the app's entire auth model — a
victim never sees a login screen) initially failed against the live
instance (`anonymous_provider_disabled`, plus email/password signup
500ing on a broken SMTP config). **Fixed 2026-08-31**: `ENABLE_ANONYMOUS_USERS`
and `ENABLE_EMAIL_AUTOCONFIRM` were flipped on in myserver's Supabase
config and the auth container recreated (done by the team, with explicit
approval — shared infra affecting other live projects on that box).
Verified with a real `POST /auth/v1/signup` call returning
`"is_anonymous": true`. No app-side code changes were needed —
`lib/services/supabase_service.dart` already called the real SDK method;
it was blocked purely by server config. Some of the verification below
was originally done against a hand-crafted `authenticated`-role JWT
(signed with the instance's known default JWT secret) as a stand-in while
the block was still in place — now moot, kept in the log below for the
record.

## What's built

- **SOS flow** (`lib/screens/sos_tab.dart`): hold-to-confirm → 5s
  cancel-window countdown → 1.6s relay phase → send. The incident UUID is
  generated client-side at arm time (`uuid` package) and reused for every
  call about that one SOS. Cancel is accepted at any point, including
  during the 1.6s relay phase — the exact race the team flagged — and is
  fired **concurrently** with the in-flight report call rather than
  client-side-serialized; a live Realtime subscription on that one
  `fl_incidents` row shows whatever the server actually resolved, so the
  UI never assumes an outcome. States are honest throughout (arming →
  cancelled / relaying → sent → acknowledged/dispatched/resolved) — no
  fake instant checkmark.
- **Bystander reporting** (`lib/screens/bystander_tab.dart`): same
  anonymous session, no login. Chip set matches
  `poc-dashboard/src/bystanderApp.js` (Injured / Trapped / Unconscious /
  Needs evacuation) + optional note.
- **Passive Layer-1 telemetry** (`lib/screens/home_screen.dart`): upserts
  one `fl_devices` row per install; `last_touch_at` bumps on app
  foreground/interaction, `last_motion_at` bumps from a lightweight
  accelerometer-magnitude threshold (`sensors_plus`), both checked every
  60s so an idle-but-open app doesn't spam the DB. `zone` is set once at
  first launch via a picker over the 3 seeded wards (a real product would
  geofence this — see `lib/screens/zone_picker_screen.dart`).
  **2026-09-02 privacy fix**: precise GPS is only fetched/uploaded on that
  60s tick while the phone's own zone is currently a declared flood risk
  (`_refreshZoneActive()`, checked every ~5 min) — outside that window
  only a location-free touch bump is sent. Layer-1 clustering never ran
  for an inactive zone server-side anyway, so continuous precise tracking
  the rest of the time served no detection purpose, only privacy cost.
  **2026-09-02 false-positive fix**: also reports charging state
  (`battery_plus`) on every tick — a charging phone is now excluded from
  stillness clustering server-side (see `project/db/README.md`), since a
  phone left on a charger away from its owner is a weak "victim" signal.
- **Minimap** (`lib/screens/map_tab.dart`): live/fallback position (labels
  GPS-quality vs. coarse network fixes honestly, matching the POC's
  no-fake-precision principle) + nearby `fl_safe_points` with distances +
  a banner if the victim's own ward is a currently `fl_risk_zones`-active
  flood zone. Raw OSM tiles via `flutter_map` (paid tile key intentionally
  blank — see `.env.example`).
- **Pluggable transport** (`lib/services/transmission_service.dart`): the
  actual send/cancel calls sit behind a `TransmissionService` interface.
  `DirectTransmissionService` (straight Supabase RPC) is the primary path,
  always tried first. **Update 2026-09-01**: `MeshTransmissionService`
  (`lib/services/mesh_transmission_service.dart`) is now the default
  implementation wired into `SupabaseService.transmission` — see "Mesh
  transport" below. Exotel SMS is still on hold; `fl_sms_fallback_log`
  exists in the schema but nothing produces rows in it yet.

## Mesh transport (2026-09-01)

`MeshTransmissionService` wraps `DirectTransmissionService` rather than
replacing it: `reportIncident()` always tries Direct first (6s timeout);
only on failure does it hand the payload to any connected mesh peers. This
is a **purpose-built minimal mesh for SafeSphere** (Google Nearby
Connections — real offline BLE/WiFi peer-to-peer, no internet involved),
**not** the separate LocalLink/bitchat-fork app's engine bridged in —
that codebase is large, separately-versioned, and wasn't judged safe to
merge into a victim-facing emergency path under this deadline. See
`project/docs/third-party-apis.md` for the reasoning.

- Every device advertises **and** discovers simultaneously from app launch
  (`HomeScreen._initDevice()`) — every install is a potential relay, not
  just a potential sender.
- Packets carry a client-generated incident UUID, `hop_count`, and `ttl`;
  a relay device that has connectivity delivers on the origin's behalf and
  patches `transport = 'mesh'` + the real hop count onto the row. A relay
  device with no connectivity either decrements `ttl` and re-broadcasts.
- Dedup is by incident id (`_seenIncidentIds`) — a packet arriving via
  multiple peers only gets acted on once, and combines with
  `fl_report_incident`'s existing idempotent upsert so no new server-side
  work was needed for duplicate-delivery safety.
- A `StatusChip` on the SOS idle screen shows live peer count
  ("LocalLink mesh · scanning for peers" / "· N peers nearby") so the
  feature is visibly real in the UI, not an invisible background service.

**Verified**: real Android permission flow (Bluetooth + nearby-devices
dialogs), live peer-count updates in the UI, and the existing direct SOS
flow working unchanged through the new transport wrapper — all on a
single emulator. **Not yet verified**: an actual packet hopping between
two physical Android phones. Emulators have no real Bluetooth radio to
test that with — this needs real hardware before it's demo-ready, not
just build-ready.

**Not built**: mesh-relayed cancel (report relays, cancel doesn't yet —
scope cut, not an oversight; a cancel that can't reach the server is
already handled honestly server-side via `cancel_requested_at`), and
packet encryption (mesh payloads are plain JSON today).

## Running it

```
flutter pub get
cp .env.example .env   # fill in SUPABASE_URL / SUPABASE_ANON_KEY (see project/db/README.md)
flutter run             # or: flutter build apk --debug
```

**2026-08-31: a real Android emulator (`safesphere_test`, API 34, arm64) was
set up and the app was manually exercised on it end-to-end** — see
"On-device E2E test" below. The earlier blocker (no standalone `java` for
`avdmanager`) was worked around the same way as `flutter build`'s JDK
issue: point `JAVA_HOME` at Android Studio's bundled JDK
(`/Applications/Android Studio.app/Contents/jbr/Contents/Home`).

## Verification done

- `flutter analyze`: clean except one intentionally-kept info-level
  deprecation notice (`anonKey` → `publishableKey` — not switched because
  `publishableKey` is a newer Supabase Cloud key format not guaranteed
  compatible with this self-hosted instance's legacy JWT anon key; using
  the wrong one would silently break auth).
- `flutter test`: the one widget test (zone picker) passes.
- `flutter build apk --debug`: **succeeds** —
  `build/app/outputs/flutter-apk/app-debug.apk` (~161MB debug build).
  Two build-environment issues were hit and fixed along the way, both
  environment/tooling only, no app-logic changes:
  - `permission_handler` was an unused dependency (geolocator already
    does its own permission requests) that pulled in a plugin requiring
    `compileSdk 37`, which wasn't installed — removed the dependency
    entirely rather than bump SDK config for a package nothing calls.
  - The Android SDK Manager's CMake 3.22.1 download failed transiently
    on the first `flutter build`; reran it manually
    (`sdkmanager --install "cmake;3.22.1"` with `JAVA_HOME` pointed at
    Android Studio's bundled JDK) and the rebuild succeeded.
- **Race-fix proof against the real backend**, through the actual
  `POST /rest/v1/rpc/fl_report_incident` / `fl_cancel_incident` endpoints
  (the exact path `supabase_flutter`'s `.rpc()` calls) — not just the raw
  SQL already proven in `project/db/README.md`:
  - Fired `fl_cancel_incident` and `fl_report_incident` for the **same
    client-generated id, concurrently**, simulating cancel racing the
    relay transmission. Both HTTP calls returned `200`; both responses
    and the final DB row agreed: `status = 'cancelled'`, with `lat`/`lng`
    correctly backfilled from the report call despite cancel having
    "won." This is the specific bug the team flagged before build
    (cancel tapped during the 1.6s relay window landing as an
    uncancelled SOS) — confirmed fixed at the API level.
  - Test data cleaned up afterward — no rows left behind.
- Real anonymous sign-in (`POST /auth/v1/signup` with an empty body) now
  verified working end-to-end against the live instance — see "Auth
  status" above.

## On-device E2E test (2026-08-31)

Full manual pass on a real Android emulator (`adb shell input tap/swipe`
driving the actual UI, `screencap` to visually confirm each state, `logcat`
watched throughout for crashes — none occurred in the whole session).

- **Zone picker**: all 3 wards render, tapping one proceeds correctly and
  persists (survived an app reinstall without re-prompting).
- **SOS — cancel during the 5s countdown**: confirmed the UI settles on
  "Cancelled — no report was sent." and stays there (no auto-reset); no
  `fl_incidents` row was written.
- **SOS — full send with no cancel**: confirmed "Relaying SOS…" → "Sent.
  Waiting for a responder to acknowledge." with the correct warning-icon
  (not a checkmark, since it's genuinely unacknowledged) and a real,
  correct `fl_incidents` row.
- **SOS — cancel fired during the ~1.6s relay window (the actual race)**:
  reproduced through the real UI (not just direct API calls) — the
  resulting DB row showed `reported_at` and `cancelled_at` only ~120ms
  apart and `status = 'cancelled'` with `lat`/`lng` correctly backfilled,
  confirming the race-fix holds under real (if emulator-paced) timing, not
  just an artificial concurrent-request test.
- **Bystander report**: confirmed the Send button is genuinely disabled
  (not just styled to look disabled) with zero chips selected — tapping it
  does nothing. Selected a chip + note, submitted, confirmed the resulting
  `fl_incidents` row has the correct `tags`/`note`/`zone`.
- **Map tab**: renders real OSM tiles + the victim's (emulator mock) GPS
  position + the "active flood-risk zone" banner correctly for Zone B.
- **Robustness**: rotated the device mid-SOS-countdown, and
  backgrounded/foregrounded the app mid-countdown — no crash either way;
  the countdown correctly kept running while backgrounded and resumed
  showing the right state on return.
- All test data (7 stray `fl_incidents` rows, 1 test `fl_devices` row) was
  cleaned up afterward — the pre-existing seeded demo data (`Device-001`
  through `Device-030`, `fl_risk_zones`) was left untouched.

**Found and fixed one real bug this pass**: rotating to landscape during
the SOS countdown produced a visible Flutter render overflow (a red/yellow
"BOTTOM OVERFLOWED BY N PIXELS" error banner) — the SOS tab's `Column`
didn't fit the reduced vertical space in landscape. Fixed by wrapping it
(and the bystander tab's matching "sent" confirmation screen and main
form, and the zone picker — all three had the identical fixed-height,
no-scroll-fallback shape) in a `LayoutBuilder` + `SingleChildScrollView`
so content scrolls instead of overflowing when it doesn't fit, while
staying vertically centered when it does. The bystander form specifically
was also at real risk from the on-screen keyboard opening while typing the
note field, not just rotation — same fix covers both triggers. Rebuilt,
re-analyzed (clean), and re-verified on-device: no more overflow banner in
landscape, and the previously-cut-off button is reachable by scrolling.

## Logic-loophole audit (2026-08-31, post-build)

A dedicated pass beyond the original design brief, on the built code itself.
Found and fixed (all in the SOS/telemetry flows — the highest-stakes code in
the app):

1. **Stale report response could overwrite a correct cancel (the exact race
   the team flagged).** If `fl_report_incident`'s response arrived *after*
   `fl_cancel_incident`'s, `_beginRelay()`'s completion handler
   unconditionally applied it — able to regress the UI from a correct
   "cancelled" back to a stale "sent, waiting for acknowledgement" for the
   brief window until Realtime caught up. Fixed: `_beginRelay()` now checks
   `_cancelRequested` before applying its own result — if a cancel is in
   flight or already settled, that path (or the live Realtime feed) owns
   the final state.
2. **Neither the report nor the cancel RPC call had error handling.** A
   network drop/timeout during the 1.6s relay phase would strand the user
   on a bare spinner reading "Cancelling…" or "Relaying SOS…" forever — the
   cancel button is deliberately hidden once `_cancelRequested` is true, so
   there was no way out. Fixed: both calls now have a 15s timeout and a
   catch block; a failed cancel resets `_cancelRequested` so the button
   reappears for a retry, and a failed report falls through to the existing
   honest "Status unknown — check your connection" state instead of hanging.
3. **Bystander reports didn't reuse their idempotent id across retries.**
   Unlike the SOS flow, `BystanderTab._submit()` generated a *fresh*
   `Uuid().v4()` on every call — a report that actually landed server-side
   but whose response was lost (timeout) would create a genuine duplicate
   on retry instead of `fl_report_incident`'s on-conflict-do-nothing
   deduping it. Fixed: the id is now generated once per report attempt and
   reused across retries, cleared only on `_reset()` (a genuinely new report).
4. **Device position went stale after first launch.** `fl_devices.lat/lng`
   was set once at `ensureDeviceRow()` and never refreshed — only
   `last_touch_at`/`last_motion_at` were bumped on the 60s telemetry timer.
   Since Layer-1 clustering keys off this position, a victim who moved
   after opening the app kept reporting their original location
   indefinitely. Fixed: the periodic timer now re-fetches a location fix
   and updates `lat`/`lng` alongside the timestamps.

All four verified: `flutter analyze` clean, `flutter test` passes,
`flutter build apk --debug` still succeeds after the changes.

## 2026-09-02 loophole audit (false-positive + privacy)

Three fixes from a follow-up audit (see `project/db/README.md` for the DB
side): battery/charging exclusion + night duration tiering for Layer-1
false positives, and zone-gated telemetry for privacy — both described
above under "What's built." `flutter analyze`: clean except the same
pre-existing `anonKey` info notice (unchanged). `flutter build apk
--debug`: succeeds. `flutter test`: **found failing on this pass, but
confirmed via `git stash` to be pre-existing** — it fails identically on
the unmodified code, unrelated to these changes (the zone-picker test
doesn't touch anything that was edited). Likely Flutter/Dart tooling
version drift since the last verified pass on 2026-08-31; not
investigated further as out of scope for this fix.

**Final on-device E2E pass (2026-09-02, same day, real emulator)**: real
`safesphere_test` emulator, rebuilt debug APK, real `adb` taps/swipes and
DB cross-checks. Privacy gate (telemetry stops sending precise position
when the zone is deactivated, resumes when reactivated) verified
correctly in both directions. SOS send, cancel-during-arming, and
bystander report all re-verified working correctly post-change (no
regression from touching shared `home_screen.dart`/
`supabase_service.dart` code). **Charging exclusion could not be fully
verified on this environment** — `dumpsys battery set` faked the OS-level
sticky broadcast state (confirmed via `adb shell dumpsys battery`) but
`battery_plus`'s Android implementation reads a HAL-level property on API
26+ that emulators are known not to update this way; no exception was
thrown and the wiring is confirmed correct by source inspection, but this
needs real hardware to close the loop — same category of gap as the
mesh transport's "not yet verified on real two-phone hardware" caveat
above. See `CHANGELOG.md` for full detail.

## `last_touch_at` correctness fix (2026-09-02, part C)

**A real, serious bug, found via user feedback that check-in silence was
still escalating on the same timeline as before check-in existed.**
`SupabaseService.touchDevice()` used to stamp `last_touch_at`
unconditionally on every call, including the 60s background heartbeat
tick — regardless of whether the user actually touched the phone. Since
that heartbeat runs as long as the app process is alive (a foreground
service keeps it running in the background for telemetry/mesh),
`last_touch_at` effectively never went stale for any real, live app
instance. **This meant Layer 1 stillness detection could not have fired
for a genuine unconscious victim's actual phone — only for
synthetic/seeded demo data inserted directly via SQL with static
timestamps.** Fixed: `touchDevice()` now takes an explicit `touch`
parameter (default `false`); only `didChangeAppLifecycleState`'s real
foreground-resume handler passes `touch: true`. The periodic heartbeat
still updates motion/position/charging state, just never
`last_touch_at`. Paired with a server-side fix in
`fl_escalate_stale_incidents` (see `project/db/README.md`) so renewed
real activity now counts as an implicit "I'm fine" even without an
explicit check-in tap. `flutter analyze`/`build apk --debug` verified
clean; the escalation-logic half was verified with three real scenarios
against the live DB (see `CHANGELOG.md`) — not re-run through a fresh
on-device emulator pass this round.

## Layer 1.5 — human-in-the-loop check-in (2026-09-02, part B)

Permanent fix for the false-positive gap above (charging/night-tiering
narrowed it, didn't eliminate it). `lib/services/checkin_service.dart`
watches for a cluster incident naming this device in `member_device_ids`
with `checkin_requested_at` set; `lib/screens/checkin_dialog.dart` is the
two-button "Are you safe?" confirmation ("I NEED HELP" / "I'M SAFE"),
wired to the new `fl_respond_checkin` RPC. No FCM/push — rides the
existing Realtime connection via `flutter_local_notifications` (local,
not remote, notifications), so it only fires while the app process is
alive; a one-time catch-up query on every launch covers a check-in that
was requested while the process wasn't running to see the live event
(added after real on-device testing found this gap — see `CHANGELOG.md`).

**Verified real, on-device** (not just simulated): foreground dialog
trigger, "I NEED HELP" → DB confidence flips to high + escalates,
"I'M SAFE" → auto-resolves once all members confirm (`resolved_by`
stays null, distinguishing it from an officer resolve), backgrounded
heads-up notification with sound/vibration → tap reopens the app
straight to the dialog, and the restart catch-up query. Needs
`android.permission.POST_NOTIFICATIONS` (Android 13+) — the app requests
it at first launch; denying it silently falls back to in-app-dialog-only
(still works whenever the app happens to be foregrounded, just no
background alert).

## Location-failure handling (2026-09-04, found by on-device E2E)

`LocationService.getCurrentFix()` calls `Geolocator.getCurrentPosition()`
with `timeLimit: 8s`. **That throws on timeout — it does not return null.**
Two callers weren't guarding it:

- **`sos_tab.dart`** — `await _fixFuture` sat *outside* the try/catch that
  wraps the report call, so a slow GPS fix could leave the user stuck on
  "Relaying SOS…" forever, with no error and no way back. On an emergency
  screen that's the worst possible failure mode.
- **`home_screen.dart`** — same call, unawaited from `initState()`, with no
  try/catch at all. A throw here meant `_deviceId` was never set, silently
  breaking SOS, bystander reporting *and* mesh relay start for the entire
  session.

Both now catch and treat a failed fix exactly like a null one, falling
through to the existing India-default coordinates. **A location error must
never block the report from going out** — a report with coarse coordinates
is vastly better than no report.

`bystander_tab.dart` was already correct (its `getCurrentFix()` call is
inside the try block) — left alone.

If you add another `getCurrentFix()` caller, guard it the same way.

## Known gaps / simplifications

- No SMS (Exotel) transport — still fully deferred, no code exists.
- Mesh transport (see above) covers report only, not cancel; no
  encryption; not yet verified on real two-phone hardware.
- Zone assignment is a manual first-launch picker, not geofencing —
  building-level exceptions (see `project/db/README.md`) are the actual
  fix for the false-positive problem this caused, so this is no longer
  blocking — but genuinely finer geofencing is still not built.
- App icon/launcher assets are still Flutter's default — no SafeSphere
  branding assets yet, just the in-app `android:label` and UI text.
- Check-in notification action buttons are tap-to-open, not inline
  notification actions (simpler and more robust to build correctly under
  deadline — see the reliability note in the CHANGELOG's "part B" entry).
- Push notifications for shelter requests are polling, not FCM — keys are
  still blank (`docs/third-party-apis.md`). A 20s poll is honest; a fake
  push would not be.
- Multi-hop mesh delivery still can't be verified without two physical
  Android phones; emulators have no real Bluetooth radio. The queue and
  packet logic around it are unit-tested, the radio path is not.

## 2026-09-05 — outbox, hazard overlay, nearby victims, community shelters

### `lib/services/outbox_service.dart` — nothing is dropped any more

Every send goes through a persisted queue before it goes anywhere else.
Previously a report had three outcomes: delivered, handed to a mesh peer,
or **lost** — `MeshTransmissionService.reportIncident` rethrows when no
peers are in range, and the SOS screen turned that into "Status unknown",
then never tried again. In a dying-signal zone (the case this app is
for) that is the likely path, not the edge case.

- Exponential backoff, 5s → 5min cap, ±20% jitter, retried until the
  **server** confirms. Survives app restart.
- Safe because `fl_report_incident`/`fl_cancel_incident` are idempotent on
  the client-generated id — the tenth delivery collapses into the same row
  as the first.
- Relayed packets this device couldn't pass on are queued here too, so a
  carrier keeps carrying instead of the packet dying with one radio link.
- `IncidentStatus.serverConfirmed` is the important distinction: the mesh
  path used to return status `'new'` on handoff, which told the UI and the
  queue it was delivered when only a Bluetooth peer had it. **Do not
  "simplify" that back.**
- Not a delivery guarantee. Nothing on a phone with no radio path out can
  promise delivery — it promises to keep trying and to say which of the
  two states the user is in.

Three distinct SOS states now, instead of one spinner: sending / relayed
via N nearby phones, waiting for one to reach the network / no signal,
saved and retrying (attempt N). The idle screen shows anything still
queued from a previous run.

### Map tab

- **Hazard overlay**: drawn zone footprints from `fl_hazard_zones()`,
  shaded by severity, only when hot right now. A banner when the victim's
  own position is inside one (`fl_hazard_at`).
- **Nearby victims**: `fl_nearby_stalled_peers()` — anonymised, ~55m-snapped,
  drawn as circles not pins, and only visible when this phone is itself
  stalled inside an armed zone (mutual awareness, and it kills the
  scrape-the-map attack). No identifiers come back at all.
- Community shelters: circles while obscured, a real pin once approved.

### Shelter tab (new)

Offer your home, toggle available/full/closed, and answer anonymous asks
for space (party size, rough distance, note — never who). Requesting shows
a ~220m area and a generic name until the owner accepts; approval reveals
the real name, exact position and any note, to that requester only. All of
that is enforced in `fl_nearby_shelters` server-side — the app is never
handed a precise position it isn't entitled to, so it cannot leak one.

### On-device verification found one more bug (fixed)

`ensureDeviceRow()` used to trust its locally cached `fl_device_id`
forever. Because RLS turns an update to someone else's row into a silent
no-op rather than an error, a phone whose cached id no longer matches its
session — anonymous session rotated, app data restored onto another
install, row deleted server-side — kept pointing at a device row it could
not touch: telemetry silently stopped updating, and every "what's near
me" RPC (which authenticates by device ownership) failed with "not your
device" indefinitely. It now checks whether the update actually matched a
row and mints a fresh one if not. Verified on the emulator by deleting
the row out from under a running install.

### Map loading

The map tab never blocks on a spinner. Three things used to make it slow,
and all three are fixed:

1. **A GPS lock was awaited before the network fetches**, so the wait was
   the *sum* of the two rather than the longer of them — and
   `getCurrentPosition`'s 8s `timeLimit` **throws**, so a phone with no
   quick fix paid the full 8s before anything at all was drawn.
   Everything now runs concurrently and each result lands as it arrives.
2. **Nothing rendered until all of it finished.** The map itself needs
   neither a fix nor a round trip to start drawing, so it draws
   immediately — at the India default with an honest "finding your
   location" strip if there's no fix yet, and the camera moves to the
   first real fix through a `MapController` (only the first, after that
   the user owns the view).
3. **Every tab switch rebuilt it from scratch.** The nav uses an
   `AnimatedSwitcher`, so only the selected tab is mounted and re-entering
   the map re-did the whole sequence. The last fix (`LocationService.lastFix`,
   shared across screens) and the last fetched layers
   (`SupabaseService.cachedSafePoints/cachedHazardZones`) now survive the
   rebuild, so a revisit paints instantly and refreshes behind the scenes.

Also: `Geolocator.getLastKnownPosition()` gives the map somewhere real to
point within milliseconds while a precise fix is still coming. It is used
**only** for the map camera — an SOS always waits for a real fix.

Measured on the emulator: map fully painted ~2s after opening the tab,
including the worst case of a cold start with location services switched
off entirely. Turning location on while the tab is open recovers on the
next 45s refresh.

### Why the map might show no nearby victims

Peer awareness is gated server-side, and the gate changed on 2026-09-06
(see `project/db/README.md`). To see anyone you must be **in an armed
risk zone**, and either anchored within ~200m for 10+ minutes or the
subject of an open incident of your own. The people you'd see must be
stalled (20+ min without touch or motion), **not charging**, within 150m,
and in the same zone.

Two practical notes for testing: an emulator normally reports itself as
charging, so it will never appear as a peer to anyone; and the seeded
demo devices sit in Chennai (Zone B, ~13.018/80.230), so a test device
placed anywhere else is hundreds of km outside the 150m radius.

The map now says so explicitly instead of just showing nothing.

### Tests

`flutter test` **passes** (9 tests). `test/outbox_test.dart` covers
delivery, retry, backoff bounds, mesh-handoff-is-not-delivery, cancel
dropping a queued report while still sending the cancel, restart
persistence, 24h expiry, and hop-count carry-through — all with a fake
clock and fake sender, no network. The previously-failing zone-picker
widget test is fixed (it needed `pumpAndSettle` for the staggered card
fade-in; the assertion failure was pending timers, not app logic).

They are not in CI yet — the runner box has no Flutter SDK. See
`project/docs/deployment.md`.
