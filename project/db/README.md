# DB schema

`schema.sql` — production schema for the full product (mobile-app + website),
shared across all three components against the same self-hosted Supabase
instance the POC uses. **Applied 2026-08-31.**

All tables are `fl_`-prefixed (`fl_profiles`, `fl_devices`, `fl_incidents`,
`fl_safe_points`, `fl_risk_zones`, `fl_sms_fallback_log`) because this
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
