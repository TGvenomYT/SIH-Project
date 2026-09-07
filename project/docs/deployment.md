# Deployment & Operations — safesphere.me

Everything below is live as of 2026-09-04. This is the whole path from a
`git push` to what a judge sees in a browser.

---

## What's live, where

| URL | What it serves |
|---|---|
| `https://safesphere.me/` | Public landing page |
| `https://safesphere.me/dashboard/` | Officer authority dashboard (login required) |
| `https://safesphere.me/downloads/safesphere-victim.apk` | Victim app (direct sideload) — **linked from the landing page with a `?v=` token, see "Publishing an APK" below** |
| `https://safesphere.me/downloads/safesphere-police.apk` | Police app (direct sideload) |
| `https://safesphere.me/rest/v1/*`, `/auth/v1/*`, `/realtime/v1/*`, `/storage/v1/*`, `/functions/v1/*` | Supabase API, proxied to Kong |

**One domain, no subdomains.** The API is split off by *path*, not by
hostname — `VITE_SUPABASE_URL` is just `https://safesphere.me`, and the
tunnel routes those five path prefixes to Kong while everything else falls
through to the static site. This was a deliberate call, not an accident of
setup.

---

## The serving path

```
browser
  └─ HTTPS ─> Cloudflare edge            (TLS terminates here; free Universal SSL cert)
       └─ Cloudflare Tunnel              (outbound-only from the server; no inbound ports)
            └─ myserver (home, Ubuntu)
                 ├─ :8092  nginx container "sih-website"  → static site + /dashboard + /downloads
                 └─ :8005  Supabase Kong                  → /rest/v1, /auth/v1, /realtime/v1, ...
```

### Why a tunnel and not port forwarding

The origin is a **residential connection behind an Airtel router**. Two
problems ruled port-forwarding out:

1. The router's port-forward/UPnP behaviour was never confirmed, and the
   public IP (`171.76.106.52` at time of writing) is not guaranteed static.
2. Docker publishes container ports *below* ufw's rules on this box, so
   "just open 80/443" would have exposed more than intended.

A Cloudflare Tunnel needs **zero inbound ports** and doesn't care what the
public IP is, which sidesteps both. It also means the origin IP is never
exposed to visitors.

### Tunnel details

- Tunnel name `safesphere`, ID `924a691b-6642-4d7a-aece-3b186c381bd8`
- Config: `~/.cloudflared/config.yml` on myserver
- Credentials: `~/.cloudflared/<tunnel-id>.json` (**secret** — never commit)
- Runs as a **systemd service**: `/etc/systemd/system/cloudflared.service`,
  enabled at boot, `Restart=on-failure`, runs as the `rathinaswamy` user
  (not root — it doesn't need root and shouldn't have it).

```bash
sudo systemctl status cloudflared      # health
journalctl -u cloudflared -f           # live logs
```

**Known benign log noise:** the connectivity pre-check reports
`region2.v2.argotunnel.com` QUIC/TCP as blocked and prints
`SUMMARY: Environment has critical failures`. This is *not* fatal — region1
connects fine and four edge connections register normally. Ignore it unless
`Registered tunnel connection` lines stop appearing.

---

## The website container

```bash
docker run -d --name sih-website \
  -p 8092:80 \
  -v ~/SIH-Project/project/website/landing-page/dist:/usr/share/nginx/html:ro \
  -v ~/SIH-Project/project/website/nginx.conf:/etc/nginx/conf.d/default.conf:ro \
  --restart unless-stopped \
  nginx:alpine
```

Deliberately a **standalone container**, not the box's native nginx — that
one already serves n8n and is `sudo`-gated, which isn't available
non-interactively. Same isolation pattern as `safesphere-downloads`.

The document root is a **bind mount of the build output**, so a deploy is
just "replace the files" — no image rebuild, no container restart.

### ⚠️ Editing `nginx.conf` requires recreating the container

