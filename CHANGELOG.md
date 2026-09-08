# Changelog

All notable changes to SafeSphere (internal codename "Flatline Mesh"), a
three-layer flood-victim-detection system for SIH 2026. Dates are session
dates, not always 1:1 with commit timestamps — several work sessions were
committed together in one batch (noted where relevant). Commit hashes refer
to `main` in this repo.

## [Unreleased] — 2026-09-07/08: the published APKs were unusable, four separate ways

Nothing in this entry is a feature. Every item is a way the apps were
broken *for the people downloading them* while working perfectly on the
machine that built them — which is the whole reason they survived so long.
From 2026-09-04 until 2026-09-08, at least one of the two published APKs
was unusable for anyone off the team's tailnet.

### Fixed — the officer app had no INTERNET permission (`e7cff0c`, user-reported)
`police-app/android/app/src/main/AndroidManifest.xml` never declared
`android.permission.INTERNET` — not since the app was scaffolded. Android
denies such an app the network sandbox outright, so every lookup died with

    Failed host lookup: 'safesphere.me'
    (OS Error: No address associated with hostname, errno = 7)

and officer signup could never reach `/auth/v1/signup`. The message reads
like DNS or a dead backend and is neither; the backend was healthy
throughout. **In a release Flutter build, `errno = 7` means the permission,
not the network.**

It stayed hidden because Flutter *generates* `debug/` and `profile/`
manifests that inject INTERNET for you — `flutter run` always worked, and
only the release build was offline. `victim-app` declared it in its own
main manifest and was unaffected, which is the tell when exactly one of two
sibling apps fails. INTERNET is the only permission Flutter injects this
way, so that bounds the class: it was checked, and there is no second one
hiding.

### Fixed — the two apps read their env from different paths (`eb16849`)
`victim-app` loads `.env` from the project root; `police-app` loads
**`assets/.env`**. Both are gitignored. When the backend URL was corrected
on 2026-09-05 only the root file was edited, so the officer app kept
`http://100.100.35.38:8005` — myserver's Tailscale address, unreachable
from any judge's phone. Never verify a shipped URL by reading the source
tree; read what is bundled inside the built APK.

### Fixed — victim-app died before `runApp()` when the backend was unreachable (`5f58557`)
`main()` awaited `signInAnonymously()` unguarded, so an unreachable backend
threw out of `main()` and no UI was ever built — a blank screen rather than
an error. `ensureSignedIn()` and `startOutbox()` are now guarded and
time-bounded, and the callers that need a session obtain one themselves, so
the app self-heals when signal returns. Nothing before `runApp()` may
depend on the network; keep it that way.

### Fixed — Cloudflare served the stale APK after a correct deploy (`7045f9f`)
Uploading the new binary and running the deploy is not enough: the edge had
the old APK cached (`max-age=14400`), so the site handed out the old build
while the origin served the new one. There is no Cloudflare API token on
either machine to purge with, so the download links carry `?v=YYYYMMDD` —
Cloudflare keys its cache on the full URL, making a bumped token a fresh
key. Bump it on every republish.

### Added — `project/mobile-app/verify-apk.sh` (`fdaa1cf`, `6645f02`)
A preflight that reads the *built artifact* rather than the source: it
refuses an APK whose bundled `SUPABASE_URL` is missing, private, tailnet or
not the public host; one with no INTERNET permission; and one of debug size
(~4x release — the APKs published on 2026-09-04 were 226MB and 193MB debug
builds). Each check was confirmed against a real APK that shipped broken,
including the no-INTERNET one.

### Verified end-to-end against production (2026-09-08)
Through the real HTTPS endpoints, not `psql`, after re-downloading the
APKs from the public URL rather than trusting the upload:

- Both published APKs: correct bundled URL, INTERNET present, release-sized.
- Officer path — signup → session → `fl_profiles` insert (`role=officer`) →
  incidents visible (10, where an unauthenticated key sees 0) → an
  officer-gated RPC returns 200.
- Victim path — anonymous sign-in → `fl_report_incident` → row created
  `status=new`, `confidence=high`, `transport=direct`.
- RLS: an unauthenticated anon key reads nothing from `fl_profiles`,
  `fl_incidents`, `fl_devices`, `fl_shelter_requests`,
  `fl_incident_checkins` or `fl_community_shelters`; only the 3 public
  `fl_risk_zones` rows.
- Schema drift: all 36 `fl_` functions in production match this branch's
  SQL body-for-body, all 4 migrations are applied, and all 24 RPC call
  sites in the apps and dashboard match a real function signature.
- Test artifacts created by that pass (one incident, one officer, one
  anonymous user) were deleted; the incident count is back to its
  pre-test value.

## [Unreleased] — 2026-09-06: CWC river gauges arm Layer 1

Stillness detection becomes a standby layer. `fl_risk_zones.active` — the
switch that decides whether clustering runs in a ward at all — used to be
flipped by hand, which made the whole false-positive story depend on an
officer remembering. It can now be driven by the Central Water
Commission's live flood-forecast feed.

### Added
- **`project/services/cwc-gauge-crawler/`** — stdlib-only Python, deployed
  on myserver as `safesphere-cwc-crawler` (`--restart unless-stopped`, so
  unlike the Actions runner it survives a reboot). Polls
  `ffs.india-water.gov.in` every 15 minutes; the feed is public,
  unauthenticated, and `robots.txt` permits it. 140 stations were at or
  above warning level on first run.
