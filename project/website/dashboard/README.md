# Dashboard

Police authority web dashboard — Vite + vanilla JS + Leaflet + Supabase,
same stack and dark visual language as `poc-dashboard/`, but gated by real
Supabase Auth (email/password) instead of the POC's open-demo pattern, and
reading the production `fl_`-prefixed schema (`project/db/schema.sql`)
instead of the POC's own `devices`/`safe_points` tables.

## Run it

```
npm install
npm run dev
```

Needs `.env` (copy `.env.example`, real Supabase URL/anon key — see
`project/db/README.md` for how to reach the instance; Tailscale must be up).

`npm run seed` seeds ~30 mock `fl_devices` rows across the three ward zones
(Zone A/B/C) for demoing Layer 1 — see the script's own comments for why it
shells out to `ssh myserver` + `docker exec psql` rather than going through
the anon Supabase client (RLS on `fl_devices` means a client can only ever
seed a device row for the session it's authenticated as, and anonymous
sign-in — how a real victim phone would authenticate — is currently
disabled on this Supabase instance; see Known gaps below).

## What's built

- **Auth-gated**: login/signup screens (email/password), unauthenticated
  visitors never see incident data. Signup creates both the
  `auth.users` row (via Supabase Auth) and the matching `fl_profiles` row.
- **Map + incident queues**: reads `fl_incidents`, realtime-subscribed.
  SOS/bystander/cluster incidents render with distinct colors; low-
  confidence clusters are visually muted; anything with
  `escalation_level > 0` pulses and sorts to the top of its queue.
- **Status workflow**: Acknowledge → Dispatch → Resolve, all through the
  `fl_*_incident` RPCs (never a direct table write — RLS on `fl_incidents`
  has no insert/update policy on purpose, so this is the only legal path).
