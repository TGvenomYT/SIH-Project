# Flatline Mesh — POC

Live map + sidebar reading real rows from your Supabase Postgres, classifying each
mock device as active / stalled / part-of-a-distress-cluster, and re-evaluating
live as time passes or rows change (via Supabase Realtime).

## Setup

1. In the Supabase SQL editor for your project, run `sql/schema.sql`. It creates a
   `devices` table with open demo RLS policies (read/insert/update/delete) — fine
   for this throwaway table, don't reuse those policies on anything real.
2. Copy `.env.example` to `.env` and fill in your project's URL and **anon** public
   key (Project Settings → API). The anon key is meant to be public-safe; nothing
   here needs your service-role key.
3. `npm install`
4. `npm run seed` — clears any previous `Device-*` rows and inserts ~46 mock
   devices across 3 wards. Zone B gets a real 7-device stalled cluster; Zone C gets
   2 stalled devices on purpose, to prove the detector doesn't flag an isolated
   pair.
5. `npm run dev` and open the printed local URL.

## What to look at

- The sidebar's cluster count should read **1** on first load (Zone B only).
- Click **Simulate flood event** to stall 5 more devices, live, via a real Postgres
  update — the map and sidebar should update within a second or two through the
  realtime subscription, no page refresh.
- Detection rule lives entirely in `src/cluster.js`: stalled = no touch/motion for
  ≥20 minutes; a cluster = 3+ stalled devices within 150m of each other. Change the
  constants there to tune it live during the team review.

## How it decides someone's in trouble

Two independent signals, not one:

1. **Passive stall detection.** Each device reports `last_touch_at` /
   `last_motion_at`. If neither has updated for `STALL_MINUTES` (20 min, checked
   live against wall-clock time), the device is flagged `stalled`.
2. **Proximity clustering.** `findClusters()` groups only the *stalled* devices by
   haversine distance — anything within `CLUSTER_RADIUS_M` (150m) of each other.
   A group only surfaces as a **distress cluster** once it has `CLUSTER_MIN_SIZE`
   (3+) stalled devices. A single still phone, or an isolated stalled pair
   (Zone C in the seed data), is deliberately never flagged — one quiet phone
   proves nothing on its own.

Separately, **`victimApp.js`'s SOS button is an explicit override**, not part of
the above: hold 2.5s, 5s cancel window, then it writes a single device row
labeled `"SOS — Victim App"` straight away. It doesn't need clustering or
corroboration — one person hitting SOS is trusted immediately, rendered on the
dashboard with its own `card-sos` styling.

Rule of thumb: **explicit SOS = instant single-device alert; silence alone is
only trusted as trouble once 3+ nearby devices go quiet together.**

## Shelters &amp; hospitals

An authority can place a shelter or hospital straight from the dashboard: arm
**⛺ Add shelter** / **🏥 Add hospital** in the sidebar, click the spot on the
map, name it (shelters also take an optional capacity), and save — that click
*is* the location input, written to a `safe_points` table (`sql/safe_points.sql`)
and pushed live over Realtime.

The victim app widget shows those same points back on its own small "you are
here" map: your live/fallback position in the center, with the nearest
shelters and hospitals around it, each labeled with distance. Run
`npm run seed` to also drop a handful of demo shelters/hospitals across the
three wards, so the victim minimap has something to show immediately.