- **Schema**: `fl_flood_gauges`, `fl_gauge_readings` (append-only),
  `fl_zone_gauges` (which gauge governs which ward, arming at WARNING or
  DANGER), and `armed_source`/`auto_armed_at`/`gauge_status_at` on
  `fl_risk_zones`. All policy lives in SQL — `fl_apply_gauge_arming` — so
  it can be read and tested without redeploying a scraper.
- **Dashboard**: live gauge status per zone row, a gauge picker, and an
  "armed by CWC gauge" / "armed by officer" badge.

### The refusals, each verified in a rolled-back transaction
A machine may only ever stand down what it armed itself: a ward an officer
armed stays armed even after its gauge goes normal. Nothing is disarmed on
stale or missing data — a feed that goes quiet leaves everything as it was,
because "CWC is down so we stopped looking for victims" is not an
acceptable failure mode. And stand-down is late: six unbroken hours of
normal readings, since a falling river does not mean dry streets or that
anyone trapped has got out.

### Honest limits
This does **not** make false positives zero. It removes the class where a
ward that isn't flooding at all raises a cluster. Inside a genuinely
flooding ward, sleeping households, hotels and hospitals still exist —
check-in, zone exceptions, night tiering and density flagging remain the
answer there. CWC's ~200 river-gauge forecast stations also miss urban
drain flooding, so the manual switch stays and is never overridden.

### Also fixed — the test harness had been lying
Two "test artifacts" earlier in this work (a shelter approval that
reported success but stayed pending; a gauge mapping that returned a row
but never existed) had one real cause: piping `curl` straight into a
parser inside `$( )`. The parser exits, the connection is torn down, and
PostgREST rolls the transaction back *after* emitting the response. Both
suites now capture the response into a variable first. Worth remembering
before blaming flakiness.

## [Unreleased] — 2026-09-05: hazard overlay, community shelters, durable outbox, density + ghost handling

Six of the eight features ideated on the morning of 2026-09-05 were built;
two were deferred for reasons that are environmental, not design (see
**Deferred** below). Two of the six were deliberately built differently
from the way they were specified — both cases where implementing the
written idea literally would have made the system less safe, spelled out
under each heading.

### Added — Asynchronous mesh relay, completed (victim-app)
`lib/services/outbox_service.dart`: a durable, persisted store-and-forward
queue in front of every send. Before it, a report had three outcomes —
delivered directly, handed to a connected mesh peer, or **lost**:
`MeshTransmissionService.reportIncident` rethrew when no peers were in
range, and the SOS screen turned that into "Status unknown — check your
connection" while the phone sat on a perfectly good SOS it never retried.
That is the dying-connection-zone case, which is the case this app exists
for.

- Retries on exponential backoff (5s → 5min cap, ±20% jitter) until the
  **server** confirms, surviving app restarts (SharedPreferences).
- A packet this device relayed but couldn't deliver is now kept and
  retried here too, instead of dying with the radio link it arrived on.
- Mesh TTL raised 5 → 7 hops, matching the specified design.
- `IncidentStatus.serverConfirmed` distinguishes "peers have it" from
  "the server has it". The mesh path used to return status `'new'` for a
  handoff, which told both the UI and the queue the report was delivered
  — the exact fake-checkmark this product refuses to draw. The SOS screen
  now shows three distinct honest states (sending / relayed via N nearby
  phones / no signal, queued and retrying, attempt N).
- Bystander reports go through the same queue, with a "Saved — no signal
  yet" state instead of an error that might send a reporter back into
  danger to re-send.
- 8 unit tests in `test/outbox_test.dart` (fake clock + fake sender, no
  network): delivery, retry, backoff bounds, mesh-handoff-is-not-delivery,
  cancel-drops-queued-report, restart persistence, 24h expiry, hop-count
  carry-through. Also fixed a pre-existing failing widget test (pending
  timers from the staggered card fade-in).

### Added — Dynamic hazard overlay (schema + dashboard + victim app)
`fl_risk_zones` gains `geojson` (Polygon/MultiPolygon footprint) plus an
optional daily IST window. Officers draw a footprint by clicking the map
(hand-rolled, no Leaflet.draw dependency); both maps render it, dashed and
faint outside its window. Incidents inside a currently-hot footprint get a
badge and sort above equally-escalated incidents elsewhere — the
prioritisation this was asked for.

Point-in-polygon is ray-casting in plain plpgsql (`fl_point_in_geojson`),
not PostGIS: the extension is available on this box but installing it
touches a Postgres instance shared with three other live projects, which
is not a trade worth making on deadline night for one containment test.
One implementation, in SQL, consumed by both clients through
`fl_hazard_zones()` / `fl_hazard_at()` / `fl_open_incident_hazards()`.

**Built differently on purpose:** the window scopes the *overlay*, never
Layer-1 arming. An officer setting "23:00–06:00" to mean "highlight the
night flood window" has no reason to expect it also blinds victim
detection at noon.

### Added — Victim-to-victim sync (schema + victim app)
`fl_nearby_stalled_peers()` shows anonymised neighbours stuck within
~150m, drawn as circles (never pins — a pin claims precision the server
deliberately withheld).

