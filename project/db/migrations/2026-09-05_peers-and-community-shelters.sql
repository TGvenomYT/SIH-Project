-- ============================================================
-- SafeSphere migration — 2026-09-05
-- Part 2 of 2: victim-to-victim awareness + community shelters
-- ============================================================
-- Additive and idempotent, same constraints as part 1.
--
-- THE PRIVACY PROBLEM BOTH OF THESE SHARE, AND HOW IT'S SOLVED:
-- the obvious shape for "show me what's near me" is an RPC taking a
-- lat/lng from the client. With a PUBLIC anon key and anonymous sign-in,
-- that is a location oracle: anyone can sweep a grid of coordinates and
-- map every stalled victim / every private home offering shelter in a
-- disaster area. That is the same class of hole as the fl_profiles leak
-- fixed on 2026-09-04, and worse in consequence.
--
-- Every lookup below is therefore ANCHORED SERVER-SIDE: the caller passes
-- only their own device id, ownership is checked against auth.uid(), and
-- the search origin is that device's own stored position. A caller can
-- only ever see what is near where they actually are.

-- ────────────────────────────────────────────────────────────
-- 4. Victim-to-victim sync (mutual awareness)
-- ────────────────────────────────────────────────────────────
-- Deliberately mutual: you only see peers if YOU are also stalled, in an
-- armed zone. Beyond matching the "both in a stalled state" intent, it
-- means the cheapest possible attack (spin up an anonymous session and
-- query) returns nothing — you have to actually be a stationary device
-- inside a declared flood zone for 20+ minutes to see anything at all.
--
-- Coordinates come back snapped to a ~55m grid and distances bucketed to
-- 25m: enough to know someone is stuck in the building across the road,
-- not enough to point at a person.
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
  -- RETURNS TABLE output names (id, label, status, lat, lng, …) are also
  -- column names on the tables queried below, and PL/pgSQL resolves a
  -- bare reference to the OUT parameter first: "column reference \"id\"
  -- is ambiguous" at runtime, not at create time. Caught by live E2E, not
  -- by the SQL smoke test, because the failure needs a real call with
  -- rows to hit. Resolve every ambiguous name to the COLUMN — nothing
  -- here ever reads an OUT parameter, it all goes through RETURN QUERY.
  #variable_conflict use_column
declare
  v_me fl_devices%rowtype;
  v_radius int := least(greatest(coalesce(p_radius_m, 150), 50), 300);
  v_min_still constant int := 20;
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

  -- gate 2: mutual — the caller must itself be stalled
  if not exists (select 1 from fl_stalled_devices(v_me.zone, v_min_still) s where s.id = v_me.id) then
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
      and fl_haversine_m(v_me.lat, v_me.lng, d.lat, d.lng) <= v_radius;
end;
$$;

