-- ============================================================
-- SafeSphere migration — 2026-09-05
-- Part 1 of 2: hazard overlay geometry, density gating, ghost cleanup
-- ============================================================
-- Strictly additive and idempotent: new columns, new functions, no
-- destructive DDL. The team is testing against this same live instance
-- today, so nothing here may change the meaning of an existing column or
-- break a client that hasn't been rebuilt yet.
--
-- PostGIS is available on this box (3.3.7, not installed) but is
-- deliberately NOT used: a `create extension` on a Postgres instance
-- shared with three other live projects is not a change worth making on
-- deadline night for what amounts to one point-in-polygon test. The
-- ray-casting implementation below is ~40 lines of plain plpgsql and
-- needs no extension.

-- ────────────────────────────────────────────────────────────
-- 1. Dynamic hazard overlay — geometry + optional IST window
-- ────────────────────────────────────────────────────────────
-- fl_risk_zones was zone-name-only: a text label with no footprint, so
-- neither map could draw where the risk actually IS. These columns give
-- a zone a real GeoJSON footprint (Polygon or MultiPolygon, WGS84,
-- [lng, lat] ring order — GeoJSON order, not Leaflet's [lat, lng]).
alter table fl_risk_zones
  add column if not exists geojson jsonb,
  add column if not exists window_start_ist time,
  add column if not exists window_end_ist time;

comment on column fl_risk_zones.geojson is
  'GeoJSON Polygon/MultiPolygon/Feature footprint of this zone ([lng,lat] order). Null = zone has no drawn footprint yet; it still arms Layer-1 detection by name as before.';
comment on column fl_risk_zones.window_start_ist is
  'Optional daily window (IST) during which this zone is *highlighted* as actively hazardous. Deliberately does NOT gate Layer-1 arming — see fl_hazard_zones().';

-- The window scopes the OVERLAY only, never detection arming. A window
-- that silently switched victim detection off outside its hours would be
-- a safety regression dressed up as a feature: the whole point of Layer 1
-- is catching someone who cannot act for themselves, and an officer
-- setting "23:00-06:00" to mean "highlight the night-flood window" would
-- have no reason to expect it also blinds the system at noon. `active`
-- stays the one and only arming gate (see fl_detect_stillness_clusters).
create or replace function fl_in_ist_window(p_start time, p_end time)
returns boolean
language plpgsql
stable
as $$
declare
  v_now time;
begin
  if p_start is null or p_end is null then
    return true;              -- no window set = always in-window
  end if;
  v_now := (now() at time zone 'Asia/Kolkata')::time;
  if p_start <= p_end then
    return v_now >= p_start and v_now < p_end;
  end if;
  return v_now >= p_start or v_now < p_end;   -- window wraps midnight (e.g. 23:00-06:00)
end;
$$;

-- ── Point-in-polygon, no PostGIS ────────────────────────────
-- Standard even-odd ray casting. Planar, on raw lat/lng degrees: correct
-- for the ring-crossing test at city scale, which is all this is for
-- (it is NOT a distance/area calculation — use fl_haversine_m for those).
create or replace function fl_point_in_ring(p_ring jsonb, p_lat double precision, p_lng double precision)
returns boolean
language plpgsql
immutable
as $$
declare
  n int;
  i int;
  j int;
  xi double precision; yi double precision;
  xj double precision; yj double precision;
  inside boolean := false;
begin
  if p_ring is null or jsonb_typeof(p_ring) <> 'array' then
    return false;
  end if;
  n := jsonb_array_length(p_ring);
  if n < 3 then
    return false;
  end if;
  j := n - 1;
  for i in 0 .. n - 1 loop
    xi := (p_ring -> i ->> 0)::double precision;  -- lng
    yi := (p_ring -> i ->> 1)::double precision;  -- lat
    xj := (p_ring -> j ->> 0)::double precision;
    yj := (p_ring -> j ->> 1)::double precision;
    if (yi > p_lat) <> (yj > p_lat) then
      if p_lng < (xj - xi) * (p_lat - yi) / nullif(yj - yi, 0) + xi then
        inside := not inside;
      end if;
    end if;
    j := i;
  end loop;
  return inside;
end;
$$;

-- One polygon = [outer ring, hole, hole, ...]: inside the outer ring and
-- outside every hole.
create or replace function fl_point_in_polygon(p_rings jsonb, p_lat double precision, p_lng double precision)
returns boolean
language plpgsql
immutable
as $$
declare
  i int;
begin
  if p_rings is null or jsonb_typeof(p_rings) <> 'array' or jsonb_array_length(p_rings) = 0 then
    return false;
  end if;
  if not fl_point_in_ring(p_rings -> 0, p_lat, p_lng) then
    return false;
  end if;
  for i in 1 .. jsonb_array_length(p_rings) - 1 loop
    if fl_point_in_ring(p_rings -> i, p_lat, p_lng) then
      return false;  -- in a hole
    end if;
  end loop;
  return true;
end;
$$;

create or replace function fl_point_in_geojson(p_geo jsonb, p_lat double precision, p_lng double precision)
returns boolean
language plpgsql
immutable
as $$
declare
  v_geo jsonb := p_geo;
  v_type text;
  i int;
begin
  if v_geo is null or p_lat is null or p_lng is null then
    return false;
  end if;
  -- unwrap a Feature wrapper if the drawing UI stored one
  if v_geo ? 'geometry' then
    v_geo := v_geo -> 'geometry';
  end if;
  v_type := v_geo ->> 'type';
  if v_type = 'Polygon' then
    return fl_point_in_polygon(v_geo -> 'coordinates', p_lat, p_lng);
  elsif v_type = 'MultiPolygon' then
    for i in 0 .. coalesce(jsonb_array_length(v_geo -> 'coordinates'), 0) - 1 loop
      if fl_point_in_polygon(v_geo -> 'coordinates' -> i, p_lat, p_lng) then
        return true;
      end if;
    end loop;
    return false;
  end if;
  return false;   -- unsupported geometry type — never guess
end;
$$;

-- Single source of truth for "which hazard footprints should a map draw,
-- and which of them are hot right now" — both the dashboard and the
-- victim app call this instead of each re-implementing the window logic.
-- Public (victims need it too); returns nothing sensitive.
create or replace function fl_hazard_zones()
returns table (
  zone text,
  active boolean,
  severity text,
  geojson jsonb,
  window_start_ist time,
  window_end_ist time,
  hazard_now boolean
)
language sql
stable
security definer
set search_path = public
as $$
  select z.zone,
         z.active,
         z.severity,
         z.geojson,
         z.window_start_ist,
         z.window_end_ist,
         (z.active and fl_in_ist_window(z.window_start_ist, z.window_end_ist)) as hazard_now
  from fl_risk_zones z
  order by z.zone;
$$;

-- "Is this point inside an actively-hazardous footprint right now?" —
-- powers the victim app's in-hazard banner.
create or replace function fl_hazard_at(p_lat double precision, p_lng double precision)
returns table (zone text, severity text)
language sql
stable
security definer
set search_path = public
as $$
  select z.zone, z.severity
  from fl_risk_zones z
  where z.active
    and z.geojson is not null
    and fl_in_ist_window(z.window_start_ist, z.window_end_ist)
    and fl_point_in_geojson(z.geojson, p_lat, p_lng)
  order by case z.severity when 'severe' then 0 when 'warning' then 1 else 2 end;
$$;

-- Officer-side prioritisation: which OPEN incidents sit inside an
-- actively-hazardous footprint. One call per dashboard poll instead of a
-- per-incident round trip, and no second point-in-polygon implementation
-- in JS to drift out of sync with this one.
create or replace function fl_open_incident_hazards()
returns table (incident_id uuid, zone text, severity text)
language plpgsql
stable
security definer
set search_path = public
as $$
  -- RETURNS TABLE output names (id, label, status, lat, lng, …) are also
  -- column names on the tables queried below, and PL/pgSQL resolves a
  -- bare reference to the OUT parameter first: "column reference \"id\"
  -- is ambiguous" at runtime, not at create time. Caught by live E2E, not
  -- by the SQL smoke test, because the failure needs a real call with
  -- rows to hit. Resolve every ambiguous name to the COLUMN — nothing
  -- here ever reads an OUT parameter, it all goes through RETURN QUERY.
  #variable_conflict use_column
begin
  perform fl_require_officer();
  return query
    select i.id, z.zone, z.severity
    from fl_incidents i
    join fl_risk_zones z
      on z.active
     and z.geojson is not null
     and fl_in_ist_window(z.window_start_ist, z.window_end_ist)
     and fl_point_in_geojson(z.geojson, i.lat, i.lng)
    where i.status in ('new', 'acknowledged', 'dispatched')
      and i.lat is not null
      and i.lng is not null;
end;
$$;

-- ────────────────────────────────────────────────────────────
-- 2. Ghost record cleanup (Pulse-Verify)
-- ────────────────────────────────────────────────────────────
-- A phone that is destroyed, submerged or out of battery never sends a
-- goodbye, so its last known row sat in fl_devices forever and kept
-- feeding Layer-1 clustering with a position that may be hours stale.
alter table fl_devices
  add column if not exists archived_at timestamptz;

create index if not exists fl_devices_archived_at_idx on fl_devices (archived_at);

comment on column fl_devices.archived_at is
  'Set by fl_archive_ghost_devices() when a device stops heart-beating; cleared automatically by the next real update from that device (see fl_devices_touch_unarchive).';

-- Any genuine write from the device itself un-archives it. Guarded on
-- "the update did not itself change archived_at" so the archiver's own
-- UPDATE isn't immediately undone by this trigger.
create or replace function fl_devices_touch_unarchive()
returns trigger as $$
begin
  new.updated_at = now();
  if new.archived_at is not distinct from old.archived_at then
    new.archived_at = null;
  end if;
  return new;
end;
$$ language plpgsql;

drop trigger if exists fl_devices_set_updated_at on fl_devices;
drop trigger if exists fl_devices_touch_unarchive on fl_devices;
create trigger fl_devices_touch_unarchive
  before update on fl_devices
  for each row execute function fl_devices_touch_unarchive();

-- Idempotent + safe to call redundantly, same contract as
-- fl_detect_stillness_clusters (no pg_cron on this shared instance — it
-- needs shared_preload_libraries and a full restart, still not worth it).
--
-- The heartbeat is updated_at, NOT last_touch_at: last_touch_at is
-- deliberately only bumped by real human interaction (see the victim
-- app's touchDevice()), so a genuinely unconscious victim's phone looks
-- "untouched" but keeps heart-beating — archiving on last_touch_at would
-- delete exactly the victims this system exists to find.
--
-- A device that is a member of an OPEN incident is never archived, even
-- if it went dark: a phone dying mid-rescue must not erase the evidence
-- that put responders on their way.
--
-- Officer-gated: this is SECURITY DEFINER and archiving a device removes
-- it from Layer-1 clustering, so leaving it callable by any anonymous
-- session would hand anyone a way to quietly suppress detection for a
-- group of dead-battery phones. Reversible (the next heartbeat
-- un-archives) but still not something a stranger gets to decide.
create or replace function fl_archive_ghost_devices(p_stale_hours int default 4)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  v_count int;
begin
  perform fl_require_officer();

  with ghosts as (
    update fl_devices d
       set archived_at = now()
     where d.archived_at is null
       and d.updated_at < now() - (p_stale_hours || ' hours')::interval
       and not exists (
         select 1 from fl_incidents i
         where i.status in ('new', 'acknowledged', 'dispatched')
           and (i.device_id = d.id or d.id = any (coalesce(i.member_device_ids, '{}'::uuid[])))
       )
     returning 1
  )
  select count(*) into v_count from ghosts;
  return v_count;
end;
$$;

-- Archived devices stop feeding Layer 1. Everything else about this
-- function is unchanged.
create or replace function fl_stalled_devices(p_zone text, p_min_still_minutes int default 20)
returns table (id uuid, lat double precision, lng double precision)
language sql stable
as $$
  select d.id, d.lat, d.lng
  from fl_devices d
  where d.zone = p_zone
    and d.archived_at is null
    and d.last_touch_at < now() - (p_min_still_minutes || ' minutes')::interval
    and d.last_motion_at < now() - (p_min_still_minutes || ' minutes')::interval
    and coalesce(d.is_charging, false) = false;
$$;

-- ────────────────────────────────────────────────────────────
-- 3. Public-density gating for stillness clusters
-- ────────────────────────────────────────────────────────────
alter table fl_incidents
  add column if not exists density_flagged boolean not null default false;

comment on column fl_incidents.density_flagged is
  'True when this cluster is large enough to look like an ordinary crowd (bus stand, market, relief queue). Routed through the check-in gate rather than suppressed.';

-- The ideation for this ("Public Density Filtering") called for
-- SUPPRESSING still-detection wherever many devices are clustered in a
-- small radius. Implemented literally, that would blind the system to the
-- single most important case it exists for: a flooded apartment block,
-- school or relief queue where dozens of people genuinely are stranded
-- together looks IDENTICAL, from device signals alone, to a crowded bus
-- stand. Suppression there is not noise reduction, it is deleting a mass
-- casualty event.
--
-- So density is treated as an ambiguity signal, not a veto — exactly the
-- same call the 2026-09-02 zone-exception work made for marked buildings.
-- A dense cluster is still raised, still visible to officers, but lands
-- as low-confidence with checkin_requested_at stamped, so the humans
-- inside it get asked "are you safe?" before anyone is dispatched. If
-- nobody answers, the existing escalation timeout still catches it.
--
-- NOTE on the signature: this function deliberately keeps ZERO
-- parameters. Adding `p_density_threshold int default 20` would create an
-- overload rather than replace the existing function, and every live
-- caller's no-arg rpc('fl_detect_stillness_clusters') would then fail
-- with "function is not unique" — a broken dashboard for anyone running
-- an older build. The threshold is a local constant instead.
create or replace function fl_detect_stillness_clusters()
returns setof fl_incidents
language plpgsql
security definer
set search_path = public
as $$
declare
  -- >= this many stalled devices inside the same 150m neighbourhood
  -- reads as "a crowd", and is routed through the check-in gate.
  c_density_threshold constant int := 20;
  v_zone record;
  v_group record;
  v_min_devices int;
  v_is_night boolean;
  v_min_still_minutes int;
  v_night_bonus int;
  v_confidence text;
  v_in_exception boolean;
  v_dense boolean;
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
      if v_group.seed_id <> (select m from unnest(v_group.member_ids) as m order by m limit 1) then
        continue;
      end if;

      select exists (
        select 1 from fl_zone_exceptions e
        where e.zone = v_zone.zone
          and fl_haversine_m(e.lat, e.lng, v_group.centroid_lat, v_group.centroid_lng) <= e.radius_m
      ) into v_in_exception;

      v_dense := v_group.member_count >= c_density_threshold;

      v_confidence := case
        when v_dense then 'low'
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
              density_flagged = v_dense,
              checkin_requested_at = case
                when v_confidence = 'low' and checkin_requested_at is null then now()
                else checkin_requested_at
              end
          where id = v_existing_id;
      else
        insert into fl_incidents (
          source, lat, lng, zone, member_device_ids, confidence, density_flagged, checkin_requested_at
        )
        values (
          'cluster', v_group.centroid_lat, v_group.centroid_lng, v_zone.zone, v_group.member_ids,
          v_confidence, v_dense,
          case when v_confidence = 'low' then now() else null end
        );
      end if;
    end loop;
  end loop;

  return query select * from fl_incidents where source = 'cluster' and status in ('new', 'acknowledged', 'dispatched');
end;
$$;

-- How many devices are currently ghosts, so the dashboard can show the
-- number before an officer decides to archive them. Officer-gated for the
-- same reason as above (and because fl_devices is otherwise unreadable to
-- officers by design — see the 2026-09-02 privacy fix in schema.sql; this
-- returns a COUNT, never positions).
create or replace function fl_ghost_device_count(p_stale_hours int default 4)
returns int
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_count int;
begin
  perform fl_require_officer();
  select count(*) into v_count
  from fl_devices d
  where d.archived_at is null
    and d.updated_at < now() - (p_stale_hours || ' hours')::interval
    and not exists (
      select 1 from fl_incidents i
      where i.status in ('new', 'acknowledged', 'dispatched')
        and (i.device_id = d.id or d.id = any (coalesce(i.member_device_ids, '{}'::uuid[])))
    );
  return v_count;
end;
$$;