It's a **single-file** bind mount. `git pull` replaces the file with a new
inode, which orphans the mount — the container keeps serving the *old*
config and `nginx -s reload` won't help, because it re-reads the stale
inode. After changing `nginx.conf`:

```bash
docker rm -f sih-website && docker run -d --name sih-website ...   # full command above
```

This cost real debugging time once. Don't repeat it.

### What `nginx.conf` does

- **`http://` → `https://` redirect**, keyed on `X-Forwarded-Proto`.
  `$scheme` is always `http` here (TLS ends at Cloudflare), so it can't be
  used. Without this, Cloudflare happily serves plain HTTP and the browser
  shows "Not Secure".
- **`/assets/` → `max-age=31536000, immutable`.** Vite content-hashes these
  filenames, so caching forever is safe.
- **`*.html` and `sw.js`/`registerSW.js` → `no-cache`.** A deploy must go
  live immediately, and a stale cached service worker can pin an old build
  indefinitely.

---

## CI/CD

`.github/workflows/deploy-website.yml` — runs on push to `main` touching
`project/website/**`, or manually via `workflow_dispatch`.

Runs on a **self-hosted GitHub Actions runner on myserver** (`~/actions-runner`,
labels `self-hosted,myserver`). Self-hosted because it needs local Docker and
filesystem access, and because the runner connects *outbound* to GitHub — no
inbound ports, same reasoning as the tunnel. No SSH keys are shared with GitHub.

Pipeline: reclaim workspace ownership → checkout → write dashboard `.env` →
build dashboard → copy into `landing-page/public/dashboard` → build
landing-page → bundle APKs → `rsync` into the live-served path → smoke test
(local *and* public URL).

### Three real failure modes this pipeline hit, and their fixes

1. **`npm install` → `ETIMEDOUT`.** This box's outbound network is
   intermittently flaky. Fixed with npm retry config plus a 3-attempt loop.
   If a build fails on network, re-run before investigating anything else.
2. **Root-owned build output.** The `node:20` build container writes as
   root, so the runner user then can't `mkdir` inside `dist/`. Fixed by
   doing mkdir+copy+chown together inside one root container.
3. **Root-owned leftovers broke the *next* run's checkout** (`EACCES` on
   unlink). Fixed with a "reclaim ownership of workspace" step that runs
   first, every run.

### Starting the runner

It runs via `nohup ./run.sh` and is **not** a systemd service — it will not
survive a reboot. Making it one is an open task.

```bash
cd ~/actions-runner && nohup ./run.sh > runner.log 2>&1 & disown
```

---

## Mobile app releases

APKs are **not** built by CI — that needs the Android SDK and Flutter, which
aren't installed on myserver. Builds happen on the developer Mac:

```bash
cd project/mobile-app/victim-app && flutter build apk --release
../verify-apk.sh build/app/outputs/flutter-apk/app-release.apk
scp build/app/outputs/flutter-apk/app-release.apk \
    myserver:~/safesphere-downloads/safesphere-victim.apk
```

> **`--release`, not `--debug`.** This block said `--debug` until
> 2026-09-07, which is how a 226MB debug build ended up published and
> pointing at a tailnet-only backend. Follow the full checklist below.

CI's bundling step copies from `~/safesphere-downloads/` into the site, so
uploading there is what publishes a new APK.

**Always verify the checksum after upload.** These are ~50MB each over a
residential *upload* link and transfers have been silently truncated before:

```bash
md5 build/app/outputs/flutter-apk/app-release.apk
ssh myserver 'md5sum ~/safesphere-downloads/safesphere-victim.apk'
```

### Publishing an APK — the full checklist

Uploading and running the workflow is **not** enough. On 2026-09-07 both
steps succeeded and the site still handed out the previous build for hours.

1. Fix the env the app actually **bundles** — they differ:
   `victim-app/.env` (root) but `police-app/assets/.env`. Both gitignored.
   `SUPABASE_URL=https://safesphere.me` — never a `100.100.x.x` tailnet
   address, which is unreachable for any real user.
