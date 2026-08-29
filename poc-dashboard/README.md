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
