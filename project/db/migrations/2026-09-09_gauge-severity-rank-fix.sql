-- ============================================================
-- SafeSphere migration — severity must be ranked, not compared as text
-- ============================================================
-- WHY
--
-- fl_apply_gauge_arming raised an already-active zone's severity with:
--
--     set severity = greatest(severity, v_severity)   -- never quietly downgrade
--
-- greatest() on a text column is LEXICOGRAPHIC, and the severity labels
-- sort exactly backwards from what they mean:
--
--     'severe' < 'warning' < 'watch'
--
-- So the line did the opposite of its comment. A 'severe' ward whose
-- mapped gauge read WARNING was silently DOWNGRADED to 'warning',
-- raising its Layer-1 device floor from 3 to 4 and making a real
-- distress cluster harder to raise in the ward the gauges had just
-- confirmed was flooding. A 'watch' ward with a gauge at DANGER was
-- never upgraded at all — greatest('watch','severe') = 'watch'.
--
-- This never fired in production only because fl_zone_gauges was empty,
-- so the else-branch was unreachable. The two defects masked each other:
-- populating the mapping (which is the point of the feature) would have
-- activated this one. Fixed before mapping any ward to a gauge.
--
-- Verified on the live DB before the fix:
--   greatest('severe','warning') -> 'warning'   (a downgrade)
--   greatest('severe','watch')   -> 'watch'     (a downgrade)
--   greatest('warning','watch')  -> 'watch'     (never upgrades)

-- Domain rank for the severity labels. Higher = more severe = fires
-- Layer 1 on fewer corroborating devices (see fl_detect_stillness_clusters).
create or replace function fl_severity_rank(p_severity text)
returns int
language sql
immutable
as $$
  select case p_severity
           when 'severe'  then 3
           when 'warning' then 2
           when 'watch'   then 1
           else 0
         end;
$$;

comment on function fl_severity_rank(text) is
  'Severity as an ordered rank. Never compare severity labels as text — they sort backwards.';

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
         set severity = case when fl_severity_rank(v_severity) > fl_severity_rank(severity)
                         then v_severity else severity end,   -- never quietly downgrade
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

