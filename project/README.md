# SafeSphere — Project

Product name is **SafeSphere**; "Flatline Mesh" is the internal codename for
the three-layer detection concept (still used for the DB's `fl_` table
prefix and in some internal docs/comments — harmless, not user-facing).
Real-product build, separate from `poc-dashboard/` (which stays as the working demo).
Backend for everything below is the same self-hosted Supabase instance the POC uses
(see `poc-dashboard/README.md`). This folder's own schema lives in `db/` —
see `db/README.md`.

## Structure

- `db/` — production schema (`profiles`, `devices`, `incidents`, `safe_points`,
  `sms_fallback_log`) with real RLS, replacing the POC's open-demo policies.
  Written, not yet applied.
- `docs/third-party-apis.md` — third-party API requirements for the whole build.
- `mobile-app/victim-app/` — Flutter app (iOS + Android) for victims: SOS,
  bystander reporting, nearby safe points.
- `mobile-app/police-app/` — Android app for police: mobile view of the dashboard.
- `website/dashboard/` — police authority dashboard (web).
- `website/landing-page/` — public landing page for the project.

App/website code isn't implemented yet — pending scope/tech confirmation
before build starts.