**Built differently on purpose:** the obvious shape — an RPC taking a
lat/lng from the client — is a location oracle for anyone holding the
public anon key, the same class of hole as the `fl_profiles` leak fixed
2026-09-04 and worse in consequence. Every lookup is anchored
server-side instead: the caller passes only their own device id,
ownership is checked against `auth.uid()`, and the search origin is that
device's own stored position. It is also mutual — you see peers only if
you are yourself stalled in an armed zone — which additionally means the
cheapest attack (spin up an anonymous session and query) returns nothing.
Coordinates come back snapped to a ~55m grid, distances bucketed to 25m,
and no identifiers at all.

### Added — Community shelters (schema + victim app + dashboard)
`fl_community_shelters` + `fl_shelter_requests`, kept separate from
`fl_safe_points` because those are authority-placed public infrastructure
and these are private homes. Residents register their home, toggle
available/full/closed, and receive anonymous asks for space (party size,
rough distance, note — never who). Approval is what discloses the exact
address, and only to that requester; until then everyone else sees
"Community shelter" at a ~220m-snapped position. Approving up to capacity
flips the shelter to full automatically. New Shelter tab in the victim app;
officers get a read-only coordination panel and map pins.

In-app polling, not push: FCM keys are still blank (see
`docs/third-party-apis.md`), and a fake push notification would be worse
than an honest 20s poll.

### Changed — Public density filtering (schema)
Clusters of ≥20 stalled devices inside one 150m neighbourhood are marked
`density_flagged` and routed through the existing check-in gate as
low-confidence.

**Built differently on purpose:** the idea as written was to *suppress*
still-detection in dense areas. Implemented literally that would blind the
system to the single most important case it exists for — a flooded
apartment block, school or relief queue, which from device signals alone
looks identical to a crowded bus stand. Suppression there is not noise
reduction, it is deleting a mass-casualty event. Density is therefore
treated as an ambiguity signal, exactly as marked buildings already are:
still raised, still visible, but the humans inside are asked "are you
safe?" before anyone is dispatched, and the existing escalation timeout
still catches silence.

### Added — Ghost record cleanup / Pulse-Verify (schema + dashboard)
`fl_devices.archived_at` + `fl_archive_ghost_devices()`: a device with no
heartbeat for 4h stops feeding Layer-1 clustering. Two deliberate
constraints — the heartbeat is `updated_at`, **not** `last_touch_at`
(which only moves on real human interaction, so archiving on it would
delete precisely the unconscious victims this system exists to find), and
a device tied to an open incident is never archived. Any real update from
the device un-archives it automatically.

Officer-triggered from a "Device hygiene" panel rather than folded into
the 25s background poll: archiving changes what Layer 1 can see, and doing
that silently on a timer would quietly drop seeded devices mid-demo with
no visible cause. It found 8 real ghosts in the live DB on first run,
including the two leftover Android-emulator rows still carrying Mountain
View coordinates from the 2026-09-04 incident.

### Fixed — nobody could ever see nearby victims (user-reported)
The peer gate shipped a day earlier required the *caller* to be stalled —
20 minutes with no touch and no motion — before showing them anyone. Two
measurements against three stalled devices 20–60m away: a real awake
victim saw **0**; the same account, after one PATCH writing its own
`last_touch_at`/`last_motion_at` (ordinary columns its owner may update),
saw **14**. It blocked every genuine user and stopped no attacker.

Replaced with presence rather than stillness: you may see stalled
neighbours if your device has been anchored within ~200m for 10+ minutes,
or if you are yourself the subject of an open incident — so a victim who
has just pressed SOS sees who else is stranded immediately. The anchor is
maintained solely by a trigger that recomputes it from real movement and
discards client writes, so unlike the timestamps it replaces, a device
cannot assert presence, only demonstrate it. Verified: a client writing
`anchor_since = now() - 99 minutes` still reads an anchor age of 0 and
still sees nothing. Residual scraping risk documented in
`project/db/README.md` rather than papered over. The map also now states
when it found nobody, instead of looking broken.

### Fixed — the map tab was slow to load (user-reported)
Three causes, one of them introduced by this same day's work:
- The rewrite above had made the load path **sequential** — `await` a GPS
  fix, *then* fetch the layers — where it used to be one `Future.wait`.
  Since `getCurrentPosition`'s 8s `timeLimit` throws rather than returning
  null, a phone without a quick fix paid the full 8s and only then started
  the network round trips. Restored to fully concurrent, with each result
  applied as it arrives.
- **Nothing rendered until everything finished.** The map needs neither a
  fix nor a round trip to start drawing; it now draws immediately (India
  default plus an honest "finding your location" strip) and the camera
  moves to the first real fix via a `MapController`.
- **Every tab switch rebuilt the map from scratch** — the nav mounts only
  the selected tab — so re-entering repeated the whole sequence. The last
  fix and last fetched layers now survive on the long-lived service and
  location helper, so a revisit paints instantly and refreshes behind it.
Also added `getLastKnownPosition()` for an instant camera target (map
only; an SOS still waits for a real fix) and a retry so a location service
switched on after the screen opens is picked up on the next refresh.
Verified on the emulator: painted ~2s after opening the tab even on a cold
start with location switched off.

