# DB schema

`schema.sql` — production schema for the full product (mobile-app + website),
shared across all three components against the same self-hosted Supabase
instance the POC uses. **Applied 2026-08-31.**

All tables are `fl_`-prefixed (`fl_profiles`, `fl_devices`, `fl_incidents`,
`fl_safe_points`, `fl_risk_zones`, `fl_sms_fallback_log`,
`fl_zone_exceptions`, `fl_incident_checkins`) because this
Postgres instance already has the POC's own unprefixed `devices`/
`safe_points` tables (open-demo RLS) in the same `public` schema, plus
unrelated tables from other projects on the same box. A real separate
Postgres schema was considered instead of a prefix, but exposing a
non-`public` schema to PostgREST needs a `rest` container restart that
would also touch those other projects — not worth the risk this close to
the deadline. The `fl_` prefix gets full isolation for free.

Replaces the POC's single open-RLS `devices` table with real RLS: officers
authenticate normally via Supabase Auth (`fl_profiles`); victim/bystander
phones use `supabase.auth.signInAnonymously()` once on first launch so
`owner_id` can be scoped by `auth.uid()` without forcing a login screen
during an emergency.

### ⚠️ `is_anonymous` is not the same as "not authenticated" (fixed 2026-09-04)

The `"fl_profiles: officers read all"` SELECT policy originally read:

```sql
COALESCE((jwt() ->> 'is_anonymous')::boolean, false) = false
```

The intent was "only real officers". The bug: a request carrying only the
**public anon API key** has no `is_anonymous` claim at all, so `COALESCE`
defaulted it to `false` and the check *passed*. Every officer's name, badge
id and station was readable by anyone on the internet, no login — which
went from "tailnet-only" to "publicly reachable" the moment the API was
exposed at safesphere.me.

The first fix attempt (`auth.role() = 'authenticated'`) was **also wrong**,
and E2E testing caught it: `signInAnonymously()` sessions — which every
victim-app install creates — *also* carry `role: authenticated`. Only the
`is_anonymous` claim distinguishes them.

The correct policy needs **both** conditions, and this is what's live:

```sql
USING (
  auth.role() = 'authenticated'                                -- blocks the bare anon key
  AND COALESCE((jwt() ->> 'is_anonymous')::boolean, false) = false  -- blocks anonymous sessions
)
```

**If you add any policy meant to mean "a real logged-in officer", use both
clauses.** Either one alone leaves a hole. Verify by hitting the live API
with (a) just the anon key and (b) a `signInAnonymously()` token — both must
return `[]`.

**All writes to `fl_incidents` must go through the RPCs**
(`fl_report_incident`, `fl_cancel_incident`, `fl_acknowledge_incident`,
`fl_dispatch_incident`, `fl_resolve_incident`, `fl_reopen_incident`,
`fl_detect_stillness_clusters`, `fl_escalate_stale_incidents`) — there is
no direct insert/update RLS policy on that table on purpose, so the
idempotency/precedence rules that fix the cancel-race, mesh-dedup, and
status-drift issues can't be bypassed by a client writing the table
directly. See the "LOOPHOLE FIX" comments in `schema.sql` for the full
reasoning per fix.

No `pg_cron` on this shared instance (not installed, and enabling it needs
a Postgres restart via `shared_preload_libraries` — too risky to touch on
a box serving other live projects days before the deadline). So
`fl_detect_stillness_clusters()` and `fl_escalate_stale_incidents()` are
NOT self-scheduling — every client (dashboard, victim app, police app)
must poll them on an interval (~20-30s) while open. This is safe because
both are idempotent (verified — see below), so redundant concurrent
callers just no-op instead of double-inserting.

To apply (same pattern as `poc-dashboard/sql/`), run inside a transaction
so a mid-file error rolls back cleanly:

```
scp schema.sql myserver:/tmp/flatline_schema.sql
ssh myserver "docker cp /tmp/flatline_schema.sql supabase-db:/tmp/flatline_schema.sql && \
  docker exec supabase-db psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
  -c 'BEGIN;' -f /tmp/flatline_schema.sql -c 'COMMIT;'"
```

Needs Tailscale up (`tailscale up`) and reaches the DB via `ssh myserver`
+ `docker exec` — there's no local Docker socket for it, myserver's own
docker daemon is remote.

Smoke-tested 2026-08-31 against all 6 loophole fixes (zone-gated
clustering suppressed/armed correctly, re-poll dedup, out-of-order
cancel-before-SOS backfill, 3x duplicate-relay dedup, cancel-after-dispatch
preserves status while recording the attempt, auto-escalation, resolve →
reopen restores prior status) — all passed. Test script pattern: wrap in
`begin; ... rollback;` so nothing persists.

Leaves the POC's `devices`/`safe_points` tables completely untouched — the
demo keeps working unaffected.

