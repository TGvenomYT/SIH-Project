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
