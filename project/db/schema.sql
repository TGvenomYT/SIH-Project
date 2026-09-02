-- ============================================================
-- SafeSphere — production schema
-- ============================================================
-- Product name is SafeSphere; "Flatline Mesh" is the internal codename for
-- the three-layer detection concept and is why tables below keep the `fl_`
-- prefix — purely internal/technical, not user-facing, not worth renaming
-- mid-build.
-- Evolves poc-dashboard/sql/{schema.sql,safe_points.sql} (open demo-RLS,
-- everything crammed into one `devices` table) into a normalized schema
-- with real RLS. Applied manually against the shared self-hosted Supabase
-- instance (`ssh myserver`, then `docker exec supabase-db psql ...`) —
-- see db/README.md.
--
-- Table names are `fl_`-prefixed (fl_profiles, fl_devices, fl_incidents,
-- fl_safe_points, fl_risk_zones, fl_sms_fallback_log). This Postgres
-- instance is shared: the POC already has its own unprefixed `devices`
-- and `safe_points` tables (open-demo RLS) living in the same `public`
-- schema, plus unrelated tables from other projects on the same box. A
-- genuinely separate Postgres schema was considered instead, but
-- exposing a non-public schema to PostgREST requires restarting the
-- `rest` container that also serves those other live projects — the
-- `fl_` prefix gets the same isolation with zero shared-infra risk. The
-- POC's own `devices`/`safe_points` tables are left completely untouched
-- so the demo keeps working.
--
-- Auth model: officers log in via Supabase Auth (email/password) and get
-- an `fl_profiles` row. Victim/bystander phones never see a password —
-- on first launch they call `supabase.auth.signInAnonymously()` once and
-- keep that session forever, giving each phone a stable `auth.uid()` to
-- scope RLS by.
--
-- This file also encodes fixes for six correctness/logic gaps identified
-- before build (see inline "LOOPHOLE FIX" comments):
--   1. Layer-1 false positives (stationary office/desk/dorm phones)
--   2. Cancel-vs-relay race (5s cancel window racing a 1.6s send)
--   3. Offline/mesh duplicate SOS delivery
--   4. Status drift when a cancel packet is lost in the mesh
--   5. No auto-escalation for unacknowledged alerts
--   6. No undo path after an accidental resolve
--
-- 2026-09-02 post-launch audit added three more (see inline "LOOPHOLE FIX
-- (2026-09-02, ...)" comments), applied live against the running
-- instance and folded in here:
--   7. False positives WITHIN an armed zone (charging-phone exclusion +
--      night duration/confidence tiering) — zone-arming (#1) only ever
--      filtered out zones that AREN'T flooding; it did nothing once a
--      zone genuinely is, e.g. a hotel full of sleeping guests inside a
--      real, active flood zone at night.
--   8. Duplicate-cluster storm — one real, ongoing cluster was minting a
--      brand-new incident row every 5 minutes instead of updating one
--      (confirmed live: 142 accumulated duplicate rows from 24h of demo
--      polling before this fix).
--   9. Privacy — officers had blanket, unaudited read access to every
--      phone's raw live location via fl_devices, unused by any built UI.
--
-- 2026-09-02 (same day, part B) — human-in-the-loop check-in system
-- ("Layer 1.5") + building-level zone exceptions, the permanent fix for
-- loophole #7 (charging/night-tiering only narrowed it, didn't eliminate
-- it — a hotel full of sleeping guests inside a genuinely armed zone was
-- still ambiguous). Any cluster that would be low-confidence (night
-- tiering, or now also anything inside a marked fl_zone_exceptions
-- building) gets checkin_requested_at stamped instead of just sitting
-- deprioritized; member devices see it via Realtime and can respond
-- 'help' (the victim's own "second SOS button" — immediately flips to
-- high-confidence) or 'safe' (only auto-resolves once EVERY member has
-- confirmed). Building exceptions deliberately do NOT turn off detection
-- for a marked location (that would hide a genuine victim inside a
-- marked building) — they force every cluster there through the same
-- check-in gate instead. Also fixed while building this: victims
-- previously had no RLS path to read a cluster incident they were a
-- member of at all (only device_id-based SOS incidents were readable),
-- a real gap on its own.
--
-- 2026-09-02 (same day, part C) — silence used to still escalate on the
-- exact same timeline as before check-in existed (fl_escalate_stale_incidents
-- didn't know or care about checkin_requested_at at all), defeating the
-- whole point for the actual target case: someone genuinely asleep is
-- very unlikely to consciously answer a notification. Root cause found
-- while fixing this: the victim app's 60s background heartbeat was
-- stamping last_touch_at unconditionally on every tick, regardless of
-- real user interaction — since that heartbeat runs as long as the app
-- process is alive, last_touch_at effectively never went stale for any
-- live app instance, only for synthetic/seeded demo data. This meant
-- Layer 1 could never actually fire for a real device either way, a
-- deeper bug than the escalation issue alone. Fixed both: last_touch_at
-- now only bumps on a genuine app-foreground-resume signal (see
-- touchDevice() in the victim app), and fl_escalate_stale_incidents now
-- auto-resolves a cluster incident whose members have ALL shown renewed
-- real activity since it was flagged, treating that as an implicit
-- "we're fine" on par with an explicit 'safe' response, before ever
-- checking whether to escalate it on elapsed time.

create extension if not exists pgcrypto;
create extension if not exists "uuid-ossp"; -- uuid_generate_v5/uuid_ns_url, used for deterministic cluster ids

-- ── Officers / responders ──────────────────────────────────
create table fl_profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  full_name text not null,
  badge_id text,
  station text,
  role text not null default 'officer' check (role in ('officer', 'admin')),
  push_token text,
  platform text check (platform in ('ios', 'android')),
  created_at timestamptz not null default now()
);

-- ── Layer 1: passive device telemetry (ambient stillness signal) ──
-- One row per physical phone, upserted by its own anonymous auth session.
-- No status/resolution fields here — that belongs to `fl_incidents`, not
-- raw telemetry.
create table fl_devices (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users (id) on delete cascade,
  label text,
  zone text not null,
  lat double precision not null,
  lng double precision not null,
  accuracy_m real not null default 15,
  battery_pct smallint,
  -- LOOPHOLE FIX (2026-09-02, false-positive): is this phone actively
  -- charging right now? A charging phone left on a table is a weak signal
  -- for "victim" and was previously indistinguishable from a dropped one
  -- — see fl_stalled_devices below.
  is_charging boolean not null default false,
  push_token text,
  platform text check (platform in ('ios', 'android')),
  last_touch_at timestamptz not null default now(),
  last_motion_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index fl_devices_owner_id_idx on fl_devices (owner_id);
create index fl_devices_last_touch_at_idx on fl_devices (last_touch_at);
create index fl_devices_zone_idx on fl_devices (zone);

create or replace function fl_set_updated_at()
returns trigger as $$
begin
  new.updated_at = now();
  return new;
end;
$$ language plpgsql;

create trigger fl_devices_set_updated_at
  before update on fl_devices
  for each row execute function fl_set_updated_at();

-- ── LOOPHOLE FIX #1: fl_risk_zones ──────────────────────────
-- Stillness clustering (below) only arms for a zone while it's listed
-- here as active. Three phones going still on an office desk, in a
-- library, or in a dorm room is NOT a distress cluster unless an
-- authority has separately declared that zone a live flood-risk area —
-- this is what keeps the "overnight desk" case from ever firing, rather
-- than trying to distinguish it after the fact from device signals alone.
create table fl_risk_zones (
  zone text primary key,
  active boolean not null default true,
  severity text not null default 'watch' check (severity in ('watch', 'warning', 'severe')),
  -- severity scales how aggressively layer 1 fires in this zone: 'severe'
  -- keeps the baseline 3-device/20-minute threshold, 'warning' and 'watch'
  -- require more corroborating devices before a cluster is raised, so a
  -- freshly-declared low-confidence zone doesn't instantly light up on
  -- ordinary nighttime stillness.
  declared_by uuid references fl_profiles (id),
  declared_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create trigger fl_risk_zones_set_updated_at
  before update on fl_risk_zones
  for each row execute function fl_set_updated_at();

-- ── Responder workflow: SOS, bystander reports, flagged clusters ──
-- Unified so the dashboard's three lists (SOS / bystander / clusters)
-- share one status pipeline instead of three ad-hoc copies of it.
create table fl_incidents (
  id uuid primary key default gen_random_uuid(),
  -- ^ LOOPHOLE FIX #2/#3: for 'sos' rows this id is generated
  -- CLIENT-SIDE at hold-to-confirm time (not left to the server
  -- default) and reused for every relay/retry of the same SOS and for
  -- its eventual cancel. That single stable id is what lets
  -- report_incident()/cancel_incident() below be safely idempotent.
  source text not null check (source in ('sos', 'bystander', 'cluster')),
  status text not null default 'new'
    check (status in ('new', 'acknowledged', 'dispatched', 'resolved', 'cancelled')),
  confidence text not null default 'high' check (confidence in ('low', 'high')),
  -- ^ LOOPHOLE FIX #1: low-confidence cluster incidents (raised in a
  -- 'watch'/'warning' zone with more corroborating devices than the
  -- floor, or otherwise borderline) are visually deprioritized in the
  -- UI rather than hitting the dashboard with SOS-level urgency.
  transport text not null default 'direct' check (transport in ('direct', 'sms', 'mesh')),
  hop_count int,
  -- ^ LOOPHOLE FIX #4: lets responders see "this arrived after N mesh
  -- hops" and calibrate trust — a mesh-relayed report may be stale or
  -- have a lost cancel in flight behind it; this is a transparency
  -- mitigation, not a guarantee (true delivery guarantees aren't
  -- possible over a best-effort store-and-forward mesh).
  lat double precision,
  lng double precision,
  -- nullable: a cancel that arrives before its SOS (out-of-order mesh
  -- delivery) inserts a placeholder row with no location yet; the
  -- eventual SOS insert backfills it. See cancel_incident() below.
  accuracy_m real,
  zone text,
  device_id uuid references fl_devices (id) on delete set null,   -- set for 'sos'; null for anonymous bystander reports
  member_device_ids uuid[],                                       -- set for 'cluster': the stalled devices that triggered it
  tags text[],                                                    -- bystander report chips
  note text,
  reported_at timestamptz not null default now(),
  acknowledged_at timestamptz,
  dispatched_at timestamptz,
  resolved_at timestamptz,
  resolved_by uuid references fl_profiles (id),
  reopened_at timestamptz,
  -- ^ LOOPHOLE FIX #6
  reopened_by uuid references fl_profiles (id),
  cancel_requested_at timestamptz,
  -- ^ LOOPHOLE FIX #2: always stamped when a cancel is received, even if
  -- the incident had already moved past 'acknowledged' and the status
  -- itself couldn't be flipped to 'cancelled' — so a responder still
  -- sees "victim attempted to cancel" instead of the request silently
  -- vanishing.
  cancelled_at timestamptz,
  escalation_level int not null default 0,
  last_escalated_at timestamptz,
  -- ^ LOOPHOLE FIX #5
  created_at timestamptz not null default now(),
  checkin_requested_at timestamptz
  -- ^ LOOPHOLE FIX (2026-09-02, part B): set on a cluster incident that
  -- would otherwise be low-confidence (night tiering, or inside a marked
  -- fl_zone_exceptions building) instead of just deprioritizing it — see
  -- fl_respond_checkin below.
);

create index fl_incidents_status_idx on fl_incidents (status);
create index fl_incidents_source_idx on fl_incidents (source);
create index fl_incidents_reported_at_idx on fl_incidents (reported_at);

-- ── Shelters / hospitals ────────────────────────────────────
create table fl_safe_points (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('shelter', 'hospital')),
  name text not null,
  lat double precision not null,
  lng double precision not null,
  capacity int,
  contact_phone text,
  created_by uuid references fl_profiles (id),
  created_at timestamptz not null default now()
);

-- ── LOOPHOLE FIX (2026-09-02, part B): building-level zone exceptions ──
-- Does NOT turn off detection for a marked location — a cluster forming
-- here still gets raised, just always routed through fl_respond_checkin
-- (see fl_detect_stillness_clusters) instead of ever auto-escalating
-- straight to high-confidence, regardless of time-of-day/device count.
-- A genuine victim inside a marked building is still caught if nobody
-- answers the check-in (falls through to the existing escalation
-- timeout) — a real trapped/unconscious victim doesn't become invisible
-- just because the building is known to produce false alarms normally.
create table fl_zone_exceptions (
  id uuid primary key default gen_random_uuid(),
  zone text not null references fl_risk_zones (zone) on delete cascade,
  label text not null,
  lat double precision not null,
  lng double precision not null,
  radius_m int not null default 60,
  created_by uuid references fl_profiles (id),
  created_at timestamptz not null default now()
);

create index fl_zone_exceptions_zone_idx on fl_zone_exceptions (zone);

-- ── LOOPHOLE FIX (2026-09-02, part B): human-in-the-loop check-in ──
-- One row per (incident, responding device). 'help' is the victim's own
-- "second SOS button" (see fl_respond_checkin); 'safe' only clears the
-- whole incident once every member device has responded — one person
-- checking in doesn't vouch for the rest of a stalled group.
create table fl_incident_checkins (
  incident_id uuid not null references fl_incidents (id) on delete cascade,
  device_id uuid not null references fl_devices (id) on delete cascade,
  response text not null check (response in ('safe', 'help')),
  responded_at timestamptz not null default now(),
  primary key (incident_id, device_id)
);

-- ── SMS fallback audit trail (Exotel) ───────────────────────
-- Backs the "honest sending/relaying/delivered states, never a fake
-- instant checkmark" principle for the WiFi -> SMS cascade leg.
-- Schema only for now — the Exotel integration itself is on hold for
-- MVP (see project/docs/third-party-apis.md); this table exists so the
-- fl_incidents.transport = 'sms' path has somewhere to log to once it's
-- wired in, without a later migration.
create table fl_sms_fallback_log (
  id uuid primary key default gen_random_uuid(),
  incident_id uuid references fl_incidents (id) on delete cascade,
  phone_number text not null,
  provider_message_id text,
  status text not null default 'queued' check (status in ('queued', 'sent', 'failed')),
  sent_at timestamptz not null default now()
);

-- ============================================================
-- RPCs — idempotent report/cancel + officer status transitions
-- ============================================================
-- All SECURITY DEFINER so they can enforce precedence/authorization
-- rules server-side regardless of which client (victim app, bystander
-- flow, mesh relay replay, dashboard) calls them, and regardless of
-- arrival order.

-- LOOPHOLE FIX #2 + #3: idempotent insert. Every relay/retry of the same
-- SOS (direct send, SMS fallback, N different mesh hops all eventually
-- reaching connectivity) calls this with the SAME client-generated p_id.
-- First call wins; every later call is a no-op except backfilling any
-- field that a previous out-of-order cancel-placeholder left null.
-- Never overwrites status, so a cancel that arrived first stays won.
create or replace function fl_report_incident(
  p_id uuid,
  p_source text,
  p_lat double precision,
  p_lng double precision,
  p_accuracy_m real default null,
  p_zone text default null,
  p_device_id uuid default null,
  p_member_device_ids uuid[] default null,
  p_tags text[] default null,
  p_note text default null,
  p_confidence text default 'high',
  p_transport text default 'direct',
  p_hop_count int default null
) returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_incidents;
begin
  insert into fl_incidents (
    id, source, lat, lng, accuracy_m, zone, device_id,
    member_device_ids, tags, note, confidence, transport, hop_count
  )
  values (
    p_id, p_source, p_lat, p_lng, p_accuracy_m, p_zone, p_device_id,
    p_member_device_ids, p_tags, p_note, p_confidence, p_transport, p_hop_count
  )
  on conflict (id) do update set
    lat = coalesce(fl_incidents.lat, excluded.lat),
    lng = coalesce(fl_incidents.lng, excluded.lng),
    accuracy_m = coalesce(fl_incidents.accuracy_m, excluded.accuracy_m),
    zone = coalesce(fl_incidents.zone, excluded.zone),
    device_id = coalesce(fl_incidents.device_id, excluded.device_id),
    member_device_ids = coalesce(fl_incidents.member_device_ids, excluded.member_device_ids),
    tags = coalesce(fl_incidents.tags, excluded.tags),
    note = coalesce(fl_incidents.note, excluded.note),
    transport = coalesce(fl_incidents.transport, excluded.transport),
    hop_count = coalesce(fl_incidents.hop_count, excluded.hop_count)
  returning * into v_row;

  return v_row;
end;
$$;

-- LOOPHOLE FIX #2 + #4: cancel is order-independent and precedence-aware.
-- If it arrives before the SOS itself (out-of-order mesh/relay delivery),
-- it inserts a cancelled placeholder that fl_report_incident() above will
-- later backfill with location but never un-cancel. If the incident is
-- already 'dispatched' or 'resolved', the status is deliberately left
-- alone (a responder is already committed) but cancel_requested_at is
-- still stamped so the attempt is visible, not silently dropped.
create or replace function fl_cancel_incident(p_id uuid)
returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_incidents;
begin
  insert into fl_incidents (id, source, status, cancel_requested_at, cancelled_at)
  values (p_id, 'sos', 'cancelled', now(), now())
  on conflict (id) do update set
    cancel_requested_at = now(),
    status = case when fl_incidents.status in ('new', 'acknowledged')
                  then 'cancelled' else fl_incidents.status end,
    cancelled_at = case when fl_incidents.status in ('new', 'acknowledged')
                  then now() else fl_incidents.cancelled_at end
  returning * into v_row;

  return v_row;
end;
$$;

create or replace function fl_require_officer()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not exists (select 1 from fl_profiles p where p.id = auth.uid()) then
    raise exception 'officer session required';
  end if;
end;
$$;

create or replace function fl_acknowledge_incident(p_id uuid)
returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_incidents;
begin
  perform fl_require_officer();
  update fl_incidents
    set status = 'acknowledged', acknowledged_at = coalesce(acknowledged_at, now())
    where id = p_id and status = 'new'
    returning * into v_row;
  if v_row.id is null then
    select * into v_row from fl_incidents where id = p_id;
  end if;
  return v_row;
end;
$$;

create or replace function fl_dispatch_incident(p_id uuid)
returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_incidents;
begin
  perform fl_require_officer();
  update fl_incidents
    set status = 'dispatched',
        acknowledged_at = coalesce(acknowledged_at, now()),
        dispatched_at = coalesce(dispatched_at, now())
    where id = p_id and status in ('new', 'acknowledged')
    returning * into v_row;
  if v_row.id is null then
    select * into v_row from fl_incidents where id = p_id;
  end if;
  return v_row;
end;
$$;

create or replace function fl_resolve_incident(p_id uuid)
returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_incidents;
begin
  perform fl_require_officer();
  update fl_incidents
    set status = 'resolved', resolved_at = now(), resolved_by = auth.uid()
    where id = p_id and status in ('new', 'acknowledged', 'dispatched')
    returning * into v_row;
  if v_row.id is null then
    select * into v_row from fl_incidents where id = p_id;
  end if;
  return v_row;
end;
$$;

-- LOOPHOLE FIX #6: reopen undoes an accidental resolve, restoring
-- whichever pre-resolve status the incident had actually reached
-- (not always back to 'new') and logs who/when for the audit trail.
create or replace function fl_reopen_incident(p_id uuid)
returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_incidents;
  v_restore text;
begin
  perform fl_require_officer();
  select case
    when dispatched_at is not null then 'dispatched'
    when acknowledged_at is not null then 'acknowledged'
    else 'new'
  end into v_restore
  from fl_incidents where id = p_id and status = 'resolved';

  if v_restore is null then
    select * into v_row from fl_incidents where id = p_id;
    return v_row;
  end if;

  update fl_incidents
    set status = v_restore,
        resolved_at = null,
        resolved_by = null,
        reopened_at = now(),
        reopened_by = auth.uid()
    where id = p_id
    returning * into v_row;
  return v_row;
end;
$$;

-- LOOPHOLE FIX (2026-09-02, part B): the victim's own confirm/deny action
-- for a check-in-gated cluster. 'help' is a real human actively
-- confirming distress — it always outranks an ambiguous passive signal,
-- so it immediately flips confidence to high (the "second SOS button").
-- 'safe' is recorded per-device and only auto-resolves the whole
-- incident once EVERY member has confirmed — one person doesn't vouch
-- for the rest of a stalled group. resolved_by stays null on an
-- auto-resolve, distinguishing it from a real officer resolve in the UI.
create or replace function fl_respond_checkin(p_incident_id uuid, p_device_id uuid, p_response text)
returns fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_owner uuid;
  v_row fl_incidents;
  v_total_members int;
  v_safe_count int;
begin
  if p_response not in ('safe', 'help') then
    raise exception 'invalid check-in response';
  end if;

  select owner_id into v_owner from fl_devices where id = p_device_id;
  if v_owner is null or v_owner <> auth.uid() then
    raise exception 'device does not belong to caller';
  end if;

  insert into fl_incident_checkins (incident_id, device_id, response)
  values (p_incident_id, p_device_id, p_response)
  on conflict (incident_id, device_id) do update
    set response = excluded.response, responded_at = now();

  if p_response = 'help' then
    update fl_incidents
      set confidence = 'high',
          escalation_level = greatest(escalation_level, 1),
          last_escalated_at = now()
      where id = p_incident_id and status in ('new', 'acknowledged')
      returning * into v_row;
  else
    select array_length(member_device_ids, 1) into v_total_members
      from fl_incidents where id = p_incident_id;
    select count(*) into v_safe_count
      from fl_incident_checkins where incident_id = p_incident_id and response = 'safe';

    if v_total_members is not null and v_safe_count >= v_total_members then
      update fl_incidents
        set status = 'resolved', resolved_at = now()
        where id = p_incident_id and status in ('new', 'acknowledged')
        returning * into v_row;
    end if;
  end if;

  if v_row.id is null then
    select * into v_row from fl_incidents where id = p_incident_id;
  end if;
  return v_row;
end;
$$;

create or replace function fl_haversine_m(
  lat1 double precision, lng1 double precision, lat2 double precision, lng2 double precision
) returns double precision
language sql immutable
as $$
  select 6371000 * 2 * asin(sqrt(
    sin(radians(lat2 - lat1) / 2) ^ 2 +
    cos(radians(lat1)) * cos(radians(lat2)) * sin(radians(lng2 - lng1) / 2) ^ 2
  ));
$$;

-- LOOPHOLE FIX (2026-09-02, false-positive): p_min_still_minutes is now
-- caller-supplied (was hardcoded to 20) so fl_detect_stillness_clusters
-- below can require longer stillness overnight, and charging devices are
-- excluded outright — a phone on a charger, away from its owner, is a
-- weak signal for "victim" and was previously indistinguishable from a
-- dropped one. Combined with the check-in system (fl_respond_checkin
-- above) and building exceptions (fl_zone_exceptions), the "hotel full
-- of sleeping guests inside a genuinely armed flood zone" case is now
-- fully handled end to end, not just narrowed.
create or replace function fl_stalled_devices(p_zone text, p_min_still_minutes int default 20)
returns table (id uuid, lat double precision, lng double precision)
language sql stable
as $$
  select d.id, d.lat, d.lng
  from fl_devices d
  where d.zone = p_zone
    and d.last_touch_at < now() - (p_min_still_minutes || ' minutes')::interval
    and d.last_motion_at < now() - (p_min_still_minutes || ' minutes')::interval
    and coalesce(d.is_charging, false) = false;
$$;

-- LOOPHOLE FIX #1: server-side (not per-client) stillness cluster
-- detection. Safe to call redundantly — no pg_cron on this shared
-- instance, so every dashboard/app polls this on an interval instead.
-- Zone gating against fl_risk_zones is what kills the office/library/
-- dorm false-positive case: a cluster forming in a zone that was never
-- declared at-risk is never inserted at all.
--
-- LOOPHOLE FIX (2026-09-02, night tiering): between 23:00-06:00 IST,
-- required stillness rises from 20 to 45 minutes, and a cluster only
-- counts as high-confidence if it clears the zone's normal device floor
-- by 2 extra corroborating devices — including overriding the old
-- "severe zones are always high-confidence" shortcut, which would
-- otherwise blow straight through this mitigation.
--
-- LOOPHOLE FIX (2026-09-02, duplicate-cluster storm): the previous
-- version derived each cluster's id from a 5-minute time bucket
-- (uuid_generate_v5(zone|bucket|seed)), so one real, ongoing, unresolved
-- cluster minted a BRAND-NEW incident row every 5 minutes instead of
-- being tracked as one incident — confirmed live: 24h of continuous
-- polling against the seeded demo zones had accumulated 142 duplicate
-- 'new' rows across three zones before this fix. Now: if an OPEN
-- (new/acknowledged/dispatched) cluster incident already exists for this
-- zone sharing any member device, that row is refreshed in place (member
-- list, centroid, confidence) instead of a new row being inserted. A
-- fresh incident is only raised once the prior one is resolved/cancelled
-- and the group re-forms afterward. This also fixes auto-escalation
-- (loophole fix #5), which was previously defeated by the escalation
-- clock resetting every time a "new" duplicate row appeared.
--
-- LOOPHOLE FIX (2026-09-02, part B): any cluster landing as low-
-- confidence (night tiering, as before) — or now ANY cluster whose
-- centroid falls inside a marked fl_zone_exceptions building, regardless
-- of time-of-day/device count — gets checkin_requested_at stamped
-- instead of just sitting deprioritized. See fl_respond_checkin.
create or replace function fl_detect_stillness_clusters()
returns setof fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  v_zone record;
  v_group record;
  v_min_devices int;
  v_is_night boolean;
  v_min_still_minutes int;
  v_night_bonus int;
  v_confidence text;
  v_in_exception boolean;
  v_existing_id uuid;
begin
  v_is_night := extract(hour from (now() at time zone 'Asia/Kolkata')) >= 23
             or extract(hour from (now() at time zone 'Asia/Kolkata')) < 6;
  v_min_still_minutes := case when v_is_night then 45 else 20 end;
  v_night_bonus := case when v_is_night then 2 else 0 end;

  for v_zone in select * from fl_risk_zones where active loop
    v_min_devices := case v_zone.severity
      when 'severe' then 3
      when 'warning' then 4
      else 5 -- 'watch'
    end;

    for v_group in
      -- greedy proximity grouping: for each stalled device ("seed"),
      -- gather every stalled device (including itself) within 150m.
      select
        s1.id as seed_id,
        array_agg(distinct s2.id) as member_ids,
        count(distinct s2.id) as member_count,
        avg(s2.lat) as centroid_lat,
        avg(s2.lng) as centroid_lng
      from fl_stalled_devices(v_zone.zone, v_min_still_minutes) s1
      join fl_stalled_devices(v_zone.zone, v_min_still_minutes) s2
        on fl_haversine_m(s1.lat, s1.lng, s2.lat, s2.lng) <= 150
      group by s1.id
      having count(distinct s2.id) >= v_min_devices
    loop
      -- one canonical row per connected neighborhood — without this,
      -- every member device would independently seed its own overlapping
      -- "cluster" for what is really a single real-world group.
      if v_group.seed_id <> (select m from unnest(v_group.member_ids) as m order by m limit 1) then
        continue;
      end if;

      select exists (
        select 1 from fl_zone_exceptions e
        where e.zone = v_zone.zone
          and fl_haversine_m(e.lat, e.lng, v_group.centroid_lat, v_group.centroid_lng) <= e.radius_m
      ) into v_in_exception;

      v_confidence := case
        when v_in_exception then 'low'
        when v_is_night and v_group.member_count < v_min_devices + v_night_bonus then 'low'
        when v_group.member_count > v_min_devices then 'high'
        when v_zone.severity = 'severe' then 'high'
        else 'low'
      end;

      select id into v_existing_id
      from fl_incidents
      where source = 'cluster'
        and zone = v_zone.zone
        and status in ('new', 'acknowledged', 'dispatched')
        and member_device_ids && v_group.member_ids
      limit 1;

      if v_existing_id is not null then
        update fl_incidents
          set member_device_ids = v_group.member_ids,
              lat = v_group.centroid_lat,
              lng = v_group.centroid_lng,
              confidence = v_confidence,
              checkin_requested_at = case
                when v_confidence = 'low' and checkin_requested_at is null then now()
                else checkin_requested_at
              end
          where id = v_existing_id;
      else
        insert into fl_incidents (source, lat, lng, zone, member_device_ids, confidence, checkin_requested_at)
        values (
          'cluster', v_group.centroid_lat, v_group.centroid_lng, v_zone.zone, v_group.member_ids, v_confidence,
          case when v_confidence = 'low' then now() else null end
        );
      end if;
    end loop;
  end loop;

  return query select * from fl_incidents where source = 'cluster' and status in ('new', 'acknowledged', 'dispatched');
end;
$$;

-- LOOPHOLE FIX #5: auto-escalation for stale unacknowledged incidents.
-- Same "safe to call redundantly" pattern as fl_detect_stillness_clusters
-- — polled client-side on an interval in the absence of pg_cron on this
-- shared instance. Thresholds are deliberately tighter for higher-trust
-- sources (SOS) than for passive/low-confidence ones.
--
-- LOOPHOLE FIX (2026-09-02, part C): the check-in system (fl_respond_checkin)
-- only helped when someone was AWAKE to consciously answer it — for the
-- actual target case (someone genuinely asleep), an unanswered check-in
-- used to escalate on the exact same timeline as if check-in didn't
-- exist, defeating the reason it was built. Fixed by treating renewed
-- REAL activity (last_touch_at/last_motion_at moving past when the
-- cluster was flagged — now a trustworthy signal since the false
-- "heartbeat" bump was removed, see touchDevice()'s doc comment in the
-- victim-app) as an implicit "we're fine", equal in weight to an
-- explicit 'safe' response: a cluster incident whose members have ALL
-- shown real activity since it was flagged is auto-resolved before the
-- escalation check ever runs, rather than escalated on elapsed time
-- alone. This is more realistic than requiring a conscious response —
-- most sleeping-but-fine people will naturally move within the window
-- even without noticing a notification, while someone genuinely
-- unconscious won't move at all. resolved_by stays null, matching the
-- explicit check-in auto-resolve convention. Applies to every cluster
-- incident, not just check-in-gated ones — a high-confidence cluster
-- whose members are all clearly active again shouldn't keep escalating
-- either.
create or replace function fl_escalate_stale_incidents()
returns setof fl_incidents
language plpgsql
security definer
set search_path = public
as $$
begin
  update fl_incidents
    set status = 'resolved', resolved_at = now()
    where source = 'cluster'
      and status in ('new', 'acknowledged')
      and member_device_ids is not null
      and not exists (
        select 1 from fl_devices d
        where d.id = any(fl_incidents.member_device_ids)
          and d.last_touch_at <= coalesce(fl_incidents.checkin_requested_at, fl_incidents.reported_at)
          and d.last_motion_at <= coalesce(fl_incidents.checkin_requested_at, fl_incidents.reported_at)
      );

  return query
  update fl_incidents set
    escalation_level = escalation_level + 1,
    last_escalated_at = now()
  where status = 'new'
    and escalation_level < 3
    and reported_at < now() - (
      case
        when source = 'sos' then interval '3 minutes'
        when source = 'cluster' and confidence = 'high' then interval '3 minutes'
        when source = 'bystander' then interval '5 minutes'
        else interval '10 minutes' -- low-confidence cluster
      end
    ) * (escalation_level + 1)
    and (last_escalated_at is null or last_escalated_at < now() - interval '2 minutes')
  returning *;
end;
$$;

-- ============================================================
-- Row Level Security
-- ============================================================

alter table fl_profiles enable row level security;
alter table fl_devices enable row level security;
alter table fl_risk_zones enable row level security;
alter table fl_incidents enable row level security;
alter table fl_safe_points enable row level security;
alter table fl_sms_fallback_log enable row level security;
alter table fl_zone_exceptions enable row level security;
alter table fl_incident_checkins enable row level security;

-- fl_profiles: an officer can read their own row and every other
-- officer's (dashboard needs to show who resolved what); only an admin
-- edits roles.
--
-- BUGFIX (caught during dashboard verification, 2026-08-31): this policy
-- must NOT query fl_profiles itself in its USING clause — Postgres
-- evaluates that subquery under the SAME policy, i.e. infinite
-- recursion ("infinite recursion detected in policy for relation
-- fl_profiles"), which then also breaks every OTHER table's "officers
-- only" policy (fl_devices, fl_risk_zones, fl_incidents, fl_safe_points,
-- fl_sms_fallback_log) since each of those subqueries fl_profiles too.
-- The RPCs (fl_require_officer() etc.) were never affected — they're
-- SECURITY DEFINER and bypass RLS as the table owner — only direct
-- PostgREST-level policy checks were broken. Fixed by checking the JWT's
-- `is_anonymous` claim instead of re-querying this table: any real
-- (non-anonymous) Supabase Auth session counts as an officer for read
-- purposes, which holds for this app since anonymous sign-in is used
-- exclusively by victim/bystander sessions, never officers.
create policy "fl_profiles: officers read all" on fl_profiles
  for select using (coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) = false);
create policy "fl_profiles: self insert" on fl_profiles
  for insert with check (id = auth.uid());
create policy "fl_profiles: self update" on fl_profiles
  for update using (id = auth.uid());

-- fl_devices: a phone (anon auth session) manages only its own row.
--
-- LOOPHOLE FIX (2026-09-02, privacy): officers no longer get blanket read
-- access to raw device telemetry (the "officers read all" policy that
-- used to sit here). Verified before removing it that no built UI
-- (dashboard, police-app) ever queried fl_devices directly — both only
-- ever consume fl_incidents / the cluster RPC — so this closes the "any
-- valid officer JWT can pull every phone's live location via a raw REST
-- call, unaudited, any time, whether or not there's an active emergency"
-- hole with zero functional impact on what's built. It also narrows
-- fl_incidents.member_device_ids from a fully joinable identity+location
-- record back to an opaque id list for anyone without direct DB access.
create policy "fl_devices: owner manage" on fl_devices
  for all using (owner_id = auth.uid()) with check (owner_id = auth.uid());

-- fl_risk_zones: public read (victim/bystander apps and dashboard all
-- need to know which zones are active); only officers write.
create policy "fl_risk_zones: public read" on fl_risk_zones
  for select using (true);
create policy "fl_risk_zones: officers write" on fl_risk_zones
  for insert with check (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_risk_zones: officers update" on fl_risk_zones
  for update using (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_risk_zones: officers delete" on fl_risk_zones
  for delete using (exists (select 1 from fl_profiles p where p.id = auth.uid()));

-- fl_incidents: direct table writes are intentionally NOT opened up to
-- anon/officer sessions beyond select — all writes go through the
-- SECURITY DEFINER RPCs above so the idempotency/precedence rules can't
-- be bypassed by a client writing the table directly.
create policy "fl_incidents: officers read all" on fl_incidents
  for select using (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_incidents: reporter reads own device incidents" on fl_incidents
  for select using (
    device_id in (select id from fl_devices where owner_id = auth.uid())
  );
-- LOOPHOLE FIX (2026-09-02, part B): victims previously had NO RLS path
-- to read a cluster incident they were a member of at all — only
-- device_id-based SOS incidents were readable (member_device_ids, how
-- cluster rows record affected devices, was never checked). This blocked
-- the check-in flow before it could start, and was a real blind spot on
-- its own regardless.
create policy "fl_incidents: reporter reads cluster incidents as a member" on fl_incidents
  for select using (
    exists (
      select 1 from fl_devices d
      where d.owner_id = auth.uid() and d.id = any(fl_incidents.member_device_ids)
    )
  );

-- fl_zone_exceptions: officers only (both read and write) — see the
-- table's own comment above for why a marked building still gets
-- detected, just always check-in-gated, rather than excluded.
create policy "fl_zone_exceptions: officers read all" on fl_zone_exceptions
  for select using (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_zone_exceptions: officers write" on fl_zone_exceptions
  for insert with check (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_zone_exceptions: officers delete" on fl_zone_exceptions
  for delete using (exists (select 1 from fl_profiles p where p.id = auth.uid()));

-- fl_incident_checkins: officers read all (dashboard/police-app
-- visibility); a device reads only its own responses. No insert policy
-- on purpose — same "all writes through the RPC" pattern as fl_incidents,
-- so fl_respond_checkin is the only path.
create policy "fl_incident_checkins: officers read all" on fl_incident_checkins
  for select using (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_incident_checkins: device reads own responses" on fl_incident_checkins
  for select using (device_id in (select id from fl_devices where owner_id = auth.uid()));

-- fl_safe_points: public read (victims need to see shelters/hospitals on
-- their minimap without logging in as an officer); only officers write.
create policy "fl_safe_points: public read" on fl_safe_points
  for select using (true);
create policy "fl_safe_points: officers write" on fl_safe_points
  for insert with check (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_safe_points: officers update" on fl_safe_points
  for update using (exists (select 1 from fl_profiles p where p.id = auth.uid()));
create policy "fl_safe_points: officers delete" on fl_safe_points
  for delete using (exists (select 1 from fl_profiles p where p.id = auth.uid()));

-- fl_sms_fallback_log: officers only (internal audit trail).
create policy "fl_sms_fallback_log: officers read" on fl_sms_fallback_log
  for select using (exists (select 1 from fl_profiles p where p.id = auth.uid()));

-- RPC execute grants: report/cancel open to any signed-in session
-- (including anonymous victim/bystander sessions); status-transition
-- RPCs are open to call but self-enforce fl_require_officer() internally.
grant execute on function fl_report_incident to authenticated;
grant execute on function fl_cancel_incident to authenticated;
grant execute on function fl_acknowledge_incident to authenticated;
grant execute on function fl_dispatch_incident to authenticated;
grant execute on function fl_resolve_incident to authenticated;
grant execute on function fl_reopen_incident to authenticated;
grant execute on function fl_detect_stillness_clusters to authenticated;
grant execute on function fl_escalate_stale_incidents to authenticated;
grant execute on function fl_respond_checkin to authenticated;

-- ============================================================
-- Realtime
-- ============================================================
alter publication supabase_realtime add table fl_devices;
alter publication supabase_realtime add table fl_incidents;
alter publication supabase_realtime add table fl_incident_checkins;
alter publication supabase_realtime add table fl_safe_points;
alter publication supabase_realtime add table fl_risk_zones;
