-- ============================================================
-- SafeSphere migration — resolve each incident's address ONCE
-- ============================================================
-- WHY
--
-- The dashboard and police app show a responder decimal coordinates.
-- Nobody navigates to 11.02015, 76.98020 under pressure — they navigate
-- to "near the Arasur bus stand, Ward 12". Reverse geocoding closes that
-- gap, but WHERE it happens matters:
--
--   * Resolve at read time and every dashboard render spends an API call,
--     which burns any free tier and, worse, shows nothing at all when the
--     network is down — in a product whose entire premise is that the
--     network is down.
--   * Resolve once at write time and the address is stored, costs one
--     call per incident, and is still on screen during a blackout.
--
-- So the address is a stored column, resolved once, exactly like
-- transport and hop_count: written when known, read cheaply forever.
--
-- It is also a HISTORICAL fact. The address of the place a victim was
-- found is what a responder needs, not whatever a geocoder happens to
-- return three days later.
--
-- Nullable by design: an unresolved incident falls back to coordinates.
-- No resolver, no API key, or a dead geocoder degrades the display; it
-- never blocks an incident from being raised.

alter table fl_incidents
  add column if not exists address text,
  -- which geocoder produced it, so a responder can weigh it and so a
  -- provider switch is auditable rather than silent
  add column if not exists address_source text
    check (address_source is null or address_source in ('mappls', 'nominatim', 'manual')),
  add column if not exists address_resolved_at timestamptz;

comment on column fl_incidents.address is
  'Human-readable address resolved once at/after write time. Null means not yet resolved — render lat/lng instead, never a blank.';

-- Partial index: the resolver only ever asks for the unresolved ones, so
-- the index only needs to cover those. Stays small no matter how many
-- incidents accumulate.
create index if not exists fl_incidents_address_pending_idx
  on fl_incidents (reported_at)
  where address is null and lat is not null;

-- ── Work queue for the resolver ─────────────────────────────
-- Newest first: a responder is looking at the incident that just landed,
-- so that is the one whose address is worth having first.
create or replace function fl_incidents_needing_address(p_limit int default 25)
returns table (id uuid, lat double precision, lng double precision)
language sql
stable
security definer
set search_path = public
as $$
  select i.id, i.lat, i.lng
  from fl_incidents i
  where i.address is null
    and i.lat is not null
    and i.lng is not null
    and i.status <> 'cancelled'
  order by i.reported_at desc
  limit greatest(1, least(p_limit, 200));
$$;

-- ── Write-back ──────────────────────────────────────────────
-- Never overwrites an address that is already set: 'manual' is an
-- officer correcting a geocoder, and a later automated pass must not
-- silently undo that.
create or replace function fl_set_incident_address(
  p_incident_id uuid,
  p_address text,
  p_source text default 'nominatim'
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_updated int;
begin
  if p_address is null or btrim(p_address) = '' then
    return false;   -- an empty geocode is not an answer; leave it pending
  end if;

  update fl_incidents
     set address = btrim(p_address),
         address_source = p_source,
         address_resolved_at = now()
   where id = p_incident_id
     and address is null;

  get diagnostics v_updated = row_count;
  return v_updated > 0;
end;
$$;

comment on function fl_set_incident_address(uuid, text, text) is
  'Idempotent: only fills an address that is still null, so a re-run or a second resolver cannot clobber an officer''s manual correction.';
