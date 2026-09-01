-- Flatline Mesh POC — throwaway demo schema.
-- Shelters + hospitals, placed by an authority (police dashboard) and shown
-- back to the victim as nearby safe points.
-- Open read/write policies below are fine for a hackathon demo table only.
-- Do not carry this table or its policies into anything that touches real users.

create extension if not exists pgcrypto;

create table if not exists safe_points (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('shelter', 'hospital')),
  name text not null,
  lat double precision not null,
  lng double precision not null,
  capacity int,
  created_at timestamptz not null default now()
);

alter table safe_points enable row level security;

drop policy if exists "demo read" on safe_points;
create policy "demo read" on safe_points for select using (true);

drop policy if exists "demo write" on safe_points;
create policy "demo write" on safe_points for insert with check (true);

drop policy if exists "demo update" on safe_points;
create policy "demo update" on safe_points for update using (true);

drop policy if exists "demo delete" on safe_points;
create policy "demo delete" on safe_points for delete using (true);

-- Realtime: make sure replication is on for this table.
alter publication supabase_realtime add table safe_points;