-- ────────────────────────────────────────────────────────────
-- 5. Community shelters (peer-to-peer support)
-- ────────────────────────────────────────────────────────────
-- Separate from fl_safe_points on purpose: those are authority-placed
-- public infrastructure (officer-writable, world-readable). These are
-- private homes, and their exact location is not public information —
-- it is disclosed to one requester at a time, by the owner, on approval.
create table if not exists fl_community_shelters (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users (id) on delete cascade,
  device_id uuid references fl_devices (id) on delete set null,
  label text not null,
  zone text,
  lat double precision not null,
  lng double precision not null,
  capacity int check (capacity is null or capacity between 1 and 500),
  status text not null default 'available' check (status in ('available', 'busy', 'closed')),
  contact_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists fl_community_shelters_owner_idx on fl_community_shelters (owner_id);
create index if not exists fl_community_shelters_zone_idx on fl_community_shelters (zone);

drop trigger if exists fl_community_shelters_set_updated_at on fl_community_shelters;
create trigger fl_community_shelters_set_updated_at
  before update on fl_community_shelters
  for each row execute function fl_set_updated_at();

create table if not exists fl_shelter_requests (
  id uuid primary key default gen_random_uuid(),
  shelter_id uuid not null references fl_community_shelters (id) on delete cascade,
  requester_owner_id uuid not null references auth.users (id) on delete cascade,
  requester_device_id uuid references fl_devices (id) on delete set null,
  party_size int not null default 1 check (party_size between 1 and 50),
  note text,
  -- snapshot of how far the requester was when they asked, so the owner
  -- has useful context without any live tracking of a stranger.
  requester_distance_m int,
  status text not null default 'pending'
    check (status in ('pending', 'approved', 'denied', 'cancelled')),
  requested_at timestamptz not null default now(),
  responded_at timestamptz
);

create index if not exists fl_shelter_requests_shelter_idx on fl_shelter_requests (shelter_id);
create index if not exists fl_shelter_requests_requester_idx on fl_shelter_requests (requester_owner_id);
-- one open ask per person per shelter — a panicking user tapping twice
-- must not spam the homeowner with duplicates.
create unique index if not exists fl_shelter_requests_one_pending
  on fl_shelter_requests (shelter_id, requester_owner_id) where status = 'pending';

alter table fl_community_shelters enable row level security;
alter table fl_shelter_requests enable row level security;

-- No public SELECT on shelters: discovery goes through
-- fl_nearby_shelters() so coordinates are obscured until approval.
drop policy if exists "fl_community_shelters: owner manage" on fl_community_shelters;
create policy "fl_community_shelters: owner manage" on fl_community_shelters
  for all using (owner_id = auth.uid()) with check (owner_id = auth.uid());

-- Officers can see that community capacity exists (for coordination),
-- and this is a real-officer-only policy: BOTH clauses, per the
-- 2026-09-04 lesson in db/README.md.
drop policy if exists "fl_community_shelters: officers read all" on fl_community_shelters;
create policy "fl_community_shelters: officers read all" on fl_community_shelters
  for select using (
    auth.role() = 'authenticated'
    and coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) = false
  );

drop policy if exists "fl_shelter_requests: requester reads own" on fl_shelter_requests;
create policy "fl_shelter_requests: requester reads own" on fl_shelter_requests
  for select using (requester_owner_id = auth.uid());

drop policy if exists "fl_shelter_requests: owner reads for own shelters" on fl_shelter_requests;
create policy "fl_shelter_requests: owner reads for own shelters" on fl_shelter_requests
  for select using (
    exists (select 1 from fl_community_shelters s where s.id = shelter_id and s.owner_id = auth.uid())
  );
-- Writes are RPC-only (below) so status transitions and capacity
-- bookkeeping can't be bypassed by a direct table write.

-- ── Owner-side RPCs ─────────────────────────────────────────
-- Register/update in one call: one shelter per household account, so a
-- re-register from the same phone edits the existing row instead of
-- littering the map with duplicates of the same house.
create or replace function fl_register_shelter(
  p_device_id uuid,
  p_label text,
  p_lat double precision,
  p_lng double precision,
  p_zone text default null,
  p_capacity int default null,
  p_contact_note text default null
) returns fl_community_shelters
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_community_shelters;
begin
  if auth.uid() is null then
    raise exception 'sign-in required';
  end if;
  if p_device_id is not null and not exists (
    select 1 from fl_devices d where d.id = p_device_id and d.owner_id = auth.uid()
  ) then
    raise exception 'not your device';
  end if;

  update fl_community_shelters
     set label = coalesce(nullif(btrim(p_label), ''), label),
         lat = p_lat,
         lng = p_lng,
         zone = coalesce(p_zone, zone),
         capacity = p_capacity,
         contact_note = p_contact_note,
         device_id = coalesce(p_device_id, device_id),
         status = case when status = 'closed' then 'available' else status end
   where owner_id = auth.uid()
  returning * into v_row;

  if not found then
    insert into fl_community_shelters (owner_id, device_id, label, zone, lat, lng, capacity, contact_note)
    values (auth.uid(), p_device_id, coalesce(nullif(btrim(p_label), ''), 'Community shelter'),
            p_zone, p_lat, p_lng, p_capacity, p_contact_note)
    returning * into v_row;
  end if;

  return v_row;