## 2026-09-02 migration (part C) — activity-aware escalation + a deeper Layer-1 bug

User-reported: an unanswered check-in still escalated to officers on the
same timeline as if check-in didn't exist — for someone genuinely
asleep (the whole target case), that's most nights. Root cause turned
out to be deeper: `fl_devices.last_touch_at` was stamped unconditionally
by the victim app's 60s background heartbeat regardless of real user
interaction, so it never went stale for any live app instance — Layer 1
could only ever fire against synthetic seeded demo data, not a real
victim's phone. Fixed on both sides (full detail in `CHANGELOG.md`'s
"part C" entry):
- Victim app: `touchDevice()` only stamps `last_touch_at` on an explicit
  `touch: true` call, reserved for a real foreground-resume signal.
- `fl_escalate_stale_incidents()`: auto-resolves a cluster incident
  whose members have ALL shown renewed real activity since it was
  flagged, before ever checking whether to escalate it — an implicit
  "we're fine" equal in weight to an explicit check-in `'safe'`
  response. Verified against the live DB with three real scenarios (all
  clear → auto-resolved; partial clear → still escalates; none clear →
  still escalates, unaffected baseline).

## 2026-09-02 migration (part B) — human-in-the-loop check-in + building exceptions

Permanent fix for the false-positive loophole that part A's charging/
night-tiering fix only narrowed. Full detail (design, verification,
a real bug found and fixed during on-device testing) in the repo root
`CHANGELOG.md`'s "part B" entry — summary here:

- `fl_zone_exceptions`: officers mark a building inside an armed zone.
  Does NOT disable detection there — every cluster inside the radius is
  forced through `fl_respond_checkin` (below) instead of ever
  auto-escalating straight to high-confidence.
- `fl_incident_checkins` + `fl_respond_checkin(incident_id, device_id,
  response)`: the victim's confirm/deny action. `'help'` immediately
  flips confidence to high (the "second SOS button"); `'safe'` only
  auto-resolves once every member device has responded.
- `fl_incidents.checkin_requested_at`: set whenever
  `fl_detect_stillness_clusters` would otherwise mark a cluster
  low-confidence.
- New RLS policy on `fl_incidents`: a device can now read a cluster
  incident it's a member of (`member_device_ids`), not just its own
  `device_id`-based SOS reports — this was a real gap before (a victim
  had no way to see a cluster incident about themselves at all) and is
  what makes the check-in Realtime flow possible.

Applied live and verified via real committed inserts naming a real
on-device Android emulator's device id as a cluster member (not just
rolled-back SQL — Realtime only fires on commits).

## 2026-09-02 migration — post-launch loophole audit

Three more fixes applied live (see the "LOOPHOLE FIX (2026-09-02, ...)"
comments in `schema.sql` for full reasoning), on top of the original six:

1. **False positives within an armed zone** — zone-arming only ever
   filtered out zones that *aren't* flooding; it did nothing once a zone
   genuinely is (e.g. a hotel full of sleeping guests inside a real,
   active flood zone at night). Added `fl_devices.is_charging` (excluded
   from stillness clustering — a charging phone away from its owner is a
   weak "victim" signal) and night-mode tiering in
   `fl_detect_stillness_clusters` (23:00–06:00 IST: stillness duration
   requirement rises from 20 to 45 minutes, and high-confidence requires 2
   extra corroborating devices beyond the normal zone floor, overriding
   the old "severe zones are always high-confidence" shortcut). This
   narrows the false-positive rate, it does not eliminate it — a large
   enough building still clears any device-count floor. Verified live
   (rolled back): a 4-device stalled group with 1 charging device
   correctly clustered as 3 members, not 4.