2. `flutter build apk --release`. A debug build is ~4x the size and must
   never be published (the ones live until 2026-09-07 were 226MB/193MB
   debug; releases are ~53MB/52MB).
3. Run **`project/mobile-app/verify-apk.sh <apk>...`**. It reads the env
   from inside the APK — checking the source tree is exactly what failed
   here — and refuses tailnet addresses and debug-sized builds.
4. `scp` to `myserver:~/safesphere-downloads/`, then compare `md5` locally
   against `md5sum` on the server. Transfers have silently truncated.
5. Run the Deploy website workflow; it bundles from that directory.
6. **Bump the `?v=` token on both links in `landing-page/index.html`.**
   Cloudflare caches the APK at the edge for 4h and will keep serving the
   old file at the same URL. There is no Cloudflare API token on the Mac
   or the server to purge with; a new query string is a new cache key.
7. Download from the **public URL** and run `verify-apk.sh` on that file.
   Every step above can pass while the site still serves a broken app.
   This is the only step that proves it did not.

---

## Frontend caching

The dashboard registers a **service worker** (`vite-plugin-pwa`, Workbox
`generateSW`) scoped to `/dashboard/`, precaching the app shell. The origin
is a home connection behind a tunnel, so a repeat visit skipping that hop
entirely is a large win.

`registerType: 'autoUpdate'`. Scope is deliberately `/dashboard/` and the
navigate-fallback denylist excludes `/rest/v1/` and `/auth/v1/` — the
service worker must never cache or fall back over the API.

**When debugging "my change isn't showing up": hard-refresh (⌘⇧R), or use a
private window.** A normal reload can be served by the service worker.

---

## Known open items

- **Runner isn't a systemd service** — won't survive a reboot.
- **Cloudflare Browser Cache TTL** is at its 4h default, which overrides the
  origin's `no-cache` on `sw.js` at the edge. Set it to *Respect Existing
  Headers* under Caching → Configuration. Low impact: browsers bypass HTTP
  cache for a service worker's own script anyway.
- **Public IP may not be static.** Doesn't matter while the tunnel is used
  (it makes outbound connections), but any future direct-IP DNS record would
  need dynamic DNS.

---

## Open items (2026-09-05)

### The runner is still not a systemd service

