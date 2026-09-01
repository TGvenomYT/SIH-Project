# Third-party API requirements

Requirements for the full product build (`project/`) — mobile-app/victim-app,
mobile-app/police-app, website/dashboard, website/landing-page. Reference
list only; nothing here is wired up yet.

## Already in use (POC, carries forward)

| Service | Purpose | Notes |
|---|---|---|
| Supabase (self-hosted on myserver) | DB + Realtime + Auth | Still on Supabase's default demo JWT secret/anon key, and every table is open-RLS (`using (true)`). **Rotation deferred** — tracked as a pre-launch blocker, not an immediate action item; revisit before any real user data touches it. |
| OpenStreetMap tile server | Map tiles (Leaflet / flutter_map) | Free, no key — OSM's usage policy bars sustained app/production traffic. Fine for a judge demo, not for shipping as-is. |

## New, required for the real product

### Victim app
- **Map tiles provider** — MapTiler, Mapbox, or Stadia Maps (free tier ~50–100k loads/mo) to replace raw OSM tiles in `flutter_map`. Alternative: self-host a tile cache on myserver (reuses owned infra, no external account).
- **SMS gateway** — Exotel (already have telephony/SMS account from the hotel calling agent project) for the WiFi → SMS fallback cascade.
- **BLE mesh** — LocalLink (bitchat fork). Not an external API — on-device Bluetooth. Needs Android 12+ granular BLE permissions + iOS `NSBluetoothAlwaysUsageDescription`.
- **Push notifications** (optional) — Firebase Cloud Messaging, free, for "help is on the way" status updates to the victim.

### Police app + dashboard
- Same map tile provider decision as above.
- **Firebase Cloud Messaging** — push new-SOS/cluster alerts to officers' phones; free tier.
- **Supabase Auth** — already part of the self-hosted stack, no new account, but currently unconfigured — needed for real officer login instead of the open-demo pattern.
- **Reverse geocoding** (optional) — Nominatim (OSM, free, rate-limited) or a paid geocoder, to show addresses instead of raw lat/lng in the officer UI.

### Landing page
- Nothing required — static content.
- A weather/flood-risk widget (OpenWeatherMap or CWC flood data) was part of the original ask but got explicitly descoped in the Flatline Mesh pivot — only add back if the team decides to reintroduce it.

## Accounts needed to publish (not APIs, but gating)
- Google Play Console — $25 one-time, for the Android victim + police apps.
- Apple Developer Program — $99/yr, for the iOS victim app (deployment playbook already exists from a prior app).
