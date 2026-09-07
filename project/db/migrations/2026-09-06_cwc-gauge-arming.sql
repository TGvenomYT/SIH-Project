-- ============================================================
-- SafeSphere migration — CWC flood gauges drive Layer-1 arming
-- ============================================================
-- WHY
--
-- Layer-1 stillness clustering only ever fires inside a zone marked
-- active in fl_risk_zones (loophole fix #1, the thing that stops an
-- office full of still phones becoming a distress cluster). Until now
-- that switch was flipped BY HAND by an officer. That makes the whole
-- false-positive story depend on someone remembering to arm a ward when
-- it floods and disarm it when it doesn't.
--
-- The Central Water Commission publishes live river-gauge status for its
-- flood forecasting network — per station: NORMAL / WARNING / DANGER /
-- EXTREME, plus trend and current level. Feeding that in means stillness
-- detection stands by until real water is actually rising, and the
-- authority's own data decides when.
--
-- Source: https://ffs.india-water.gov.in/ffm/api/station-water-level-above-warning/
-- (public, unauthenticated, robots.txt "Disallow:" i.e. crawling allowed;
-- the crawler identifies itself and polls every 15 minutes against an
-- hourly-updated feed.)
--
-- WHAT THIS DOES *NOT* CLAIM
--
-- It does not make false positives zero. It removes one whole class of
-- them — a ward that is not flooding at all can no longer raise a
-- cluster, without anyone having to remember anything. What remains is
-- the harder class this system already handles differently: people who
-- are still, at night, INSIDE a genuinely flooding ward — hotels,
-- hospitals, sleeping households. Those are what the check-in gate,
-- fl_zone_exceptions and night tiering exist for, and this changes none
-- of that. CWC's network is also river-gauge based and sparse (~200
-- forecast stations nationally), so urban pluvial flooding may not show
-- up in it at all; officers keep the manual switch for exactly that.

-- ── The gauges themselves ───────────────────────────────────
create table if not exists fl_flood_gauges (
  station_code text primary key,
  name text,
  river text,
  state text,
  district text,
  lat double precision,
  lng double precision,
  warning_level double precision,
  danger_level double precision,
  source text not null default 'cwc-ffs',
  updated_at timestamptz not null default now()
);

-- ── Append-only observation log ─────────────────────────────
-- Kept as history rather than a single current-value column so an
-- officer can see how the river behaved, and so a wrong auto-arm can be
-- explained afterwards instead of guessed at.
create table if not exists fl_gauge_readings (
  id bigint generated always as identity primary key,
  station_code text not null,
  status text not null check (status in ('NORMAL', 'WARNING', 'DANGER', 'EXTREME')),
  trend text check (trend in ('RISING', 'FALLING', 'STEADY', 'UNKNOWN')),
  value double precision,
  observed_at timestamptz not null default now(),
  source text not null default 'cwc-ffs'
);

create index if not exists fl_gauge_readings_station_idx
  on fl_gauge_readings (station_code, observed_at desc);

-- ── Which gauges govern which ward ──────────────────────────
-- Deliberately an explicit mapping an officer makes, not a geometric
-- guess. Which gauge governs a ward is local hydrological knowledge —
-- the nearest station by straight-line distance is frequently the wrong
-- one (wrong river, wrong side of a barrage, upstream of a confluence).
create table if not exists fl_zone_gauges (
  zone text not null references fl_risk_zones (zone) on delete cascade,
  station_code text not null,
  -- how far ahead of the gauge this ward floods; DANGER upstream may mean
  -- trouble here in a few hours, which is exactly when to start watching.
  arm_on text not null default 'WARNING' check (arm_on in ('WARNING', 'DANGER')),
  added_by uuid references fl_profiles (id),
  added_at timestamptz not null default now(),
  primary key (zone, station_code)
);

-- ── Arming provenance on the zone itself ────────────────────
alter table fl_risk_zones
  add column if not exists armed_source text not null default 'officer'
    check (armed_source in ('officer', 'gauge')),
  add column if not exists auto_armed_at timestamptz,
  add column if not exists gauge_status_at timestamptz;

comment on column fl_risk_zones.armed_source is
  'Who armed this zone. The gauge feed may only ever auto-disarm what it armed itself — an officer''s decision is never undone by a machine.';