- **Recently resolved + Reopen** (loophole fix #6): collapsible panel,
  last 2 hours of resolved incidents, one-click Reopen restores whichever
  status the incident actually had before resolve (not always back to
  `'new'`).
- **Risk zone control** (loophole fix #1): toggle a zone's active state
  and severity — this is literally the arm/disarm switch for Layer-1
  stillness clustering in that zone. Add new zones by name.
- **Cancel/mesh transparency** (loophole fixes #2/#4): an incident with
  `cancel_requested_at` set but a status that couldn't be flipped to
  `'cancelled'` (already dispatched/resolved) shows "Victim attempted to
  cancel at HH:MM" rather than hiding it; `transport = 'mesh'` +
  `hop_count` renders as "via mesh relay, N hops" when present.
- **Background polling**: no `pg_cron` on this shared instance (see
  `project/db/README.md`), so the dashboard polls `fl_detect_stillness_clusters()`
  and `fl_escalate_stale_incidents()` every ~25s while open. Both are
  idempotent by design — safe with multiple dashboards open at once.
- **Safe points**: shelter/hospital placement, ported from `poc-dashboard/`,
  writing `fl_safe_points`.
- **Building exceptions (2026-09-02, part B)**: "Add building exception"
  placement mode (same map-click UX as safe points) writes
  `fl_zone_exceptions` — marking a hotel/hospital inside an armed zone
  routes every cluster there through the check-in confirmation instead of
  ever auto-escalating straight to high-confidence, without turning
  detection off for that spot. Incident cards/popups also show check-in
  status ("N/M responded", a red "confirmed NEED HELP" flag) from
  `fl_incident_checkins`. See `CHANGELOG.md`'s "part B" entry and
  `project/db/README.md` for the full design/reasoning. **Not run through
  a real browser E2E pass this round** — only `npm run build` + code
  review; worth a visual check before a demo.

## Verified against the live backend (2026-08-31)

All of the following were exercised through the *actual* REST/RPC HTTP
interface (`curl` against `http://100.100.35.38:8005`, the same endpoint
`@supabase/supabase-js` talks to), not just raw `psql`:

- Signup → login → `fl_profiles` insert → profile read-back.
- Officer-gated writes: risk zone severity/active toggle.
- `fl_report_incident` → `fl_acknowledge_incident` → `fl_dispatch_incident`
  → `fl_resolve_incident` → `fl_reopen_incident` full lifecycle, status
  matches expectations at every step (reopen correctly restored
  `'dispatched'`, not `'new'`).
- **The core loophole-1 proof**: after seeding, `fl_detect_stillness_clusters()`
  produced exactly one cluster incident for Zone B (active/severe, 7
  stalled devices, well above its 3-device floor) and *nothing at all*
  for Zone A (inactive, 4 stalled devices — would easily cluster if
  armed) or Zone C (active/warning, only 2 stalled devices — below its
  4-device floor). Confirmed both via the RPC's return value and a direct
  `fl_incidents` query.

## Deployment, map framing, and precaching (2026-09-04)

**Live at https://safesphere.me/dashboard/.** Built with `base: '/dashboard/'`
so it can be served from that subpath of the landing page's origin — without
that, Vite emits root-absolute `/assets/...` URLs, they 404 under
`/dashboard/`, and the page renders unstyled with the auth-state toggle
broken. See `project/docs/deployment.md`.

### The "map shows the whole world" bug — it was data, not code

The dashboard opened on a world map for a while. The cause was **not** the
`setView([20.5937, 78.9629], 5)` default and not a caching problem: it was
`fitBounds()` doing its job correctly on polluted data. Six incidents in the
table carried the Android emulator's default Mountain View fix
(`37.4219983, -122.084`) from test runs, so the fitted bounds legitimately
spanned California to India.

Two guards now make the failure mode impossible regardless of data hygiene:

- `minZoom: 4` on the map — India-scale is the furthest it can zoom out.
- `maxZoom: 11` on `fitBounds` — a tight cluster can't slam to street level.

**Lesson worth keeping: when the map framing looks wrong, check the incident
coordinates before touching the map code.** Emulator-origin rows are easy to
spot — `37.4219983, -122.084` is Google HQ.

### Leaflet container sizing

`#map` is sized by its flex parent, and Leaflet measures the container once
at `L.map()` init. A late web-font reflow could leave it computing tiles
against a stale size. A `ResizeObserver` now calls `invalidateSize()` on any
real size change.

### Service worker

`vite-plugin-pwa` (Workbox `generateSW`) precaches the app shell, scoped to
`/dashboard/`, `registerType: 'autoUpdate'`. The origin is a home connection
behind a tunnel, so skipping that hop on repeat visits is a real win. The
navigate-fallback denylist excludes `/rest/v1/` and `/auth/v1/` — the worker
must never cache or fall back over the API.

**While developing: hard-refresh (⌘⇧R) or use a private window.** A normal
reload can be served by the service worker, which will make you think a
deploy didn't land when it did.

## Known gaps / found during this build

1. **RLS bug found and fixed**: `fl_profiles`'s own "officers read all"
   policy originally queried `fl_profiles` in its own `USING` clause →
   infinite recursion in Postgres RLS, which silently broke every other
   table's "officers only" policy too (anything that checks officer-ness
   via a subquery against `fl_profiles`: risk zones, safe points,
   incidents-read, sms log — the RPCs were unaffected, they're
   `SECURITY DEFINER` and bypass RLS as the table owner). Fixed by
   checking the JWT's `is_anonymous` claim instead of re-querying the
   table. Already applied live and folded into `project/db/schema.sql`
   with a comment explaining why. **If either sibling mobile-app fork
   already worked around this by avoiding direct `fl_profiles`
   reads/writes, that workaround is no longer needed** — the fix is live.
2. ~~Signup is currently broken end-to-end~~ **Fixed 2026-08-31.**
   `ENABLE_EMAIL_AUTOCONFIRM` and `ENABLE_ANONYMOUS_USERS` were both flipped
   to `true` in myserver's Supabase `.env` and the `auth` container was
   recreated (user-approved, real infra change — see
   `myserver-supabase-admin-notes` in project memory for what that involved,
   including a credential-drift issue the recreate surfaced and fixed).
   Verified with real `curl` calls: signup now returns `HTTP 200` with an
   immediately-confirmed session.
3. ~~Anonymous sign-in is disabled~~ **Fixed at the same time as #2.**
   Verified with a real `curl` call: `is_anonymous:true` session returned.
4. **Test data currently on the instance** (left in place per instructions,
   clean up before the actual judged demo):
   - Test officer account `officer.verify@example.invalid` / `TestPass123!`
     (`fl_profiles.id = a1111111-1111-1111-1111-111111111111`).
   - ~30 seeded `fl_devices` rows (and their dummy `auth.users`) from
     `npm run seed`, emails like `seed-device-NNN@example.invalid`.
   - One real cluster incident in Zone B that I walked through the full
     Acknowledge → Dispatch → Resolve → Reopen cycle on — currently
     sitting in `'dispatched'` status.
5. Map tiles are plain OSM (no API key) — fine for now, not for
   production load, per `project/docs/third-party-apis.md`.

## Logic-loophole audit (2026-08-31, post-build)

A dedicated pass beyond the six schema-level fixes, specifically on the
built client code. Found and fixed:

1. **Stored XSS via `fl_incidents.zone` (critical).** `fl_report_incident`'s
   `p_zone` param is free text, callable by ANY anonymous session (the
   victim/bystander auth model, now enabled). `main.js` was interpolating
   `inc.zone` as raw HTML in three places (`popupHtml`, `incidentCardHtml`,
   `resolvedCardHtml`) — any anonymous "victim" report could inject
   `<img src=x onerror=...>` and run arbitrary JS in every officer's
   authenticated dashboard session. Proved exploitable with a real
   `fl_report_incident` call carrying that exact payload against the live
   backend (payload landed verbatim in the DB), then removed the test row.
   Fixed by escaping `inc.zone` with `escapeHtml()` at all three sites.
2. **Attribute-context XSS via zone names (real, lower severity).**
   `riskZoneRowHtml`'s `data-zone="${escapeHtml(z.zone)}"` used a helper
   that only escapes `&<>` (correct for a text node) but not `"` — a zone
   name like `foo" onmouseover="..."` would break out of the attribute.
   Reachable only by an officer typing a malicious zone name (via
   "Add zone"), but since `fl_risk_zones` is read by every officer, one
   compromised/malicious officer account could XSS every other officer's
   dashboard. Added `escapeAttr()` (escapes `"` on top of `escapeHtml()`)
   and used it for both `data-zone` attributes.
3. **Logout->login would crash the dashboard.** `appStarted` resets to
   `false` on sign-out, so `startApp()` runs again on the next login — but
   nothing tore down the previous Leaflet map, 25s poll interval, or 3
   realtime subscriptions first. Leaflet throws `"Map container is already
   initialized"` on a second `L.map('map', ...)` call against the same
   element, and the old interval/subscriptions would otherwise leak
   forever. Added `stopApp()` (clears the interval, removes the realtime
   channels, calls `map.remove()`) and wired it into the sign-out path.
4. **Double-submit race on login/signup.** Neither form disabled its
   submit button during the async call — a double-click on Sign Up could
   fire two concurrent `auth.signUp()` calls for the same email and
   collide on the `fl_profiles` insert. Both submit buttons now disable for
   the duration of the request.

All four verified: production build (`npm run build`) is clean, and the
XSS fix was verified against a real attack payload sent through the live
RPC endpoint (not just read from the source).

## Real browser E2E test (2026-08-31)

Ran a full Playwright-driven test against the actual running dev servers
(Chromium download stalled on this network, used the already-installed
Brave browser instead — same DevTools protocol, works fine:
`chromium.launch({ executablePath: '.../Brave Browser' })`). 24 checks,
reliably 24/24 across 3 consecutive runs: landing page content/links,
signup → dashboard, logout → re-login (regression test for the `stopApp()`
fix above — confirmed no "Map container already initialized" error and
zero console errors), full incident lifecycle (report → acknowledge →
dispatch → resolve → drops off active list → appears in Recently Resolved
→ reopen → restores `dispatched` not `new`), the XSS fix (a real attack
payload sent through the live RPC endpoint, confirmed it does NOT execute
in the browser and renders as literal escaped text), risk-zone toggle, and
safe-point placement.

**Found and fixed one more real bug**: signup would silently appear to
hang — the account and `fl_profiles` row were both actually created
correctly, but nothing ever showed the dashboard. Root cause:
`onAuthStateChange`'s `SIGNED_IN` handler (in `handleSession()`) can fire
and check for the `fl_profiles` row before `signUp()`'s own insert of that
row — issued one line later in the SAME function — has actually landed.
The old code bailed out immediately on that first miss and wrote its error
into `loginError`, which is invisible while the signup tab is active (CSS
`.hidden` on the login form) — so the user saw literally nothing happen.
Confirmed via network-level tracing (not just reasoning about the code)
before fixing. Two fix attempts were tried and rejected before landing on
the real one:
1. *Rejected*: retry the profile fetch a few times before giving up. Didn't
   reliably work — under connection contention with the retry reads
   themselves, the actual `fl_profiles` INSERT could take longer to land
   than the whole retry window.
2. *Actually fixed*: stopped relying on the racy auto-fired event for the
   signup path entirely. A `signupInFlight` flag makes the premature
   auto-fired check back off silently; the signup form's own submit
   handler calls `handleSession()` explicitly right after `signUp()`
   returns, which is guaranteed to be after the insert completed. Verified
   reliable across 3 consecutive signup attempts after the fix.

**A dead end worth recording** (so it isn't re-chased): a resolve-status
check briefly appeared to show the dashboard displaying stale
("dispatched") data for 3+ seconds after a real resolve action, self-
correcting later. Suspected a genuine render race at first, and added a
sequence-number guard to `loadAndRenderIncidents()` (kept — it's a real,
low-risk defensive improvement against out-of-order concurrent fetches,
a legitimate class of bug even though it wasn't the cause here) — but the
guard didn't fix the symptom, which was the tell. Instrumented the actual
network requests and the app's own render calls directly and found the
render was already correct within ~200ms every time — the "bug" was the
E2E test's own card-selector matching by zone TEXT ("E2E Test Zone")
instead of the specific incident's id, so it was intermittently asserting
against a stale, orphaned test incident left over from an earlier
interrupted debug run that happened to share the same zone name, not the
incident actually under test. Fixed the test script to select by the
card's `data-id` attribute; re-ran 3x clean after the fix. No corresponding
app-code fix was needed for this one — it never was one.

Also fixed: the landing page's "Officer login" / "Open authority dashboard"
links pointed to `https://flatline-mesh-dashboard.example` (an RFC-2606
domain guaranteed to never resolve) — see `landing-page/README.md`.

All test data (incidents, safe points, ~15 accumulated test officer
accounts from repeated test runs during this debugging session) has been
cleaned from the live DB.

## 2026-09-05 — hazard overlay, community shelters, device hygiene

### Hazard footprints (`src/hazards.js`)

A risk zone used to be a bare name. It can now carry a GeoJSON footprint
and an optional daily IST window:

- **Draw footprint** on a zone row arms the map; click corners (3+), then
  Save. Hand-rolled rather than adding Leaflet.draw — one gesture doesn't
  justify a dependency. Esc cancels.
- Footprints render under the incident markers, shaded by severity, and
  **dashed and faint outside their window** rather than hidden — an
  officer needs to see the area exists and is simply not in its hot hours.
- The window scopes this overlay only. It deliberately does **not** gate
  Layer-1 arming; `active` is still the one arming switch (see
  `project/db/README.md`).
- Incidents inside a currently-hot footprint get an `in <severity> hazard
  area` badge and sort above equally-escalated incidents elsewhere. The
  point-in-polygon test runs in SQL (`fl_open_incident_hazards`), one call
  per refresh — there is deliberately no second implementation in JS to
  drift out of agreement with the database's.

### Community shelters

Read-only coordination view of homes residents have offered
(`fl_community_shelters`): sidebar list plus map pins, dimmed when full.
Officers see real positions; victims only ever get an obscured one until
the owner accepts them, which is enforced in the RPC, not here. The
request/approve handshake belongs to the residents — there is deliberately
no officer action on it.

### Device hygiene

Counts devices with no heartbeat for 4h+ and archives them on an explicit
click. **Not** part of the 25s background poll on purpose: archiving stops
a device feeding Layer-1 clustering, and doing that silently on a timer
would drop seeded demo devices mid-presentation with no visible cause.
Reversible — any real heartbeat un-archives. Devices tied to an open
incident are never archived.

## 2026-09-06 — CWC river gauges on each zone

Each risk-zone row now carries the gauges that govern it: live status
(normal / above warning / above danger), trend, level, when it was last
seen, and whether it is stale and therefore being ignored. A badge says
whether the ward is **armed by CWC gauge** or **armed by officer** —
provenance is shown rather than hidden, because the arming pass may only
ever stand down what it armed itself.

Officers map a gauge to a ward from a picker (`fl_flood_gauges`, named
from CWC) and choose whether it arms at WARNING or only at DANGER. That
mapping is deliberately a human decision: the nearest gauge by
straight-line distance is frequently the wrong river, the wrong side of a
barrage, or upstream of a confluence.

A stale gauge is drawn grey, not in alarm colours — its last known level
is not a live reading, and colouring it red would imply one.

See `project/services/cwc-gauge-crawler/README.md` for where the data
comes from and what it does not fix.