### Fixed — a stale cached device id could strand a phone permanently
`ensureDeviceRow()` trusted its cached `fl_device_id` forever. RLS makes
an update to a row this session doesn't own a silent no-op, not an error,
so a phone whose cached id stopped matching its session kept pointing at a
row it couldn't touch: telemetry silently stopped, and every
ownership-authenticated RPC failed with "not your device" for good. Now
verified per update, with a fresh row minted when the cached one is
stale. Found by running the app on a real emulator against the public
API, not by any test.

### Verified
- On a real Android emulator against **safesphere.me**: shelter tab
  renders, offering a home writes the right row (label/zone/position/note),
  the availability chips appear, the hazard banner reads the live zone,
  and recovery from a deleted device row was proved by deleting it
  mid-session.
- 30/30 live assertions against safesphere.me on the victim path
  (anonymous sessions, real HTTP, obscured-then-revealed coordinates,
  every ownership guard) and 12/12 on the officer path (footprint save,
  window on/off, incident flagging, ghost count).
- Density gating proved in a rolled-back transaction: 24 stalled devices →
  one low-confidence, density-flagged, check-in-gated cluster; the same
  zone with 4 → high confidence, unflagged. Control included.
- Two real bugs found by live testing that the SQL smoke test could not
  see: `fl_nearby_shelters` failing with "column reference id is
  ambiguous" (RETURNS TABLE output names shadowing table columns — a
  runtime error, not a creation-time one), and `exact` coming back null
  instead of false from a LEFT JOIN.
- All test rows removed afterwards, including a real cluster incident the
  test devices legitimately triggered — verified back to 32 devices /
  4 incidents / 0 shelters.

### Deferred (environmental, not design)
- **`flutter test` in CI.** The self-hosted runner box has no Flutter SDK
  and no JDK (verified), and pulling a ~3GB Flutter image over that
  connection on deadline night is a bad trade. The tests themselves exist
  and pass locally; only the CI wiring is deferred.
- **Actions runner as a systemd service.** Needs sudo on myserver. The
  unit file and the three commands are ready in
  `project/docs/actions-runner.service` and `docs/deployment.md`.

## [Unreleased] — 2026-09-02 (part C): activity-aware escalation + a deeper Layer-1 bug fix

User feedback on part B, verbatim: *"even after the notification, if
there is no reply, its flagged as a problem. this exactly violates why
we took this approach."* Correct — `fl_escalate_stale_incidents` never
knew or cared about `checkin_requested_at`, so an unanswered check-in
escalated to officers on the exact same timeline as if check-in didn't
exist. For the actual target case (someone genuinely asleep), that's
most nights, since a sleeping person is unlikely to consciously tap a
notification.

### Fixed — the deeper bug this led to
Tracing why turned up something more serious than the escalation gap:
**`fl_devices.last_touch_at` was being stamped unconditionally by the
victim app's 60s background heartbeat, regardless of whether the user
actually touched the phone.** Since that heartbeat runs as long as the
app process is alive (a foreground service keeps it running in the
background specifically for telemetry/mesh), `last_touch_at`
effectively never went stale for any real, live app instance —
`fl_stalled_devices`'s staleness check could only ever be satisfied by
synthetic/seeded demo data (inserted via raw SQL with static
timestamps), never by a genuinely unconscious victim's actual phone.
**Layer 1 could not have worked for a real user as originally built.**
Fixed: `SupabaseService.touchDevice()` now takes an explicit `touch`
flag (default `false`); only `didChangeAppLifecycleState`'s real
foreground-resume handler passes `touch: true`. The 60s heartbeat still
updates motion/position/charging state, just never `last_touch_at`.

### Changed
- **`fl_escalate_stale_incidents()`**: before checking whether to
  escalate anything, it now auto-resolves any cluster incident whose
  member devices have **all** shown renewed real activity
  (`last_touch_at`/`last_motion_at` moving past when the cluster was
  flagged) — treated as an implicit "we're fine", equal in weight to an
  explicit `'safe'` check-in response. `resolved_by` stays null, same
  auto-resolve convention as the explicit path. This is more realistic
  than requiring a conscious response: most sleeping-but-fine people
  will naturally move within the window even without noticing a
  notification, while someone genuinely unconscious won't move at all.
  Applies to every cluster incident, not just check-in-gated ones.

### Verified (real, committed SQL — three scenarios against the live DB)
- **All 3 members show renewed activity** → auto-resolved
  (`status: resolved`, `resolved_by: null`, `escalation_level` stayed 0,
  never escalated).
- **Partial (2 of 3) renewed activity** → still escalates normally
  (`status: new`, `escalation_level: 1`) — one person moving doesn't
  vouch for a still-stalled roommate, matching the explicit check-in
  `'safe'` semantics.
- **Zero renewed activity (everyone still stalled)** → still escalates
  normally, unaffected — the pre-fix baseline behavior for a genuine
  emergency is unchanged.
- Victim-app side (`touch` flag): `flutter analyze` clean, `flutter
  build apk --debug` succeeds. Not re-verified via a fresh on-device
  emulator pass this round (the check-in feature's extensive on-device
  testing in part B already exercised the same touchDevice() call
  paths structurally; this change only narrows which calls set one
  field) — flag if you want a full on-device re-pass before the demo.

---

## [Unreleased] — 2026-09-02 (part B): human-in-the-loop check-in + building exceptions

The permanent fix for the false-positive loophole round 2 only narrowed
(charging exclusion + night tiering) — a hotel full of sleeping guests
inside a genuinely armed zone was still ambiguous. This adds a
confirmation step instead of ever guessing.