-- ── Ingest ──────────────────────────────────────────────────
-- The crawler is deliberately thin: fetch CWC, post the rows here. All
-- policy lives in SQL so it can be read, tested and changed without
-- redeploying a scraper.
create or replace function fl_ingest_gauge_readings(p_readings jsonb)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int := 0;
begin
  insert into fl_gauge_readings (station_code, status, trend, value, source)
  select r ->> 'station_code',
         upper(coalesce(r ->> 'status', 'NORMAL')),
         -- An unrecognised trend must not fail the CHECK and take the
         -- whole batch of river levels down with it; the level and status
         -- are what matter, trend is decoration.
         case upper(coalesce(r ->> 'trend', 'UNKNOWN'))
           when 'RISING' then 'RISING' when 'FALLING' then 'FALLING'
           when 'STEADY' then 'STEADY' else 'UNKNOWN'
         end,
         (r ->> 'value')::double precision,
         coalesce(r ->> 'source', 'cwc-ffs')
  from jsonb_array_elements(p_readings) r
  where r ->> 'station_code' is not null
    and upper(coalesce(r ->> 'status', 'NORMAL')) in ('NORMAL', 'WARNING', 'DANGER', 'EXTREME');

  get diagnostics v_count = row_count;

  -- Any station we hear about exists, even if we have no metadata for it
  -- yet — the mapping UI needs something to offer officers.
  insert into fl_flood_gauges (station_code)
  select distinct r ->> 'station_code'
  from jsonb_array_elements(p_readings) r
  where r ->> 'station_code' is not null
  on conflict (station_code) do nothing;

  return v_count;
end;
$$;

-- ── Arming policy ───────────────────────────────────────────
-- Called right after ingest. Idempotent and safe to call redundantly,
-- same contract as the other "background job" functions here.
--
-- Three rules that matter more than the mechanism:
--
-- 1. NEVER auto-disarm a zone an officer armed. armed_source is checked
--    on the way out, not just on the way in.
-- 2. NEVER disarm on missing or stale data. A feed that goes quiet must
--    leave the system exactly as it was — the failure mode of "CWC is
--    down so we stopped looking for victims" is unacceptable, whereas
--    "we kept watching a ward that had already drained" costs nothing
--    but some officer attention.
-- 3. Disarm LATE. A river dropping below warning level does not mean the
--    streets are dry or that anyone trapped has got out, so a
--    gauge-armed zone stays armed for a further grace period after the
--    gauge goes normal.
create or replace function fl_apply_gauge_arming(
  p_stale_hours int default 3,
  p_disarm_grace_hours int default 6
)
returns table (zone text, action text, reason text)
language plpgsql
security definer
set search_path = public
as $$
  #variable_conflict use_column
declare
  v_zone record;
  v_worst text;
  v_last_seen timestamptz;
  v_severity text;
begin
  for v_zone in select * from fl_risk_zones loop
    -- worst CURRENT status across the gauges an officer mapped to this
    -- ward, using only each gauge's latest fresh reading
    select max(case latest.status
                 when 'EXTREME' then 4 when 'DANGER' then 3
                 when 'WARNING' then 2 else 1 end),
           max(latest.observed_at)
      into v_worst, v_last_seen
    from fl_zone_gauges zg
    join lateral (
      select gr.status, gr.observed_at
      from fl_gauge_readings gr
      where gr.station_code = zg.station_code
      order by gr.observed_at desc
      limit 1
    ) latest on true
    where zg.zone = v_zone.zone
      and latest.observed_at > now() - (p_stale_hours || ' hours')::interval
      and (case latest.status when 'EXTREME' then 4 when 'DANGER' then 3 when 'WARNING' then 2 else 1 end)
          >= (case zg.arm_on when 'DANGER' then 3 else 2 end);

    if v_last_seen is null then
      -- No mapped gauge, or nothing fresh enough to act on. Rule 2:
      -- change nothing at all.
      continue;
    end if;

    v_severity := case v_worst::int when 4 then 'severe' when 3 then 'severe' else 'warning' end;

    if not v_zone.active then
      update fl_risk_zones
         set active = true,
             severity = v_severity,
             armed_source = 'gauge',
             auto_armed_at = now(),
             gauge_status_at = v_last_seen
       where zone = v_zone.zone;
      return query select v_zone.zone, 'armed'::text,
                          format('CWC gauge at %s level', v_severity);
    else
      update fl_risk_zones
         set severity = greatest(severity, v_severity),   -- never quietly downgrade
             gauge_status_at = v_last_seen
       where zone = v_zone.zone;
    end if;
  end loop;

  -- Stand-down pass: only zones this function armed, only once every
  -- mapped gauge has been normal for the whole grace window.
  for v_zone in
    select z.* from fl_risk_zones z
    where z.active
      and z.armed_source = 'gauge'
      and exists (select 1 from fl_zone_gauges g where g.zone = z.zone)
      and not exists (
        select 1
        from fl_zone_gauges zg
        join fl_gauge_readings gr on gr.station_code = zg.station_code
        where zg.zone = z.zone
          and gr.status in ('WARNING', 'DANGER', 'EXTREME')
          and gr.observed_at > now() - (p_disarm_grace_hours || ' hours')::interval
      )
      -- and we have actually heard from those gauges recently, so this
      -- is real quiet rather than a dead feed
      and exists (
        select 1
        from fl_zone_gauges zg
        join fl_gauge_readings gr on gr.station_code = zg.station_code
        where zg.zone = z.zone
          and gr.observed_at > now() - (p_stale_hours || ' hours')::interval
      )
  loop
    update fl_risk_zones
       set active = false,
           armed_source = 'gauge',
           auto_armed_at = null
     where zone = v_zone.zone;
    return query select v_zone.zone, 'stood down'::text,
                        format('all mapped gauges normal for %s h', p_disarm_grace_hours);
  end loop;