end;
$$;

create or replace function fl_set_shelter_status(p_shelter_id uuid, p_status text)
returns fl_community_shelters
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_community_shelters;
begin
  if p_status not in ('available', 'busy', 'closed') then
    raise exception 'invalid status';
  end if;
  update fl_community_shelters
     set status = p_status
   where id = p_shelter_id and owner_id = auth.uid()
  returning * into v_row;
  if not found then
    raise exception 'not your shelter';
  end if;
  return v_row;
end;
$$;

-- ── Requester-side discovery ────────────────────────────────
-- Obscured by default: label is generic and coordinates are snapped to a
-- ~220m grid until the owner approves this specific requester, at which
-- point the real label, exact position and contact note are returned to
-- that requester only. Closed shelters are never listed.
create or replace function fl_nearby_shelters(p_device_id uuid, p_radius_m int default 3000)
returns table (
  id uuid,
  label text,
  status text,
  capacity int,
  lat double precision,
  lng double precision,
  distance_m int,
  exact boolean,
  contact_note text,
  my_request_status text
)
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
declare
  v_me fl_devices%rowtype;
  v_radius int := least(greatest(coalesce(p_radius_m, 3000), 200), 10000);
begin
  select * into v_me from fl_devices where id = p_device_id;
  if not found then
    raise exception 'unknown device';
  end if;
  if v_me.owner_id is distinct from auth.uid() then
    raise exception 'not your device';
  end if;

  return query
    with mine as (
      select r.shelter_id, r.status
      from fl_shelter_requests r
      where r.requester_owner_id = auth.uid()
        and r.status in ('pending', 'approved', 'denied')
    )
    select
      s.id,
      case when m.status = 'approved' then s.label else 'Community shelter' end,
      s.status,
      s.capacity,
      case when m.status = 'approved' then s.lat
           else (round((s.lat / 0.002)::numeric) * 0.002)::double precision end,
      case when m.status = 'approved' then s.lng
           else (round((s.lng / 0.002)::numeric) * 0.002)::double precision end,
      (round(fl_haversine_m(v_me.lat, v_me.lng, s.lat, s.lng)::numeric / 50) * 50)::int,
      -- coalesce, because a LEFT JOIN with no request makes this NULL,
      -- and a null `exact` reads as "unknown" to a client that then has
      -- to guess whether the coordinates it got are real.
      coalesce(m.status = 'approved', false),
      case when m.status = 'approved' then s.contact_note else null end,
      m.status
    from fl_community_shelters s
    left join mine m on m.shelter_id = s.id
    where s.status <> 'closed'
      and s.owner_id <> auth.uid()
      and fl_haversine_m(v_me.lat, v_me.lng, s.lat, s.lng) <= v_radius
    order by 7;
end;
$$;

create or replace function fl_request_shelter(
  p_shelter_id uuid,
  p_device_id uuid,
  p_party_size int default 1,
  p_note text default null
) returns fl_shelter_requests
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_shelter_requests;
  v_me fl_devices%rowtype;
  v_shelter fl_community_shelters;
  v_distance int;