### Added
- **`fl_zone_exceptions`** — officers mark a building (hotel, hospital)
  inside an armed zone. Does NOT turn off detection there — every
  cluster inside the radius is forced through the check-in gate
  (`confidence='low'` + `checkin_requested_at` stamped) regardless of
  time-of-day/device count, instead of ever auto-escalating straight to
  high-confidence. A genuine victim inside a marked building is still
  caught if nobody answers (falls through to the existing escalation
  timeout) — marking a building doesn't make it invisible.
- **`fl_incident_checkins`** + **`fl_respond_checkin(incident_id,
  device_id, response)`** RPC — the victim's confirm/deny action.
  `'help'` is a real human actively confirming distress, so it always
  outranks the passive signal: confidence flips to `high` immediately
  (the "second SOS button"). `'safe'` is recorded per-device and only
  auto-resolves the whole incident once **every** member has confirmed —
  one person doesn't vouch for the rest of a stalled group.
  `resolved_by` stays null on an auto-resolve, distinguishing it from a
  real officer resolve.
- **`fl_incidents.checkin_requested_at`** — set whenever
  `fl_detect_stillness_clusters` would otherwise mark a cluster
  low-confidence (night tiering, or now also inside a marked building
  exception).
- **Victim app**: `flutter_local_notifications` (no FCM/push
  infrastructure — rides the existing live Realtime connection) shows an
  "Are you safe?" heads-up alert with sound/vibration when this device
  is named in a check-in-gated cluster; tapping it (or the in-app dialog
  if already foregrounded) opens two big buttons, "I NEED HELP" / "I'M
  SAFE", wired to the new RPC. A catch-up query on every app start
  covers a pending check-in that was requested while the app process
  wasn't running to receive the live event (found as a real gap during
  on-device testing — see Verified below).
- **Dashboard**: "Building exceptions" panel — an "Add building
  exception" placement mode (reusing the shelter/hospital map-click
  pattern) with a zone/label/radius form, exception circles on the map,
  and a sidebar list with remove. Incident cards and map popups now show
  check-in status ("N/M responded", "confirmed NEED HELP" surfaced in
  red) bulk-fetched from `fl_incident_checkins` alongside incidents.

### Fixed (found while building this)
- **RLS gap**: a victim's own device previously had no way to read a
  cluster incident it was a member of at all — the existing policy only
  matched `device_id` (SOS rows), never checked `member_device_ids`
  (how cluster rows record affected devices). Blocked the check-in flow
  before it could start, and was a real blind spot regardless — a new
  policy checks `device_id = any(member_device_ids)`.
- **Missing Android manifest permissions**: `POST_NOTIFICATIONS` (Android
  13+ requires runtime consent even for local, non-push notifications)
  and `VIBRATE`.
- **Gradle build failure**: `flutter_local_notifications` requires core
  library desugaring — added `isCoreLibraryDesugaringEnabled = true` +
  `desugar_jdk_libs` dependency to the victim-app's `build.gradle.kts`.

### Verified — real on-device testing (2026-09-02, `safesphere_test` emulator)
All exercised through actual committed DB inserts (Realtime only fires
on commits, not rolled-back test transactions) naming the real device as
a cluster member, real taps/screenshots, and DB cross-checks:
- Foreground: Realtime event → in-app dialog shown directly with correct
  zone text.
- "I NEED HELP" → DB confirmed `confidence: high, escalation_level: 1`,
  `fl_incident_checkins` row `response: 'help'`.
- "I'M SAFE" (single-member group) → DB confirmed `status: resolved`,
  `resolved_by: null`.
- Backgrounded app → real heads-up notification with sound/vibration
  appeared in the shade → tapping it reopened the app straight to the
  dialog → "I'M SAFE" → same correct auto-resolve.
- **Real bug found and fixed via this testing**: the first test round
  showed no visible dialog/notification and looked like a silent
  failure. Root cause, confirmed by checking `fl_incident_checkins`
  afterward: the app process actually restarted between test steps
  (`adb shell am force-stop`/relaunch during the test sequence), which
  killed the live Realtime subscription — an incident created while no
  process was running to receive it was invisible forever with the
  original design. Fixed by adding a one-time catch-up query on every
  `CheckinService.start()` that checks for any already-pending check-in
  this device hasn't answered yet, not just relying on the live feed
  going forward. Re-verified after the fix: a fresh `force-stop` +
  relaunch with a pre-existing unanswered check-in correctly surfaced it
  immediately on the new process's start.
- Building-exception routing and the dedup/night-tiering interaction
  verified via rolled-back SQL transactions (schema-level, not
  re-verified through the app UI this pass — dashboard placement UI was
  build-verified via `npm run build` and manual code review only, not a
  full browser E2E pass, given time constraints).
- All test data (4 incidents, 1 device, their check-in rows) cleaned up
  afterward; zone/severity state untouched (no zone state was changed
  this pass, only inserted/deleted incident+device test rows).

### Known gaps
- Dashboard's building-exception UI was not run through a real browser
  E2E pass this session (only `npm run build` + code review) — worth a
  visual check before a demo.
