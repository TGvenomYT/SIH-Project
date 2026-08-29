-- Flatline Mesh POC — throwaway demo schema.
-- Open read/write policies below are fine for a hackathon demo table only.
-- Do not carry this table or its policies into anything that touches real users.

create extension if not exists pgcrypto;

create table if not exists devices (
  id uuid primary key default gen_random_uuid(),
  label text not null,
  zone text not null,
  lat double precision not null,
  lng double precision not null,
  accuracy_m real not null default 15,
  battery_pct smallint not null default 80,
  status text not null default 'new' check (status in ('new', 'acknowledged', 'dispatched', 'resolved')),
  note text,
  last_touch_at timestamptz not null default now(),
  last_motion_at timestamptz not null default now(),
  created_at timestamptz not null default now()
);

alter table devices enable row level security;

drop policy if exists "demo read" on devices;
create policy "demo read" on devices for select using (true);

drop policy if exists "demo write" on devices;
create policy "demo write" on devices for insert with check (true);

drop policy if exists "demo update" on devices;
create policy "demo update" on devices for update using (true);

drop policy if exists "demo delete" on devices;
create policy "demo delete" on devices for delete using (true);

-- Realtime: make sure replication is on for this table.
alter publication supabase_realtime add table devices;
