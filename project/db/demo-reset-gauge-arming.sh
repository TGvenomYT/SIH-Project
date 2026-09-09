#!/usr/bin/env bash
# Reset the gauge-armed demo ward so its arming can be shown live.
#
# ─────────────────────────────────────────────────────────────────
# DO NOT trigger the demo by restarting the crawler or running
# `crawl.py --once`.
#
# CWC rate-limits. Observed 2026-09-09: a manual cycle 68 seconds after
# a scheduled one got an EMPTY feed back, and repeated pokes kept it
# empty for minutes. The crawler now correctly refuses to act on that
# (see feed_collapsed_to_empty), which means an on-demand cycle will
# simply SKIP — and the ward will not arm, in front of the judges.
# ─────────────────────────────────────────────────────────────────
#
# Two safe ways to show it instead:
#
#   1. BEST — reset ~20 minutes before you present and let the scheduled
#      cycle arm it on its own. The crawler polls every 900s. Nothing to
#      type; the ward arms itself mid-presentation.
#
#   2. FALLBACK — run the arming pass directly. It re-evaluates the
#      readings the crawler has ALREADY stored, makes no external call,
#      and cannot be rate-limited:
#
#        ssh myserver "docker exec -i supabase-db \
#          psql -U postgres -d postgres -c 'select * from fl_apply_gauge_arming();'"
#
#      This is the same function the crawler calls on its schedule, so
#      it is honest to say so: "this is the arming pass the crawler runs
#      every fifteen minutes — I'm running it now so you don't wait."
#
# Needs Tailscale up (see project README).
set -euo pipefail

ZONE='Zone D — Ganga Riverfront Ward'

ssh myserver "docker exec -i supabase-db psql -U postgres -d postgres -X" <<SQL
update fl_risk_zones
   set active=false, severity='watch', armed_source='officer',
       auto_armed_at=null, gauge_status_at=null
 where zone='${ZONE}';
select zone, active, severity, armed_source from fl_risk_zones where zone='${ZONE}';
SQL

cat <<'MSG'

Disarmed. Now either:
  wait  — the crawler polls every 900s and will arm it:
            ssh myserver 'docker logs -f --tail 5 safesphere-cwc-crawler'
  force — run the arming pass (no CWC call, cannot be rate-limited):
            ssh myserver "docker exec -i supabase-db psql -U postgres -d postgres \
              -c 'select * from fl_apply_gauge_arming();'"
MSG