begin
  if auth.uid() is null then
    raise exception 'sign-in required';
  end if;
  select * into v_shelter from fl_community_shelters where id = p_shelter_id;
  if not found then
    raise exception 'unknown shelter';
  end if;
  if v_shelter.owner_id = auth.uid() then
    raise exception 'cannot request your own shelter';
  end if;
  if v_shelter.status = 'closed' then
    raise exception 'shelter is closed';
  end if;

  if p_device_id is not null then
    select * into v_me from fl_devices where id = p_device_id and owner_id = auth.uid();
    if found then
      v_distance := (round(fl_haversine_m(v_me.lat, v_me.lng, v_shelter.lat, v_shelter.lng)::numeric / 50) * 50)::int;
    end if;
  end if;

  -- An existing pending ask is reused, not duplicated (see the partial
  -- unique index) — a re-tap refreshes party size/note instead of
  -- erroring at the user in the middle of an emergency.
  update fl_shelter_requests
     set party_size = greatest(1, least(coalesce(p_party_size, 1), 50)),
         note = p_note,
         requester_distance_m = coalesce(v_distance, requester_distance_m),
         requested_at = now()
   where shelter_id = p_shelter_id
     and requester_owner_id = auth.uid()
     and status = 'pending'
  returning * into v_row;

  if not found then
    insert into fl_shelter_requests (
      shelter_id, requester_owner_id, requester_device_id, party_size, note, requester_distance_m
    ) values (
      p_shelter_id, auth.uid(), p_device_id,
      greatest(1, least(coalesce(p_party_size, 1), 50)), p_note, v_distance
    )
    returning * into v_row;
  end if;

  return v_row;
end;
$$;

create or replace function fl_cancel_shelter_request(p_request_id uuid)
returns fl_shelter_requests
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_shelter_requests;
begin
  update fl_shelter_requests
     set status = 'cancelled', responded_at = now()
   where id = p_request_id
     and requester_owner_id = auth.uid()
     and status = 'pending'
  returning * into v_row;
  if not found then
    raise exception 'no pending request to cancel';
  end if;
  return v_row;
end;
$$;

-- Owner approves/denies one specific request. Approval is what discloses
-- the exact address, and only to that requester (see fl_nearby_shelters).
-- When approved guests reach capacity the shelter flips to 'busy'
-- automatically — a homeowner in a flood should not have to remember to
-- do that bookkeeping themselves.
create or replace function fl_respond_shelter_request(p_request_id uuid, p_approve boolean)
returns fl_shelter_requests
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row fl_shelter_requests;
  v_shelter fl_community_shelters;
  v_taken int;
begin
  select r.* into v_row
  from fl_shelter_requests r
  join fl_community_shelters s on s.id = r.shelter_id
  where r.id = p_request_id and s.owner_id = auth.uid()
  for update of r;

  if not found then
    raise exception 'not your shelter request';
  end if;
  if v_row.status <> 'pending' then
    return v_row;   -- idempotent: already answered, don't flip it back
  end if;

  update fl_shelter_requests
     set status = case when p_approve then 'approved' else 'denied' end,
         responded_at = now()
   where id = p_request_id
  returning * into v_row;

  if p_approve then
    select * into v_shelter from fl_community_shelters where id = v_row.shelter_id;
    if v_shelter.capacity is not null then
      select coalesce(sum(party_size), 0) into v_taken
      from fl_shelter_requests
      where shelter_id = v_row.shelter_id and status = 'approved';
      if v_taken >= v_shelter.capacity and v_shelter.status = 'available' then
        update fl_community_shelters set status = 'busy' where id = v_shelter.id;
      end if;
    end if;
  end if;

  return v_row;
end;
$$;

-- Owner's inbox. A plain select would work through RLS, but this keeps
-- the requester's identity out of the app entirely — the owner sees an
-- anonymous ask: how many people, how far away, what they said.
create or replace function fl_my_shelter_requests()
returns table (
  id uuid,
  shelter_id uuid,
  party_size int,
  note text,
  requester_distance_m int,
  status text,
  requested_at timestamptz
)
language sql
stable
security definer
set search_path = public
as $$
  select r.id, r.shelter_id, r.party_size, r.note, r.requester_distance_m, r.status, r.requested_at
  from fl_shelter_requests r
  join fl_community_shelters s on s.id = r.shelter_id
  where s.owner_id = auth.uid()
  order by (r.status = 'pending') desc, r.requested_at desc;
$$;
