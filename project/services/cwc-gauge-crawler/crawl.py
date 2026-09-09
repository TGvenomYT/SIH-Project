#!/usr/bin/env python3
"""SafeSphere — CWC flood-gauge crawler.

Pulls the Central Water Commission's live flood-forecasting feed and hands
it to the database, which decides what to do with it.

Why this exists
---------------
Layer-1 stillness detection only fires inside a zone marked active in
`fl_risk_zones`. That switch used to be flipped by hand, which made the
whole false-positive story depend on an officer remembering to arm a ward
when it floods. This lets the authority's own river data arm it instead,
so stillness detection stands by until water is genuinely rising.

Deliberately thin
-----------------
This process fetches and posts. Every decision — which gauge governs which
ward, what arms a zone, what stands one down, how stale is too stale —
lives in SQL (`fl_ingest_gauge_readings`, `fl_apply_gauge_arming`) so it
can be read and changed without redeploying a scraper. See
project/db/migrations/2026-09-06_cwc-gauge-arming.sql.

Politeness
----------
robots.txt on ffs.india-water.gov.in is `Disallow:` (i.e. everything is
allowed). The feed is updated hourly; this polls every 15 minutes, sends a
User-Agent that says who it is, and makes at most a handful of extra
requests per cycle for station names. Nothing is fetched that a browser
visiting the public site wouldn't fetch.
"""

import json
import os
import sys
import time
import datetime
import urllib.error
import urllib.parse
import urllib.request

CWC_BASE = os.environ.get("CWC_BASE", "https://ffs.india-water.gov.in")
WARNING_FEED = "/ffm/api/station-water-level-above-warning/"
STATION_LOOKUP = "/iam/api/layer-station/"

SUPABASE_URL = os.environ.get("SUPABASE_URL", "http://kong:8000").rstrip("/")
SERVICE_KEY = os.environ.get("SERVICE_ROLE_KEY", "")
POLL_SECONDS = int(os.environ.get("POLL_SECONDS", "900"))
# How far back an empty feed is sanity-checked against. Wider than one
# poll interval so a single missed cycle does not blind the guard.
RECENT_WINDOW_SECONDS = int(os.environ.get("RECENT_WINDOW_SECONDS", "5400"))
ENRICH_PER_CYCLE = int(os.environ.get("ENRICH_PER_CYCLE", "5"))
USER_AGENT = os.environ.get(
    "CRAWLER_UA",
    "SafeSphere-SIH2026/1.0 (flood victim detection; https://safesphere.me)",
)

VALID_STATUS = {"NORMAL", "WARNING", "DANGER", "EXTREME"}


def log(msg):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}", flush=True)


def http_json(url, method="GET", body=None, headers=None, timeout=60):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("User-Agent", USER_AGENT)
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8", "replace")
        if resp.status < 200 or resp.status >= 300:
            raise RuntimeError(f"{url} -> HTTP {resp.status}: {raw[:200]}")
        return json.loads(raw) if raw.strip() else None


def cwc(path, class_name, timeout=60):
    return http_json(CWC_BASE + path, headers={"class-name": class_name}, timeout=timeout)


def db(path, method="GET", body=None):
    return http_json(
        f"{SUPABASE_URL}/rest/v1{path}",
        method=method,
        body=body,
        headers={"apikey": SERVICE_KEY, "Authorization": f"Bearer {SERVICE_KEY}"},
    )


def fetch_above_warning():
    """Stations currently at or above warning level.

    Returns None (not an empty list) if anything about the fetch is off.
    That distinction matters: see build_readings, which treats absence
    from this feed as evidence a river is normal. Evidence of normality
    must never be manufactured out of a failed request.
    """
    try:
        rows = cwc(WARNING_FEED, "StationWaterLevelAboveWarningDto")
    except (urllib.error.URLError, urllib.error.HTTPError, RuntimeError, ValueError, TimeoutError) as exc:
        log(f"CWC feed unavailable ({exc.__class__.__name__}: {exc}) — skipping this cycle entirely")
        return None
    if not isinstance(rows, list):
        log(f"CWC feed returned {type(rows).__name__}, expected a list — skipping this cycle")
        return None
    return rows


def feed_collapsed_to_empty(feed_rows):
    """True when an empty feed contradicts what we just saw.

    fetch_above_warning() already refuses to act on an exception or a
    non-list response. The remaining hole is an HTTP 200 carrying an
    EMPTY list — a rate-limit or a server-side hiccup is indistinguishable
    from "no river in India is above warning", and build_readings would
    then manufacture NORMAL for every mapped gauge.

    Observed 2026-09-09: a cycle 68 seconds after one reporting 120
    stations at/above warning returned zero, and wrote NORMAL over four
    gauges that were at DANGER. A river cannot fall from DANGER to
    NORMAL in a minute. Left unguarded, a few such cycles inside the
    six-hour grace window would stand a ward down mid-flood — the exact
    failure this whole feature exists to prevent.

    An empty feed IS legitimate in the dry season, so it is not rejected
    outright: it is rejected only when recent stored readings say
    otherwise. A real return to normal is gradual and survives one cycle
    of scepticism; a failed fetch is not.
    """
    if feed_rows:
        return False
    try:
        recent = db(
            "/fl_gauge_readings"
            "?status=in.(WARNING,DANGER,EXTREME)"
            # quote(): the ISO timestamp's "+00:00" offset would otherwise
            # be read as a space in a query string, and PostgREST answers
            # 400. That failed safe (empty feed treated as suspect) but
            # meant the guard never actually consulted the database, so a
            # genuine dry-season empty feed could never be accepted and a
            # gauge-armed ward could never stand down.
            f"&observed_at=gte.{urllib.parse.quote(RECENT_WINDOW_ISO(), safe='')}"
            "&select=station_code&limit=1"
        ) or []
    except Exception as exc:  # noqa: BLE001 - never let the guard itself kill a cycle
        log(f"  could not check recent readings ({exc}); treating empty feed as suspect")
        return True
    return bool(recent)