- The reliability caveat this documents plainly: this rides Realtime, so
  it only fires while the app process is alive (the catch-up query now
  covers "was dead, now restarted" — it does not help a device that
  *stays* dead through the whole window). A stillness cluster needs 3+
  devices, so the odds every one is simultaneously killed by the OS are
  low; the existing escalation timeout still reaches officers either way
  if nobody answers. A guaranteed wake-a-killed-app push needs FCM,
  which stays out of scope.

---

## 2026-09-02: post-launch loophole audit (round 2)

A follow-up audit on top of the six pre-build loophole fixes, focused on
false positives, a real accumulating bug, and privacy. All three applied
live against the production Supabase instance and folded into
`project/db/schema.sql`. Not yet committed to git.

### Added
- `fl_devices.is_charging` (boolean) — victim app now reports charging
  state (`battery_plus`) alongside its existing 60s touch/motion telemetry.

### Changed
- **`fl_stalled_devices(p_zone, p_min_still_minutes)`** — stillness
  duration is now caller-supplied (was hardcoded to 20 minutes) and
  charging devices are excluded from the stalled pool outright.
- **`fl_detect_stillness_clusters()`** — two behavior changes:
  - *Night tiering*: between 23:00–06:00 IST, required stillness rises
    from 20 to 45 minutes, and a cluster only counts as high-confidence
    if it clears the zone's device floor by 2 extra corroborating
    devices — this also overrides the previous "severe zones are always
    high-confidence" shortcut, which would otherwise have bypassed the
    mitigation entirely.
  - *Dedup rewrite*: an open (`new`/`acknowledged`/`dispatched`) cluster
    incident sharing any member device with a newly-detected group is now
    updated in place (member list, centroid, confidence) instead of a new
    row being inserted. A fresh incident is only raised once the prior
    one resolves/cancels and the group re-forms. Previously, each
    cluster's id was derived from a 5-minute time bucket, so one real,
    ongoing, unresolved cluster minted a brand-new row every 5 minutes.
  - Return value changed from "clusters reported in the last 10 minutes"
    to "all currently-open cluster incidents" — the old filter no longer
    made sense once rows persist/update instead of always being fresh.
- **Victim app telemetry** (`lib/screens/home_screen.dart`): the 60s
  telemetry tick now only fetches/uploads a precise GPS fix while the
  phone's own zone is a declared active flood risk (checked at launch and
  re-checked every 5th tick, ~5 min). Outside an armed zone, only a
  location-free touch/motion/charging-state heartbeat is sent.
- **`SupabaseService.touchDevice()`** (`lib/services/supabase_service.dart`):
  new optional `isCharging` parameter, plumbed through to `fl_devices`.

### Removed
- **`fl_devices: officers read all` RLS policy** — officers no longer
  have blanket, unaudited read access to raw device telemetry. Verified
  before removal that no built UI (dashboard, police-app) ever queried
  `fl_devices` directly; both only consume `fl_incidents` / the cluster
  RPC. Zero functional impact on what's built; closes the "any valid
  officer JWT can pull every phone's live location via a raw REST call,
  any time, unaudited" hole, and narrows `fl_incidents.member_device_ids`
  back to an opaque id list for anyone without direct DB access.

### Fixed (data)
- Deleted 142 duplicate `'new'`-status cluster incident rows
  (Zone A: 40, Zone B: 51, Zone C: 51) that had accumulated live over
  ~24h of demo polling under the pre-fix duplicate-storm bug — confirmed
  present before the fix, confirmed gone after. The two rows representing
  genuine prior workflow history (one `dispatched` in Zone B, one
  `resolved` in Zone A, both from earlier manual testing) were
  deliberately preserved.

### Verified
- Charging exclusion: a 4-device stalled test group with 1 device marked
  charging correctly clustered as 3 members, not 4 (rolled back after).
- Dedup fix: polling `fl_detect_stillness_clusters()` twice against the
  same unchanged group left the incident row count at 1, not 2 (rolled
  back after).
- `flutter analyze`: clean except the one pre-existing, intentionally-kept
  `anonKey` info notice.
- `flutter build apk --debug`: succeeds.

### Verified — final on-device E2E pass (2026-09-02)

Real Android emulator (`safesphere_test`, API 34), rebuilt `app-debug.apk`
with all three fixes, real `adb`-driven taps/swipes, `screencap` to
visually confirm each state, and DB cross-checks over the actual REST/RPC
HTTP interface (not just raw `psql`) at every step. All test data cleaned
up afterward; zone active/severity state restored to its original values.

- **Privacy gate**: with Zone A deliberately deactivated, moved the
  mock GPS position and confirmed the next telemetry tick advanced
  `last_touch_at` but left `lat`/`lng` frozen at the old position.
  Reactivated the zone and confirmed the following tick (~5 min recheck
  interval) picked up the new position correctly. Gate works in both
  directions, confirmed against the real device row, not a simulated one.
- **Charging exclusion — inconclusive on this environment.** Simulated
  charging via `adb shell dumpsys battery set status 2 / ac 1` (and a
  second attempt adding `usb 1` + a level change); `adb shell dumpsys
  battery` confirmed the OS-level state showed `AC powered: true, status:
  2`, but the app's `battery_plus` read still returned not-charging, with
  no exception in logcat. Traced to the plugin's Android implementation
  (`BatteryPlusPlugin.kt`): on API 26+ it reads
  `BatteryManager.getIntProperty(BATTERY_PROPERTY_STATUS)` — a HAL-level
  property that Android emulators are known not to update via `dumpsys
  battery set`, unlike the sticky-broadcast extras `dumpsys battery`
  itself reads. This looks like an emulator tooling limitation, not an
  app bug (no exception, correct enum values, correct wiring confirmed by
  source read), but it's **not fully closed** — needs a real physical
  device (charging state on real hardware goes through the same API but
  reflects true hardware state) to verify end-to-end. The server-side
  exclusion logic and the client→DB field plumbing were independently
  verified via direct SQL and code inspection.
