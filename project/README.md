# SafeSphere — Project

Product name is **SafeSphere**; "Flatline Mesh" is the internal codename for
the three-layer detection concept (still used for the DB's `fl_` table
prefix and in some internal docs/comments — harmless, not user-facing).
Real-product build, separate from `poc-dashboard/` (which stays as the working demo).
Backend for everything below is the same self-hosted Supabase instance the POC uses
(see `poc-dashboard/README.md`). This folder's own schema lives in `db/` —
see `db/README.md`.

**Status (2026-09-04): all four surfaces are built, verified against the
live backend, and deployed publicly at [safesphere.me](https://safesphere.me).**
This is not a scaffold. See each subfolder's own README for what's actually
been tested and what's still a known gap.

- Landing page → `https://safesphere.me/`
- Officer dashboard → `https://safesphere.me/dashboard/`
- APKs → `https://safesphere.me/downloads/safesphere-{victim,police}.apk`
- API (Supabase/Kong, path-routed on the same host, no subdomain) →
  `https://safesphere.me/rest/v1/` etc.

**How any of that actually works — tunnel, containers, CI/CD, caching — is
documented in `docs/deployment.md`. Read it before touching infrastructure.**

## Structure

- `db/` — production schema, `fl_`-prefixed (`fl_profiles`, `fl_devices`,
  `fl_incidents`, `fl_risk_zones`, `fl_safe_points`, `fl_sms_fallback_log`)
  with real, scoped RLS (owner-manage / officers-read-all / public-read-only
  — not the POC's open `using(true)` pattern). Written **and applied** to
  the live instance.
- `docs/third-party-apis.md` — third-party API requirements for the whole build.
- `docs/deployment.md` — hosting and ops for safesphere.me: the Cloudflare
  tunnel, the serving container, CI/CD, cache strategy, and the gotchas that
  have already cost debugging time once.
- `website/nginx.conf` — origin nginx config for the serving container
  (HTTPS redirect + cache headers). Changing it requires **recreating** the
  container, not just reloading nginx — see `docs/deployment.md`.
- `mobile-app/victim-app/` — Flutter app, **Android only** for this round
  (iOS deferred, not ruled out) — SOS, bystander reporting, nearby safe
  points, and a real mesh-relay transport fallback (see that app's README).
- `mobile-app/police-app/` — Android app for police: mobile view of the dashboard.
- `website/dashboard/` — police authority dashboard (web).
- `website/landing-page/` — public landing page for the project, with real
  APK download links kept in sync with each release build.

## What's NOT built (see each README's "Known gaps" for full detail)

SMS fallback (Exotel), push notifications (FCM), reverse geocoding, iOS,
an automated test suite beyond a couple of widget tests, mesh-relayed
cancel, mesh packet encryption. The mesh-relay transport itself (see
victim-app README) **is** built and wired in, verified running on-device —
it's the cancel path and real two-phone verification that are still open.