end;
$$;

-- ── Read model for the dashboard ────────────────────────────
create or replace function fl_zone_gauge_status()
returns table (
  zone text,
  station_code text,
  gauge_name text,
  arm_on text,
  status text,
  trend text,
  value double precision,
  observed_at timestamptz,
  stale boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select zg.zone,
         zg.station_code,
         g.name,
         zg.arm_on,
         latest.status,
         latest.trend,
         latest.value,
         latest.observed_at,
         latest.observed_at < now() - interval '3 hours'
  from fl_zone_gauges zg
  left join fl_flood_gauges g on g.station_code = zg.station_code
  left join lateral (
    select gr.status, gr.trend, gr.value, gr.observed_at
    from fl_gauge_readings gr
    where gr.station_code = zg.station_code
    order by gr.observed_at desc
    limit 1
  ) latest on true
  order by zg.zone, zg.station_code;
$$;

-- ── RLS ─────────────────────────────────────────────────────
alter table fl_flood_gauges enable row level security;
alter table fl_gauge_readings enable row level security;
alter table fl_zone_gauges enable row level security;

-- Gauge data is public information published by a government agency;
-- victims' apps read it for the same reason officers do.
drop policy if exists "fl_flood_gauges: public read" on fl_flood_gauges;
create policy "fl_flood_gauges: public read" on fl_flood_gauges for select using (true);
drop policy if exists "fl_gauge_readings: public read" on fl_gauge_readings;
create policy "fl_gauge_readings: public read" on fl_gauge_readings for select using (true);
drop policy if exists "fl_zone_gauges: public read" on fl_zone_gauges;
create policy "fl_zone_gauges: public read" on fl_zone_gauges for select using (true);

-- Only real officers decide which gauge governs which ward.
drop policy if exists "fl_zone_gauges: officers write" on fl_zone_gauges;
create policy "fl_zone_gauges: officers write" on fl_zone_gauges
  for insert with check (exists (select 1 from fl_profiles p where p.id = auth.uid()));
drop policy if exists "fl_zone_gauges: officers update" on fl_zone_gauges;
create policy "fl_zone_gauges: officers update" on fl_zone_gauges
  for update using (exists (select 1 from fl_profiles p where p.id = auth.uid()));
drop policy if exists "fl_zone_gauges: officers delete" on fl_zone_gauges;
create policy "fl_zone_gauges: officers delete" on fl_zone_gauges
  for delete using (exists (select 1 from fl_profiles p where p.id = auth.uid()));

-- Writes to readings/gauges go through fl_ingest_gauge_readings (SECURITY
-- DEFINER), called by the crawler with the service role key. No direct
-- insert policy on purpose: nothing that isn't the crawler should be able
-- to fabricate a river level, since a fabricated DANGER reading arms a
-- ward and a fabricated NORMAL one can stand it down.

-- ── Lazy metadata enrichment ────────────────────────────────
-- The CWC station master is ~168,000 rows (it covers every hydrological
-- site in the country, not just the ~200 flood-forecast stations), so
-- mirroring it wholesale is neither necessary nor polite. The crawler
-- instead looks up the handful of station codes it has actually seen,
-- a few per cycle, and fills in the human-readable name an officer needs
-- in order to map a gauge to a ward.
create or replace function fl_upsert_gauge_meta(p_gauges jsonb)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int := 0;
begin
  insert into fl_flood_gauges (station_code, name, river, state, district, lat, lng, warning_level, danger_level, updated_at)
  select g ->> 'station_code',
         nullif(g ->> 'name', ''),
         nullif(g ->> 'river', ''),
         nullif(g ->> 'state', ''),
         nullif(g ->> 'district', ''),
         (g ->> 'lat')::double precision,
         (g ->> 'lng')::double precision,
         (g ->> 'warning_level')::double precision,
         (g ->> 'danger_level')::double precision,
         now()
  from jsonb_array_elements(p_gauges) g
  where g ->> 'station_code' is not null
  on conflict (station_code) do update set
    name = coalesce(excluded.name, fl_flood_gauges.name),
    river = coalesce(excluded.river, fl_flood_gauges.river),
    state = coalesce(excluded.state, fl_flood_gauges.state),
    district = coalesce(excluded.district, fl_flood_gauges.district),
    lat = coalesce(excluded.lat, fl_flood_gauges.lat),
    lng = coalesce(excluded.lng, fl_flood_gauges.lng),
    warning_level = coalesce(excluded.warning_level, fl_flood_gauges.warning_level),
    danger_level = coalesce(excluded.danger_level, fl_flood_gauges.danger_level),
    updated_at = now();

  get diagnostics v_count = row_count;
  return v_count;
end;
$$;