- **Duplicate-cluster storm fix, via the real dashboard REST/RPC
  interface** (not raw SQL): signed in as the existing test officer,
  called `fl_detect_stillness_clusters` twice, 30 seconds apart, through
  the actual `/rest/v1/rpc/...` endpoint `@supabase/supabase-js` uses.
  Zone B's pre-existing `dispatched` incident (11 members) was updated in
  place both times rather than duplicated; Zones A and C each settled at
  exactly one `new` row across both polls. Confirms the fix holds through
  the real application interface, including correctly folding into an
  incident that was already past `'new'` status.
- **Core regression (SOS + bystander flows)**: real hold-to-confirm SOS
  send verified (honest warning icon, correct DB row). Cancel-during-
  arming verified with tight timing (single shell invocation to avoid
  multi-tool-call latency skewing past the 5s window) — UI correctly
  showed "Cancelled — no report was sent," and zero incident row was
  written for that attempt, matching the documented design. Bystander
  report verified: Send button genuinely disabled with no chips selected,
  correct `tags`/`note`/`zone` on submit.
- Left over from this pass, by design (matches this project's established
  seeded-demo-data convention rather than being cleaned): Zone A and Zone
  C each now carry one live `new` cluster incident, reflecting the real
  (seeded) stalled-device state — they'll reappear on the next poll
  regardless of who triggers it, so removing them isn't meaningful
  cleanup. Flag before an actual judged demo if a clean slate is wanted.

### Known issues found (not fixed, out of scope for this pass)
- `flutter test` fails on the zone-picker widget test
  (`!timersPending` assertion) — confirmed via `git stash` to be
  **pre-existing** (fails identically on unmodified code), unrelated to
  these changes. Likely Flutter/Dart tooling drift since the last
  verified pass on 2026-08-31. Needs a fresh look before the demo.
