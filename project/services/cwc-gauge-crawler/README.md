# CWC flood-gauge crawler

Pulls the Central Water Commission's live flood-forecasting feed every 15
minutes so **Layer-1 stillness detection arms itself from real river data
instead of waiting for an officer to remember**.

## Why

`fl_risk_zones.active` is the switch that decides whether stillness
clustering runs in a ward at all — the single control that stops an office
full of still phones becoming a distress cluster. Until now a human flipped
it. That made the entire false-positive story depend on someone arming a
ward when it floods and, worse, disarming it when it doesn't.

With this, the authority's own gauges decide. Stillness detection becomes
what it should be: a standby layer that switches on when water is actually
rising.

## What it does *not* fix

It removes one whole class of false positive — a ward that is not flooding
at all can no longer raise a cluster, with nobody having to remember
anything. It does **not** make false positives zero:

- Inside a genuinely flooding ward there are still hotels, hospitals and
  sleeping households. That class is what the check-in gate,
  `fl_zone_exceptions`, night tiering and density flagging handle, and
  none of that changes.
- CWC's network is river-gauge based and sparse (~200 forecast stations
  nationally). Urban flooding from a blocked storm drain may never show up
  in it. Officers keep the manual switch for exactly that case, and this
  never overrides them.

## Source

`https://ffs.india-water.gov.in/ffm/api/station-water-level-above-warning/`

Public, unauthenticated. `robots.txt` is `Disallow:` (everything
permitted). The feed lists only stations **at or above warning level**,
each with status (`WARNING` / `DANGER` / `EXTREME`), trend and current
level. Station names come from `/iam/api/layer-station/{code}`, looked up a
few at a time — the full station master is ~168,000 rows (every
hydrological site in India, not just flood-forecast ones), so mirroring it
would be both pointless and rude.

Requests carry a User-Agent identifying the project, and the feed updates
hourly while this polls every 15 minutes.

## Design: thin crawler, policy in SQL

This process fetches and posts. **Every decision lives in the database** —
`fl_ingest_gauge_readings`, `fl_apply_gauge_arming`,
`fl_zone_gauge_status` — so the rules can be read, tested in a transaction
and changed without redeploying a scraper. See
`project/db/migrations/2026-09-06_cwc-gauge-arming.sql`.

Three rules there matter more than any of this code:

1. **Never auto-disarm a zone an officer armed.** `armed_source` is
   checked on the way out, not just on the way in.
2. **Never disarm on missing or stale data.** A feed that goes quiet
   leaves everything exactly as it was. "CWC is down so we stopped looking
   for victims" is not an acceptable failure mode; "we kept watching a
   ward that had already drained" costs some officer attention.
3. **Disarm late.** A river dropping below warning level does not mean the
   streets are dry or that anyone trapped has got out, so a gauge-armed
   zone stays armed for a further six hours of continuous normal readings.

### The one subtle bit

The feed only lists stations above warning level, so a gauge *dropping off
the list* is how "the river went back to normal" is expressed. The crawler
therefore posts an explicit `NORMAL` reading for every mapped gauge absent
from the feed — but only after establishing that the fetch genuinely
succeeded (`fetch_above_warning` returns `None`, not `[]`, on any failure,
and a `None` skips the whole cycle). Evidence of normality must never be
manufactured out of a failed request. Standing a zone down additionally
needs six unbroken hours of it, so one odd cycle cannot do it.

## Running it

Deployed on myserver as a container that survives reboot:

```bash
SK=$(grep '^SERVICE_ROLE_KEY=' ~/supabase/docker/.env | cut -d= -f2-)
docker run -d --name safesphere-cwc-crawler --restart unless-stopped \
  --network supabase_default \
  -v ~/cwc-gauge-crawler:/app:ro \
  -e SUPABASE_URL=http://kong:8000 \
  -e SERVICE_ROLE_KEY="$SK" \
  -e POLL_SECONDS=900 \
  --memory 128m \
  python:3.12-alpine python /app/crawl.py
```

Stdlib only — no pip install, no build step, no image to maintain.

```bash
docker logs -f safesphere-cwc-crawler     # what it saw and what it armed
python3 crawl.py --once                   # one cycle, for testing
```

The service-role key is what lets it write readings; nothing else can.
There is deliberately no insert policy on `fl_gauge_readings`, because a
fabricated `DANGER` reading arms a ward and a fabricated `NORMAL` one can
stand one down.

## Mapping gauges to wards

Which gauge governs which ward is an **officer's choice** in the dashboard,
not a nearest-station guess: the closest gauge by straight-line distance is
frequently the wrong river, the wrong side of a barrage, or upstream of a
confluence. Each mapping also says whether the ward should arm at WARNING
or only at DANGER, since a ward downstream of a gauge may flood hours after
that gauge first goes over.
