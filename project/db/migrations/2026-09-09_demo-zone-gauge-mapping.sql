-- ============================================================
-- SafeSphere — map demo wards to live CWC gauge stations
-- ============================================================
-- WHY
--
-- fl_zone_gauges was EMPTY in production. fl_apply_gauge_arming iterates
-- every zone, finds no mapped gauge, hits "Rule 2: change nothing at
-- all" and continues — so the crawler logged "no zone arming changes"
-- on every 15-minute cycle since it was deployed, and no ward has ever
-- been armed by gauge data. The pipeline (169 stations, 47k+ readings)
-- was real; only this last link was missing, which made the product's
-- central claim — "a ward is watched the moment a real river station
-- crosses its warning level" — true in design and never once observed.
--
-- Station choice: it is September, so the live CWC feed is dominated by
-- Ganga-basin monsoon flooding (~120 stations at/above warning). No
-- Tamil Nadu station is above warning right now — Chennai floods with
-- the northeast monsoon in Nov-Dec — and CWC's station lookup returns
-- no lat/lng or state for these codes, so wards are mapped by station
-- code rather than geographically.
--
-- These are FICTIONAL demo wards wired to REAL gauges. That distinction
-- must be stated out loud in any demo; it is honest and still shows a
-- live government feed driving the system.

-- Zone D starts INACTIVE and is mapped to a station currently at DANGER,
-- so the next fl_apply_gauge_arming() call arms it with
-- armed_source='gauge' — the transition itself is the demonstration.
insert into fl_risk_zones (zone, active, severity)
values ('Zone D — Ganga Riverfront Ward', false, 'watch')
on conflict (zone) do nothing;

-- arm_on = 'WARNING': this ward is treated as flooding once its gauge is
-- at warning or worse. Use 'DANGER' for a ward that floods only on the
-- upstream gauge's worst readings.
insert into fl_zone_gauges (zone, station_code, arm_on) values
  ('Zone D — Ganga Riverfront Ward', '006-mgd5ptn',  'WARNING'),  -- Bhagalpur, Ganga
  ('Zone A — Riverside Ward',        '008-MGD3VNS',  'WARNING'),  -- Ballia, Ganga
  ('Zone B — Low-Lying Ward',        '054-mgd5ptn',  'WARNING'),  -- Danapur, Ganga
  ('Zone C — Relief Route Ward',     '002-MGD5PTN',  'WARNING')   -- Dighaghat, Ganga
on conflict (zone, station_code) do nothing;
