-- ============================================================
-- SafeSphere migration — peer visibility gate, replacing "you must be
-- stalled too" (which shipped 2026-09-05 and was wrong)
-- ============================================================
-- WHAT WAS WRONG
--
-- fl_nearby_stalled_peers required the CALLER to be stalled — no touch and
-- no motion for 20 minutes — before it would show them anyone. The intent
-- was mutual awareness plus anti-scraping. It achieved neither:
--
--   * A real victim looking at the map is, by definition, touching their
--     phone. Their own last_touch_at is seconds old, so they were shown
--     nothing, ever. Verified against three stalled devices 20-60m away:
--     0 results.
--   * An attacker just writes the timestamps. `fl_devices` RLS lets a
--     device owner update its own row, and last_touch_at/last_motion_at
--     are ordinary columns on it. Same account, one PATCH, 14 results.
--
-- So it was pure cost to the people it was built for and no cost at all
-- to the people it was meant to stop.
--
-- WHAT REPLACES IT: PRESENCE, NOT STILLNESS
--
-- You may see stalled neighbours if your own device has been anchored in
-- roughly the same place for a while, OR if you are yourself the subject
-- of an open incident. Both describe someone actually caught in the
-- event; neither requires them to put the phone down.
--
-- The anchor is computed by a trigger from the row's real movement and
-- OVERWRITES whatever the client sent, which is what makes it different
-- in kind from the timestamps it replaces: a device cannot assert its own
-- presence, only demonstrate it by staying put.

alter table fl_devices
  add column if not exists anchor_lat double precision,
  add column if not exists anchor_lng double precision,
  add column if not exists anchor_since timestamptz;

comment on column fl_devices.anchor_since is
  'When this device settled into its current ~200m area. Maintained solely by fl_devices_touch_unarchive(); client writes to it are discarded. See fl_nearby_stalled_peers.';

-- Same trigger function as before (updated_at + un-archive), now also
-- maintaining the presence anchor.
create or replace function fl_devices_touch_unarchive()
returns trigger as $$
begin
  new.updated_at = now();
  if new.archived_at is not distinct from old.archived_at then
    new.archived_at = null;
  end if;

  -- Recomputed from the row's actual movement, never taken from the
  -- client. Moving more than ~200m resets the clock; staying put keeps it.
  if old.anchor_lat is null
     or old.anchor_lng is null
     or old.anchor_since is null
     or fl_haversine_m(old.anchor_lat, old.anchor_lng, new.lat, new.lng) > 200 then
    new.anchor_lat := new.lat;
    new.anchor_lng := new.lng;
    new.anchor_since := now();
  else
    new.anchor_lat := old.anchor_lat;
    new.anchor_lng := old.anchor_lng;
    new.anchor_since := old.anchor_since;
  end if;

  return new;
end;
$$ language plpgsql;

create or replace function fl_devices_set_anchor()
returns trigger as $$
begin
  new.anchor_lat := new.lat;
  new.anchor_lng := new.lng;
  new.anchor_since := now();
  return new;
end;
$$ language plpgsql;

drop trigger if exists fl_devices_set_anchor on fl_devices;
create trigger fl_devices_set_anchor
  before insert on fl_devices
  for each row execute function fl_devices_set_anchor();

-- Existing rows: anchor them where they already are, as of now. They
-- therefore can't query peers for the first 10 minutes, which is correct
-- — nothing is known about how long they've really been there.
update fl_devices
   set anchor_lat = lat, anchor_lng = lng, anchor_since = now()
 where anchor_since is null;

create or replace function fl_nearby_stalled_peers(p_device_id uuid, p_radius_m int default 150)
returns table (
  lat double precision,
  lng double precision,
  distance_m int,
  still_minutes int
)
language plpgsql
stable
security definer
set search_path = public
as $$
  #variable_conflict use_column
declare
  v_me fl_devices%rowtype;
  v_radius int := least(greatest(coalesce(p_radius_m, 150), 50), 300);
  v_min_still constant int := 20;
  -- How long you must have been in one ~200m area before this will show
  -- you anything. Long enough that sweeping a city block by block costs
  -- real time; short enough that anyone actually stranded clears it.
  c_presence_minutes constant int := 10;
  -- Never hand back more than a screenful, whoever is asking.
  c_max_peers constant int := 20;
  v_present boolean;
begin
  select * into v_me from fl_devices where id = p_device_id;
  if not found then
    raise exception 'unknown device';
  end if;
  if v_me.owner_id is distinct from auth.uid() then
    raise exception 'not your device';
  end if;

  -- gate 1: only inside a zone an authority has actually armed
  if not exists (select 1 from fl_risk_zones z where z.zone = v_me.zone and z.active) then
    return;
  end if;

  -- gate 2: presence. Either you have stayed put for a while, or you are
  -- already the subject of an open incident — someone who has just sent
  -- an SOS should not have to wait ten minutes to find out that three
  -- other people are stranded in the same building.
  v_present := v_me.anchor_since is not null
               and v_me.anchor_since <= now() - (c_presence_minutes || ' minutes')::interval;

  if not v_present then
    v_present := exists (
      select 1 from fl_incidents i
      where i.status in ('new', 'acknowledged', 'dispatched')
        and (i.device_id = v_me.id or v_me.id = any (coalesce(i.member_device_ids, '{}'::uuid[])))
    );
  end if;

  if not v_present then
    return;
  end if;

  return query
    select
      (round((d.lat / 0.0005)::numeric) * 0.0005)::double precision,
      (round((d.lng / 0.0005)::numeric) * 0.0005)::double precision,
      (round(fl_haversine_m(v_me.lat, v_me.lng, d.lat, d.lng)::numeric / 25) * 25)::int,
      (extract(epoch from (now() - greatest(d.last_touch_at, d.last_motion_at))) / 60)::int
    from fl_stalled_devices(v_me.zone, v_min_still) s
    join fl_devices d on d.id = s.id
    where d.id <> v_me.id
      and fl_haversine_m(v_me.lat, v_me.lng, d.lat, d.lng) <= v_radius
    order by 3
    limit c_max_peers;
end;
$$;

-- RESIDUAL RISK, stated rather than hidden: anonymous sign-up is open, so
-- a determined attacker can still farm accounts and sweep slowly. What
-- keeps that low-value is the shape of the answer, not the gate — 55m
-- grid, 25m distance buckets, no identifiers, capped count, and only
-- inside a zone an authority has declared an active flood risk. If this
-- ever needs to be airtight, the control that actually works is
-- per-IP/per-account rate limiting at the edge, which Postgres cannot see.