2. **Duplicate-cluster storm** — the old id derivation
   (`zone|5-min-bucket|seed`) meant one real, ongoing, unresolved cluster
   minted a brand-new incident row every 5 minutes instead of being
   tracked as one. **Confirmed live before the fix**: 142 accumulated
   duplicate `'new'`-status cluster rows across Zones A/B/C from ~24h of
   demo polling (the seeded devices have been stalled since 2026-08-31).
   Fixed: an open (new/acknowledged/dispatched) cluster incident sharing
   any member device is now updated in place instead of duplicated; a
   fresh incident only starts once the prior one resolves/cancels and the
   group re-forms. Verified live (rolled back): second poll of an
   unchanged group left the row count at 1, not 2. Also fixes
   auto-escalation (loophole fix #5), previously defeated by the
   escalation clock resetting on every duplicate row.
   **Not yet cleaned up**: the 142 pre-existing duplicate rows from before
   this fix are still sitting in the live table (Zone A: 40, Zone B: 51,
   Zone C: 51, all `status = 'new'`) — the one real `dispatched` row in
   Zone B and one `resolved` row in Zone A are genuine workflow history
   and were deliberately left alone. Deleting the 142 duplicates needs an
   explicit go-ahead (it's a bulk delete on the shared live DB) — see
   `flatline-mesh-production-build` project memory for status.
3. **Privacy — unrestricted officer read access to `fl_devices`** —
   dropped the `"fl_devices: officers read all"` policy. Verified before
   removing it that no built UI (dashboard, police-app) ever queries
   `fl_devices` directly (both only consume `fl_incidents` / the cluster
   RPC), so this closes the "any valid officer JWT can pull every phone's
   live location via a raw REST call, unaudited, any time" hole with zero
   functional impact on what's built.

**Not fixed (deferred by explicit choice)**: building-level exceptions
inside an armed zone (e.g. flagging a specific hotel to exclude/raise
threshold) — bigger scope, would need new authority-facing UI similar to
`fl_safe_points`; descoped given the 2026-09-05 deadline.

Applied via the same `scp` + `ssh myserver` + `docker exec supabase-db
psql` pattern as above, wrapped in `begin; ... commit;`.

---

## 2026-09-05 — hazard geometry, density gating, ghost cleanup, peers, community shelters

Applied live in two idempotent migrations, kept as files this time rather
than folded straight into `schema.sql`:

- `migrations/2026-09-05_hazard-density-ghost.sql`
- `migrations/2026-09-05_peers-and-community-shelters.sql`

Both are additive only (new columns, tables, functions; no destructive
DDL) and safe to re-run — they were re-applied twice during development
without incident. `schema.sql` remains the description of the original
build; **read the migrations too before writing new app code**, since the
function bodies for `fl_detect_stillness_clusters` and
`fl_stalled_devices` were replaced there.

### What changed

| Object | Change |
| --- | --- |
| `fl_risk_zones` | `+ geojson jsonb`, `+ window_start_ist`, `+ window_end_ist` |
| `fl_devices` | `+ archived_at`; trigger replaced by `fl_devices_touch_unarchive` |
| `fl_incidents` | `+ density_flagged boolean` |
| new tables | `fl_community_shelters`, `fl_shelter_requests` |
| new functions | `fl_in_ist_window`, `fl_point_in_ring/_polygon/_geojson`, `fl_hazard_zones`, `fl_hazard_at`, `fl_open_incident_hazards`, `fl_archive_ghost_devices`, `fl_ghost_device_count`, `fl_nearby_stalled_peers`, `fl_register_shelter`, `fl_set_shelter_status`, `fl_nearby_shelters`, `fl_request_shelter`, `fl_cancel_shelter_request`, `fl_respond_shelter_request`, `fl_my_shelter_requests` |
| replaced | `fl_stalled_devices` (skips archived), `fl_detect_stillness_clusters` (density gating) |

### Three things worth not re-deriving

**1. A "give me what's near lat/lng" RPC is a location oracle.** With a
public anon key and anonymous sign-in, anyone can sweep a coordinate grid
and map every stalled victim and every private home offering shelter in a
disaster area. Same class as the `fl_profiles` leak fixed 2026-09-04, and
worse in consequence. Every nearby-lookup here is anchored server-side
instead: the caller passes **their own device id**, ownership is checked
against `auth.uid()`, and the origin is that device's stored position.
`fl_nearby_stalled_peers` additionally requires the caller to be stalled
in an armed zone, so a fresh anonymous session sees nothing at all.
**Any future "nearby X" RPC must follow this shape.**

**2. `RETURNS TABLE` output names shadow table columns in plpgsql.**
`fl_nearby_shelters` created fine and then failed at runtime with
`column reference "id" is ambiguous` — caught by live E2E, invisible to
a create-time smoke test. Fixed with `#variable_conflict use_column`.
Watch for this in any new `RETURNS TABLE` function whose output names
match the columns it selects.

**3. Don't gate detection on convenience features.** Two of the new
features were specified in a way that would have narrowed what Layer 1
can see, and were built differently on purpose:
- the hazard **window** scopes the map overlay, not zone arming;
- **density** marks a cluster ambiguous (check-in gate) rather than
  suppressing it, because a flooded apartment block and a bus stand are
  indistinguishable from device signals alone.
Similarly, `fl_archive_ghost_devices` keys off `updated_at` (heartbeat),
never `last_touch_at` (real human interaction) — archiving on the latter
would delete exactly the unconscious victims the system exists to find —
and never touches a device tied to an open incident. It is also
officer-gated: it is SECURITY DEFINER and archiving suppresses detection,
so it must not be callable by an anonymous session.

### Verifying after a change

`fl_archive_ghost_devices` is called from the dashboard's "Device
hygiene" panel by an officer, deliberately **not** from the 25s
background poll — it would otherwise silently archive seeded demo devices
mid-presentation. Any real heartbeat un-archives a device automatically,
so it is reversible.

Test scripts used for the live verification (30 victim-path + 12
officer-path assertions, run against safesphere.me with real HTTP and
real anonymous/officer sessions, cleaning up after themselves) are not
checked in — they created and deleted real rows, including one genuine
cluster incident their test devices triggered. If you rebuild them, place
test devices far from the seeded demo coordinates and use fewer than
three, or Layer 1 will correctly raise a cluster on your test data.

---

## 2026-09-06 — peer visibility: presence, not stillness

`migrations/2026-09-06_peer-visibility-gate.sql`. **This replaces the gate
shipped the day before, which was wrong in both directions.**

`fl_nearby_stalled_peers` required the *caller* to be stalled (no touch,
no motion, 20 minutes) before showing them anyone. Measured against three
stalled devices 20–60m away:

| caller | peers seen |
| --- | --- |
| a real, awake victim looking at the map | **0** |
| the same account after one PATCH writing its own `last_touch_at`/`last_motion_at` | **14** |

A victim reading the map is by definition touching their phone, so they
were shown nothing, ever — and `last_touch_at`/`last_motion_at` are
ordinary columns on a row the device owner may update, so the gate cost an
attacker a single request. Pure cost to the people it was for, none to the
people it was against.

**The rule now:** you may see stalled neighbours if your device has been
anchored within ~200m for 10+ minutes, **or** if you are yourself the
subject of an open incident (so someone who just pressed SOS doesn't wait
ten minutes to learn three people are stranded in the same building).

The difference that matters: `anchor_lat/anchor_lng/anchor_since` are
maintained **only** by the `fl_devices_touch_unarchive()` trigger, which
recomputes them from the row's real movement and discards whatever the
client sent. A device cannot assert presence, only demonstrate it by
staying put. Verified: a client writing `anchor_since = now() - 99
minutes` still reads back an anchor age of 0 and still sees no peers.

**Residual risk, stated rather than hidden:** anonymous sign-up is open,
so a determined attacker can farm accounts and sweep slowly. What keeps
that low-value is the shape of the answer — 55m grid, 25m distance
buckets, no identifiers, capped at 20, and only inside a zone an authority
has declared an active flood risk. The control that would actually close
it is per-IP rate limiting at the edge, which Postgres cannot see.

**When testing:** peers must be stalled (20+ min, no touch/motion) AND
not charging — `fl_stalled_devices` excludes charging phones, and an
emulator usually reports itself as charging, so an emulator will not
appear as a peer to anyone.

---

## 2026-09-06 (part B) — CWC gauges arm Layer 1

`migrations/2026-09-06_cwc-gauge-arming.sql`, plus
`project/services/cwc-gauge-crawler/` (read its README first).

`fl_risk_zones.active` — the switch that decides whether stillness
clustering runs at all — used to be flipped by hand. It can now be driven
by the Central Water Commission's live flood-forecast feed, so detection
stands by until real water is rising.

New: `fl_flood_gauges` (station catalogue), `fl_gauge_readings`
(append-only observations), `fl_zone_gauges` (which gauge governs which
ward, and whether it arms at WARNING or DANGER), plus
`armed_source`/`auto_armed_at`/`gauge_status_at` on `fl_risk_zones`.
Functions: `fl_ingest_gauge_readings`, `fl_apply_gauge_arming`,
`fl_zone_gauge_status`, `fl_upsert_gauge_meta`.

**The three refusals, all verified in a rolled-back transaction:**

| situation | what happens |
| --- | --- |
| gauge at DANGER, ward disarmed | armed, `severity=severe`, `armed_source=gauge` |
| ward armed **by an officer**, its gauge goes normal | stays armed, forever, `armed_source=officer` |
| gauge last reported 3 days ago | nothing changes at all |
| all mapped gauges normal, but < 6 h | stays armed |
| all mapped gauges normal for > 6 h, feed alive | stood down |

A machine may only ever stand down what it armed itself, and never acts on
stale or missing data — "CWC is down so we stopped looking for victims" is
not an acceptable failure mode.

**Writes are locked to the crawler.** There is no insert policy on
`fl_gauge_readings` or `fl_flood_gauges`; ingest goes through a SECURITY
DEFINER RPC called with the service-role key. A fabricated `DANGER`
reading arms a ward, and a fabricated `NORMAL` one can stand one down, so
an anonymous session must not be able to write either (verified: 42501).
Reading is public — it is government data, and the victim app benefits
from it too.

**This does not make false positives zero.** It removes the class where a
ward that isn't flooding at all raises a cluster. Inside a genuinely
flooding ward, sleeping households, hotels and hospitals still exist —
that is what the check-in gate, `fl_zone_exceptions`, night tiering and
density flagging are for. CWC's ~200 river-gauge forecast stations also
miss urban drain flooding entirely, which is why the manual switch stays.