- Zone granularity remains ward-level (arming a zone arms every building
  in it, including ones like hotels that aren't actually flood-exposed).
  Explicitly deferred — the fix (building-level exclusion/exception
  entries, similar in shape to `fl_safe_points`) is bigger scope than the
  2026-09-05 deadline allows for.
- Night tiering + charging exclusion narrow the false-positive rate for a
  hotel/dorm inside a genuinely armed zone; they do not eliminate it — a
  large enough building still clears any device-count floor.

---

## 2026-09-01: mesh transport, visual identity, hosting

*(`b9ec4a2`, `2a1f353` — "Wire real LocalLink mesh transport into
victim-app", "Update docs to match current build state")*

### Added
- **Real offline mesh transport in victim-app**
  (`lib/services/mesh_transmission_service.dart`): a purpose-built
  minimal mesh using Google Nearby Connections (real offline BLE/WiFi
  peer-to-peer) — not the separate LocalLink/bitchat-fork engine, which
  was judged too large/risky to merge into a victim-facing emergency path
  under deadline. Wraps `DirectTransmissionService`: direct Supabase RPC
  is always tried first (6s timeout), mesh relay only engages on
  failure. Every device advertises and discovers simultaneously from
  launch, so every install is a potential relay. Dedup by incident id.
  Verified: real Android permission flow, live peer-count UI, existing
  direct SOS flow unaffected. **Not yet verified**: an actual packet hop
  between two physical phones (emulators have no real BLE radio).
- Full visual identity pass across victim-app, police-app, and the
  website: Big Shoulders Display + Public Sans (self-hosted), a shared
  dark palette + "beacon" accent, a topographic contour background, and a
  floating glass nav bar, for one consistent product identity.
- Real APK download links: both apps served from a standalone nginx
  Docker container on myserver (`safesphere-downloads`, port 8090),
  deliberately isolated from the box's existing native nginx.

### Decided
- Domain purchase (`safesphere.me`) in progress — dashboard hosting and
  the landing page's `localhost:5174` link stay as-is until it lands.
- Product name confirmed as **SafeSphere**; "Flatline Mesh" stays as the
  internal-only codename (DB table prefix, some code comments).

### Not built
- Mesh-relayed cancel (report relays; cancel doesn't yet — a cancel that
  can't reach the server is already handled honestly via
  `cancel_requested_at`).
- Mesh packet encryption (plain JSON payloads today).

---

## 2026-08-31: full product build + two audit passes + E2E testing

*(squashed into `76177e0` — "Add SafeSphere full product build: 2 Android
apps, dashboard, landing page"; not committed same-day)*

### Added
- Team approved moving from the POC to a full product build: two Android
  apps (victim-app, police-app) + a website (public landing page +
  authenticated officer dashboard). Android-only this round (iOS
  deferred, not ruled out). Exotel SMS fallback and LocalLink BLE mesh
  integration put on hold for this MVP.
- **New `fl_`-prefixed production schema** (`project/db/schema.sql`):
  `fl_profiles`, `fl_devices`, `fl_incidents`, `fl_safe_points`,
  `fl_risk_zones`, `fl_sms_fallback_log`, with real scoped RLS (replacing
  the POC's open `using(true)` pattern) and all incident writes routed
  through `SECURITY DEFINER` RPCs.
- **Six pre-build loophole fixes**, baked into the schema from the start:
  1. Layer-1 false positives from stationary office/dorm phones →
     `fl_risk_zones` zone-gating (clustering only arms in a declared
     active zone).
  2. Cancel-vs-relay race (5s cancel window racing a 1.6s send) →
     client-generated incident UUID reused across every call, idempotent
     `on conflict` RPCs.
  3. Mesh/SMS duplicate delivery → same idempotent-id mechanism collapses
     N duplicate relays into one row.
  4. Cancel packet lost in transit → cancel always wins over
     new/acknowledged, but `cancel_requested_at` is stamped even when the
     status can't flip (already dispatched/resolved), so a late attempt
     is visible rather than silently dropped.
  5. No auto-escalation for unacknowledged alerts →
     `fl_escalate_stale_incidents()`, source-tiered thresholds.
  6. No undo after an accidental resolve → `fl_reopen_incident()` restores
     whichever pre-resolve status the incident actually reached.
- Three components built in parallel: `website/dashboard`,
  `website/landing-page`, `mobile-app/victim-app`, `mobile-app/police-app`.

### Fixed — post-build logic-loophole audit (first pass, beyond the six schema-level fixes)
- **Dashboard**: critical stored XSS via `fl_incidents.zone` (any
  anonymous session could inject via `fl_report_incident`'s free-text
  `p_zone`, executing in every officer's session — proved exploitable
  against the live backend, then fixed), an attribute-context XSS variant
  in the risk-zone UI, a logout→login crash (Leaflet map/timers/
  subscriptions never torn down), a signup double-submit race.
- **victim-app**: a stale report response could overwrite a correct
  cancel outcome in the UI (the exact race flagged pre-build), missing
  error handling that could strand the user on an infinite spinner,
  bystander reports not reusing their idempotent id across retries,
  device position going stale after first launch.
- **police-app**: `FutureBuilder` fed a fresh `Future` on every
  auth-stream event (including routine hourly token refresh), silently
  kicking an officer back to the first tab roughly hourly.

### Fixed — real infra issues found during build
- **RLS infinite-recursion bug**: `fl_profiles`'s own "officers read all"
  policy queried `fl_profiles` in its own `USING` clause, breaking every
  other table's officer-only policy too. Fixed by checking the JWT's
  `is_anonymous` claim instead.
- Anonymous sign-in and email autoconfirm were both disabled on the
  shared Supabase instance, blocking the entire victim/bystander auth
  model and dashboard signup — `ENABLE_ANONYMOUS_USERS` and
  `ENABLE_EMAIL_AUTOCONFIRM` flipped on, auth container recreated.

### Fixed — full E2E test pass (real Android emulator + Playwright/Brave)
- **Website**: 24/24 checks passing across 3 consecutive runs. Fixed a
  signup race (`onAuthStateChange` firing before the `fl_profiles` insert
  landed) and a landing-page link to a domain that could never resolve.
- **victim-app**: 4 landscape/reduced-height overflow bugs (SOS countdown,
  bystander form + confirmation, zone picker) — fixed with
  `LayoutBuilder` + `SingleChildScrollView`. Re-verified the cancel-vs-
  relay race fix through real UI taps.
- **police-app**: same signup-race class fixed proactively, plus a
  matching bottom-sheet overflow risk in the incident detail sheet.

### Decided
- Dashboard's eventual home is myserver, deferred until a domain is
  purchased.

---

## 2026-08-30: shelters and hospitals (POC)

Added to the POC (`poc-dashboard/`) after comparing against a teammate's
broader "SafeSphere" concept doc. New `safe_points` table
(`poc-dashboard/sql/safe_points.sql`). Authority dashboard can place
shelters/hospitals on the map; the victim-app widget's minimap shows
nearest safe points with distances. `npm run seed` extended to seed 5
demo safe points across the three wards.

---

## 2026-08-29: proof of concept

*(`cf15e30`, `a8b5fc4`, `92faa07`, `fa21f06`)*

### Added
- Initial commit: prior-art citations doc and the Flatline Mesh POC
  dashboard (Vite + vanilla JS + Leaflet + `@supabase/supabase-js`,
  open-demo RLS, self-hosted Supabase on myserver).
- Victim-app SOS mock and the responder status workflow (new →
  acknowledged → dispatched → resolved).
- Bystander reporting layer; fixed a reseed bug leaving stale demo rows.
- Team walkthrough doc for explaining the POC.

### Design
- The three-layer detection concept finalized: ambient stillness
  clustering (Layer 1, passive), explicit hold-to-confirm SOS (Layer 2),
  bystander reporting (Layer 3) — see `docs/prior-art-citations.docx` and
  `docs/poc-walkthrough.docx`.
- Prior-art check completed: concept builds on validated but unshipped
  research (Yoon et al. 2015 motion-based distress inference; Longo et
  al. 2024 passive BLE ad-hoc victim-counting) — positioned honestly as
  the first working implementation combining both, not an unprecedented
  idea.
- GPS-accuracy modeling: real uncertainty rings instead of fake
  precision, labeling GPS-quality vs. coarse network-based fixes.
