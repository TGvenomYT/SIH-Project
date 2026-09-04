# SafeSphere — SIH 2026, Disaster Management / Flood Control

**Live at [safesphere.me](https://safesphere.me)**

Passive victim detection for flood response. The core idea: every existing
disaster app assumes the victim can *act* — send an SMS, call IVR, open an
app, press a button. SafeSphere is built for the victim who can't, because
they're unconscious, trapped, or otherwise incapacitated.

Three detection layers:

1. **Ambient stillness detection** — phones passively signal presence and
   last-touch. 3+ stalled devices within 150m, no motion for 20+ minutes,
   inside an authority-declared active flood zone → flagged as a distress
   cluster. Requires no action from the victim, ever.
2. **Explicit SOS** — hold-to-confirm, with honest sending/relaying/delivered
   states rather than a fake instant checkmark.
3. **Bystander report** — anyone nearby can report someone who can't act.
   No login.

"Flatline Mesh" is the internal codename for that three-layer concept — it's
why the DB tables are `fl_`-prefixed. Nothing user-facing uses that name.

## Structure

- `project/` — **the real product.** Two Android apps, the officer dashboard,
  the landing page, and the production DB schema. Start at
  `project/README.md`.
- `project/docs/deployment.md` — how safesphere.me is actually hosted and
  deployed. Read this before touching infrastructure.
- `docs/prior-art-citations.docx` — literature review done before committing
  to the concept: what already exists in research and prior hackathon work,
  and where the honest gap is. Cite this when asked about novelty.
- `poc-dashboard/` — the original proof of concept. **Superseded and frozen.**
  Kept as a working demo of the detection mechanic; not deployed, not
  maintained, not part of the product build. Don't develop against it.

## Status (2026-09-04)

All four product surfaces are **built, deployed, and verified against the
live backend**: landing page, officer dashboard, victim app, police app.
Public domain is live with TLS, CI/CD auto-deploys the website on push, and
both apps are downloadable directly from the site.

Full end-to-end testing has been done on-device (Android emulator) and
against the live API. Remaining known gaps are listed per-component in each
subfolder's README — the honest summary is in `project/README.md`.

## Honest positioning

Both halves of the core mechanic are independently validated in published
research — accelerometer-based distress inference (Yoon et al., 2015) and
passive BLE ad-hoc victim discovery (Longo et al., 2024) — but no shipped
product combining them was found. The claim is therefore **first working
implementation of validated but unshipped research**, specialised for
offline flood response in an Indian context. Not an unprecedented idea, and
the pitch shouldn't claim otherwise. See the prior-art doc for the full
citation list, including prior SIH work in the same space.