`~/actions-runner` is started with `nohup ./run.sh &`, so it survives an
SSH disconnect but not a reboot. The unit file is ready at
`project/docs/actions-runner.service`. It needs sudo, so run these on
myserver by hand (they are safe to run while the current nohup'd runner is
alive — stop that one first so two runners don't race for the same job):

```bash
pkill -f 'actions-runner/bin/Runner.Listener'      # stop the nohup'd one
sudo cp ~/SIH-Project/project/docs/actions-runner.service \
        /etc/systemd/system/actions-runner.service
sudo systemctl daemon-reload
sudo systemctl enable --now actions-runner
systemctl status actions-runner --no-pager        # should be active (running)
```

Verify by pushing a no-op change under `project/website/**` and watching
the job get picked up, then `sudo reboot` and confirm the runner comes
back on its own.

### `flutter test` is not wired into CI

The victim app has real unit tests (`project/mobile-app/victim-app/test/`,
9 passing as of 2026-09-05) but they run **on a developer machine only**.
The runner box has no Flutter SDK and no JDK — verified, not assumed:

```bash
ssh myserver 'which flutter dart java'   # -> nothing
```

Two ways to close this, neither of which was worth doing on deadline
night:

1. **Containerised job** — add a step running
   `ghcr.io/cirruslabs/flutter:stable` and `flutter test` inside it. One
   ~3GB image pull on a connection that already times out `npm install`
   often enough to need retry logic (see the gotchas above). Cheapest
   long-term option once the network is not a deadline risk.
2. **Install the SDK on the box** — ~2GB plus a JDK, on a machine shared
   with several other live projects. Faster per-run, more to maintain.

Until then, run them before pushing app changes:

```bash
cd project/mobile-app/victim-app && flutter test
```

APKs are still built on the Mac and `scp`'d — that part is unchanged, and
is the same reason CI can't build them either.

### Services running on myserver

| container | what it is | survives reboot |
| --- | --- | --- |
| `sih-website` | static site + dashboard (nginx) | yes |
| `safesphere-downloads` | APK downloads (nginx) | yes |
| `safesphere-cwc-crawler` | CWC flood-gauge poller (see `project/services/cwc-gauge-crawler/`) | yes (`--restart unless-stopped`) |
| cloudflared | systemd unit | yes |
| `~/actions-runner` | CI runner, `nohup ./run.sh` | **no** — still open, see above |

---

## Staging: test.safesphere.me (2026-09-06)

The `feature/2026-09-05-ideation` branch is served at
**https://test.safesphere.me** so it can be tested before it replaces the
live dashboard. `main` and safesphere.me are untouched — verified by
diffing the served bundles (staging has `fl_hazard_zones`, production
does not).

- Container `sih-website-test` (`nginx:alpine`, port **8093**), serving
  `~/sih-website-test/dist`, reusing the same `nginx.conf` as production
  (it is host-agnostic — the HTTPS redirect keys off `X-Forwarded-Proto`).
- Same tunnel, extra ingress rules. The API is routed on the staging
  hostname too (`/rest|auth|realtime|storage|functions/v1/*` →
  `localhost:8005`) so the dashboard calls it **same-origin** and no CORS
  question arises; `VITE_SUPABASE_URL=https://test.safesphere.me` for that
  build only.
- `robots.txt` disallows everything.
- Built on the Mac and shipped as a tarball (the server has no npm outside
  containers). APK md5 verified after upload, as always.

**Staging shares production's database.** There is one Supabase instance
and the `fl_` migrations are already applied to it. This isolates the
code, not the data: anything acknowledged, armed, or registered on
test.safesphere.me writes to the same rows the live dashboard shows.

### ⚠️ `kill -HUP` does NOT reload cloudflared — it stops it

Adding the staging ingress rules needed a config reload. `SIGHUP` looked
like the sudo-free way to do it. It is not: cloudflared 2026.8.3 treats
SIGHUP as a shutdown signal, the unit logged *"Deactivated successfully"*,
and **safesphere.me went down** until the process was started again.
`Restart=on-failure` did not bring it back.

To apply an ingress change, restart the service:

```bash
sudo systemctl restart cloudflared
```

There is no non-interactive sudo on this box, so an agent or script
cannot do this — it needs a real terminal.

### Keeping the tunnel up (2026-09-06)

Three independent layers now, none of which needs sudo to keep working:

1. **`cloudflared.service` (systemd, enabled)** — the real home. Starts at
   boot on its own. Still the thing to `sudo systemctl restart` after a
   config change.
2. **Lingering enabled for `rathinaswamy`** (`loginctl enable-linger`, no
   sudo required) — this was the actual root cause of the tunnel dying
   twice. Processes started outside a service were being SIGTERM'd when
   the SSH session that spawned them ended; `nohup` did not help and
   neither did `setsid` (the log said *"Initiating graceful shutdown due
   to signal terminated"*). With lingering on, the user slice survives
   logout and so do its processes.
3. **A watchdog in the user crontab**, every minute:
   `~/.cloudflared/ensure-tunnel.sh`. It **defers to systemd completely** —
   if any `cloudflared` is running it exits immediately, so it can never
   create a second connector alongside the unit. It only acts when nothing
   at all is serving, which is exactly the hole that left both hostnames
   down for minutes. `flock` stops two ticks racing; every intervention is
   timestamped in `~/.cloudflared/watchdog.log`, so an unexplained restart
   leaves a trail.

The `@reboot` entry sleeps 90s first, so systemd gets first go and the
watchdog finds the tunnel already up.

**Worth knowing:** a duplicate connector would not actually break
anything — Cloudflare treats multiple connectors for one tunnel as HA —
but it makes "which process is serving traffic" ambiguous, which is
exactly what you don't want at 3am.