def RECENT_WINDOW_ISO():
    """Start of the window an empty feed is checked against."""
    return (
        datetime.datetime.now(datetime.timezone.utc)
        - datetime.timedelta(seconds=RECENT_WINDOW_SECONDS)
    ).isoformat()


def build_readings(feed_rows, mapped_codes):
    """Feed rows as-is, plus an explicit NORMAL for every mapped gauge the
    feed did not mention.

    The endpoint only lists stations at or above warning level, so a gauge
    dropping off it is how "the river went back to normal" is expressed.
    Without recording that, a zone armed by a gauge could never stand down
    on its own. It is only safe because the caller has already established
    that the fetch genuinely succeeded — and because standing a zone down
    additionally requires six unbroken hours of this (see
    fl_apply_gauge_arming), so one odd cycle can't do it.
    """
    readings = []
    seen = set()
    for row in feed_rows:
        code = (row.get("stationCode") or "").strip()
        status = (row.get("status") or "").strip().upper()
        if not code or status not in VALID_STATUS:
            continue
        seen.add(code)
        readings.append(
            {
                "station_code": code,
                "status": status,
                "trend": (row.get("trend") or "UNKNOWN").strip().upper(),
                "value": row.get("value"),
            }
        )
    for code in sorted(mapped_codes - seen):
        readings.append({"station_code": code, "status": "NORMAL", "trend": "UNKNOWN", "value": None})
    return readings


def mapped_station_codes():
    try:
        rows = db("/fl_zone_gauges?select=station_code") or []
        return {r["station_code"] for r in rows}
    except Exception as exc:  # noqa: BLE001 - a cycle must never die on this
        log(f"could not read zone->gauge mapping ({exc}); continuing with feed rows only")
        return set()


def enrich_station_names():
    """Fill in human-readable names for gauges an officer might map.

    The CWC station master is ~168k rows, so it is looked up a few codes
    at a time rather than mirrored.
    """
    try:
        pending = db(f"/fl_flood_gauges?name=is.null&select=station_code&limit={ENRICH_PER_CYCLE}") or []
    except Exception as exc:  # noqa: BLE001
        log(f"could not list gauges needing names ({exc})")
        return
    gauges = []
    for row in pending:
        code = row["station_code"]
        try:
            meta = cwc(STATION_LOOKUP + urllib.parse.quote(code), "LayerStationDto", timeout=45)
        except Exception as exc:  # noqa: BLE001
            log(f"  station lookup failed for {code}: {exc}")
            continue
        if not isinstance(meta, dict):
            continue
        gauges.append(
            {
                "station_code": code,
                "name": meta.get("name") or None,
                "district": meta.get("district") or None,
                "state": meta.get("state") or None,
            }
        )
        time.sleep(1)  # be gentle with a government portal
    if gauges:
        try:
            db("/rpc/fl_upsert_gauge_meta", method="POST", body={"p_gauges": gauges})
            log(f"  named {len(gauges)} gauge(s)")
        except Exception as exc:  # noqa: BLE001
            log(f"  could not save gauge names: {exc}")


def cycle():
    feed = fetch_above_warning()
    if feed is None:
        return  # rule: never act on a failed fetch

    if feed_collapsed_to_empty(feed):
        log("CWC feed came back EMPTY but gauges were above warning minutes ago "
            "— treating as a failed fetch, skipping this cycle entirely")
        return  # same rule as a failed fetch: never manufacture normality

    mapped = mapped_station_codes()
    readings = build_readings(feed, mapped)
    above = sum(1 for r in readings if r["status"] != "NORMAL")
    log(f"CWC: {above} station(s) at/above warning; {len(readings) - above} mapped gauge(s) reported normal")

    try:
        stored = db("/rpc/fl_ingest_gauge_readings", method="POST", body={"p_readings": readings})
        log(f"  stored {stored} reading(s)")
    except Exception as exc:  # noqa: BLE001
        log(f"  ingest failed: {exc}")
        return

    try:
        actions = db("/rpc/fl_apply_gauge_arming", method="POST", body={}) or []
        for a in actions:
            log(f"  ZONE {a['action'].upper()}: {a['zone']} — {a['reason']}")
        if not actions:
            log("  no zone arming changes")
    except Exception as exc:  # noqa: BLE001
        log(f"  arming pass failed: {exc}")

    enrich_station_names()


def main():
    if not SERVICE_KEY:
        log("SERVICE_ROLE_KEY is not set — refusing to start")
        return 2
    if "--once" in sys.argv:
        log("single cycle (--once)")
        cycle()
        return 0
    log(f"starting; CWC={CWC_BASE} db={SUPABASE_URL} every {POLL_SECONDS}s")
    while True:
        try:
            cycle()
        except Exception as exc:  # noqa: BLE001 - the loop outlives any one failure
            log(f"unexpected error in cycle: {exc.__class__.__name__}: {exc}")
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    sys.exit(main() or 0)
