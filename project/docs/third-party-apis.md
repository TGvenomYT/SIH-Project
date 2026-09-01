# Third-party API requirements

Requirements for the full product build (`project/`) — mobile-app/victim-app,
mobile-app/police-app, website/dashboard, website/landing-page.

**Status (2026-09-01)**: officer auth and the mesh-relay transport concept
below are now actually built and wired in — this file used to be a pure
pre-build reference list ("nothing here is wired up yet"); that's no
longer true for those two items. Everything else below is still an
unbuilt reference list.

## Already in use (POC, carries forward)

| Service | Purpose | Notes |
|---|---|---|
| Supabase (self-hosted on myserver) | DB + Realtime + Auth | Still on Supabase's default demo JWT secret/anon key — **rotation deferred**, tracked as a pre-launch blocker, revisit before any real user data touches it. Note this is about the *signing secret*, not RLS: the production `fl_` schema (`project/db/schema.sql`) has real, scoped RLS policies (owner-manage / officers-read-all / public-read-only) — it is **not** the POC's open `using(true)` pattern. An unrotated signing secret is the more serious risk of the two, since a forged JWT can bypass RLS entirely regardless of how well the policies themselves are written. |
| OpenStreetMap tile server | Map tiles (Leaflet / flutter_map) | Free, no key — OSM's usage policy bars sustained app/production traffic. Fine for a judge demo, not for shipping as-is. |

## Built, not purchased (2026-09-01)

- **Officer auth (Supabase Auth)** — email/password sign-up/sign-in is
  live on both the dashboard and police-app, verified end-to-end
  (signup → `fl_profiles` row → login → officer-only RPCs). No new
  account or key needed — this was a config flip on the existing
  self-hosted instance, not a purchase.
- **Mesh-relay transport** — `MeshTransmissionService`
  (`project/mobile-app/victim-app/lib/services/mesh_transmission_service.dart`)
  uses Google's **Nearby Connections** API — free, no API key, ships as
  part of Google Play Services on-device. This is **not** LocalLink (the
  bitchat-fork app) bridged in; that engine is a large, separately-shipped
  codebase (its own release pipeline, wear/iOS targets) that wasn't judged
  safe to merge into a victim-facing emergency path under this deadline.
  What's built is a smaller, purpose-made mesh proving the same
  offline-relay concept. See that file's doc comment and
  `project/mobile-app/victim-app/README.md`'s "Mesh transport" section for
  the honest framing to use if asked directly whether "LocalLink" is
  running in the app (short answer: no, SafeSphere's own transport is).

## New, required for the real product

### Reachability (relevant to a judged demo, not just production)
- **A domain + reverse proxy, or a Cloudflare Tunnel** (~$10–15/yr for the
  domain; the tunnel itself is free) — the backend is currently reachable
  only over Tailscale (`100.100.35.38`). Any device not on the team's
  tailnet — including a judge's own phone or laptop — cannot reach it as
  configured today. Only worth doing if judges will use their own devices
  rather than the team's; skip entirely if the team runs the whole demo on
  their own already-connected hardware.

### Victim app
- **Map tiles provider** — MapTiler, Mapbox, or Stadia Maps (free tier ~50–100k loads/mo) to replace raw OSM tiles in `flutter_map`. Alternative: self-host a tile cache on myserver (reuses owned infra, no external account).
- **SMS gateway** — Exotel (already have telephony/SMS account from the hotel calling agent project) for the WiFi → SMS fallback cascade. Not built yet.
- **Mesh encryption** (optional, not currently built) — the mesh transport above sends plain JSON; a Noise-Protocol-style layer (the approach LocalLink itself uses) would be the natural next step, not a new account/purchase.
- **Push notifications** (optional) — Firebase Cloud Messaging, free, for "help is on the way" status updates to the victim.

### Police app + dashboard
- Same map tile provider decision as above.
- **Firebase Cloud Messaging** — push new-SOS/cluster alerts to officers' phones; free tier. Not built yet — currently relies on Realtime + polling only.
- **Reverse geocoding** (optional) — Nominatim (OSM, free, rate-limited) or a paid geocoder, to show addresses instead of raw lat/lng in the officer UI.

### Landing page
- Nothing required — static content.
- A weather/flood-risk widget (OpenWeatherMap or CWC flood data) was part of the original ask but got explicitly descoped in the Flatline Mesh pivot — only add back if the team decides to reintroduce it.

## Accounts needed to publish (not APIs, but gating — not needed for a judged demo)
- Google Play Console — $25 one-time, for the Android victim + police apps.
- Apple Developer Program — $99/yr, for the iOS victim app (deployment playbook already exists from a prior app).
