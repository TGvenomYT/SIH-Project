#!/usr/bin/env python3
"""Fill in fl_incidents.address, once per incident.

WHY THIS IS A SERVICE AND NOT A DASHBOARD CALL
----------------------------------------------
Reverse geocoding at read time would spend one API call per render,
burn any free tier, and — the part that actually matters — show nothing
during a blackout, in a product whose whole premise is that the network
is down. Resolving once and storing the result costs one call per
incident and keeps the address on screen when the geocoder is
unreachable. See the 2026-09-09_incident-address.sql migration.

PROVIDERS
---------
Mappls is the right answer for India: materially better address and
landmark data than OSM, and it is the Indian-origin platform. It needs a
key, so it is not the default — this service must be useful with no
credentials at all, which is what Nominatim gives.

Mappls changed its auth in August 2025 to an OAuth2 client-credentials
flow. The documented licence-key-in-path form is implemented here; if a
key returns 401 the OAuth variant is needed and belongs behind the same
`_resolve_*` seam, which is why providers are a dict of functions rather
than an if-chain in the loop.

NOTHING HERE MAY BLOCK AN INCIDENT. A missing key, a dead geocoder or a
malformed response leaves address null, and every surface falls back to
coordinates.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

SUPABASE_URL = os.environ.get("SUPABASE_URL", "http://kong:8000").rstrip("/")
SERVICE_KEY = os.environ.get("SERVICE_ROLE_KEY", "")
POLL_SECONDS = int(os.environ.get("POLL_SECONDS", "60"))
BATCH = int(os.environ.get("BATCH", "25"))

MAPPLS_LICENCE_KEY = os.environ.get("MAPPLS_LICENCE_KEY", "").strip()
MAPPLS_BASE = os.environ.get("MAPPLS_BASE", "https://apis.mapmyindia.com").rstrip("/")
NOMINATIM_BASE = os.environ.get("NOMINATIM_BASE", "https://nominatim.openstreetmap.org").rstrip("/")

# Nominatim's usage policy requires a real identifying User-Agent and at
# most one request per second. Both are honoured; do not lower this.
NOMINATIM_MIN_INTERVAL = float(os.environ.get("NOMINATIM_MIN_INTERVAL", "1.1"))
USER_AGENT = os.environ.get(
    "USER_AGENT", "SafeSphere/1.0 (disaster response; https://safesphere.me)"
)


def log(msg):
    print(f"[{time.strftime('%Y-%m-%d %H:%M:%S')}] {msg}", flush=True)


def http_json(url, method="GET", body=None, headers=None, timeout=30):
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


def db(path, method="GET", body=None):
    return http_json(
        f"{SUPABASE_URL}/rest/v1{path}",
        method=method,
        body=body,
        headers={"apikey": SERVICE_KEY, "Authorization": f"Bearer {SERVICE_KEY}"},
    )


# ── Providers ───────────────────────────────────────────────
# Each returns a formatted address string, or None if it has nothing
# useful. Returning None is not an error: it leaves the incident pending
# so a later pass can try again.

def _resolve_mappls(lat, lng):
    url = (
        f"{MAPPLS_BASE}/advancedmaps/v1/{urllib.parse.quote(MAPPLS_LICENCE_KEY, safe='')}"
        f"/rev_geocode?lat={lat}&lng={lng}"
    )
    payload = http_json(url)
    results = (payload or {}).get("results") or []
    if not results:
        return None
    return (results[0].get("formatted_address") or "").strip() or None


def _resolve_nominatim(lat, lng):
    url = (
        f"{NOMINATIM_BASE}/reverse?format=jsonv2"
        f"&lat={lat}&lon={lng}&zoom=18&addressdetails=1"
    )
    payload = http_json(url)
    return ((payload or {}).get("display_name") or "").strip() or None


PROVIDERS = {"mappls": _resolve_mappls, "nominatim": _resolve_nominatim}


def active_provider():
    """Mappls when credentialed, Nominatim otherwise.

    Chosen per cycle rather than once at start-up so adding a key is a
    restart of the container, not a code change.
    """
    return "mappls" if MAPPLS_LICENCE_KEY else "nominatim"


def resolve_once():
    provider = active_provider()
    resolver = PROVIDERS[provider]

    try:
        pending = db("/rpc/fl_incidents_needing_address", method="POST",
                     body={"p_limit": BATCH}) or []
    except Exception as exc:  # noqa: BLE001 - a cycle must never kill the loop
        log(f"could not list incidents needing an address ({exc})")
        return

    if not pending:
        return

    log(f"{len(pending)} incident(s) need an address; provider={provider}")
    resolved = 0
    for row in pending:
        lat, lng = row.get("lat"), row.get("lng")
        if lat is None or lng is None:
            continue
        try:
            address = resolver(lat, lng)
        except Exception as exc:  # noqa: BLE001
            log(f"  {row['id']}: geocode failed ({exc.__class__.__name__}: {exc})")
            # Leave it pending rather than writing a guess. Being slow to
            # show an address is survivable; showing a wrong one is not.
            address = None

        if address:
            try:
                if db("/rpc/fl_set_incident_address", method="POST", body={
                    "p_incident_id": row["id"],
                    "p_address": address,
                    "p_source": provider,
                }):
                    resolved += 1
            except Exception as exc:  # noqa: BLE001
                log(f"  {row['id']}: could not store address ({exc})")

        if provider == "nominatim":
            time.sleep(NOMINATIM_MIN_INTERVAL)  # usage policy: <= 1 req/sec

    log(f"  resolved {resolved}/{len(pending)}")


def main():
    if not SERVICE_KEY:
        log("SERVICE_ROLE_KEY is not set — refusing to start")
        return 2
    if "--once" in sys.argv:
        log("single pass (--once)")
        resolve_once()
        return 0
    log(f"starting; provider={active_provider()} db={SUPABASE_URL} every {POLL_SECONDS}s")
    while True:
        try:
            resolve_once()
        except Exception as exc:  # noqa: BLE001 - the loop outlives any one failure
            log(f"unexpected error: {exc.__class__.__name__}: {exc}")
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    sys.exit(main() or 0)
