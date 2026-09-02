# Changelog

All notable changes to SafeSphere (internal codename "Flatline Mesh"), a
three-layer flood-victim-detection system for SIH 2026. Dates are session
dates, not always 1:1 with commit timestamps — several work sessions were
committed together in one batch (noted where relevant). Commit hashes refer
to `main` in this repo.

## [Unreleased] — 2026-09-02: post-launch loophole audit (round 2)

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
