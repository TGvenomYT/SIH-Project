# Landing page

Public-facing static page for SafeSphere — pitch, the three-layer
detection concept, team credit, and links out to the dashboard and the two
Android apps. No backend, no Supabase, no auth — plain Vite serving static
HTML/CSS.

## Run it

```
npm install
npm run dev
```

## Deployed

**Live at https://safesphere.me/ since 2026-09-04.** Built output is served
by the `sih-website` nginx container and deployed automatically by CI on
push to `main` — see `project/docs/deployment.md` for the full picture.

Both of the "revisit before the judged demo" items below are **now
resolved**, and the notes are kept only as history:

- The dashboard link is a same-origin relative path (`/dashboard/index.html`),
  so it resolves on whatever host serves this page — no hardcoded
  `localhost`. The dashboard build is copied into `public/dashboard/` at
  build time (that directory is generated and gitignored).
- APK links are same-origin `/downloads/*.apk`, not the old Tailscale-only
  IP, so they work for anyone on the public internet.

## Known gaps / TODO (historical — see above for current state)

- **Fixed 2026-08-31 (found during E2E testing)**: the "Officer login" /
  "Open authority dashboard" links pointed to
  `https://flatline-mesh-dashboard.example` — a `.example` domain (reserved
  by RFC 2606 to never resolve), so they were unconditionally broken for
  everyone, not just a placeholder needing eventual replacement. Pointed at
  `http://localhost:5174` instead so the demo actually works when both dev
  servers are running on the presenter's laptop (the realistic hackathon
  demo setup). **User confirmed 2026-08-31: staying on `localhost:5174`
  for now, hosting not decided yet** — revisit before the actual judged
  demo (a judge on a different machine won't be able to follow these
  links as-is; fine as long as the demo runs both dev servers on the
  presenter's own laptop).
- **Fixed 2026-08-31**: both app cards now have real "Download now" links
  to debug APKs (Play Store publishing is still a later step, see
  `project/docs/third-party-apis.md` — this is direct-sideload only, not
  a store listing). The two APKs are freshly rebuilt from current source
  and served from a small standalone nginx container on myserver:
  `http://100.100.35.38:8090/safesphere-victim.apk` and
  `.../safesphere-police.apk`. Verified: on-disk MD5 on myserver matches
  the local build output exactly, and the HTTP endpoint returns the
  correct `Content-Length` with `Accept-Ranges: bytes` (resumable
  downloads) — a partial fetch through the actual endpoint confirmed
  valid, uncorrupted ZIP/APK data from byte 0.
  - **Reachability**: `100.100.35.38` is myserver's Tailscale IP — these
    links only work for devices on the team's tailnet right now, same
    reachability envelope as everything else in this project's dev setup
    (matches the dashboard's own `localhost`-for-now situation). Not
    reachable to a judge on an unrelated network. Revisit once/if a real
    domain exists (see the dashboard-hosting note above — myserver also
    already runs **Coolify**, a self-hosted deploy platform, discovered
    while setting this up — worth considering for the dashboard's eventual
    home too once there's a domain, rather than the standalone container
    pattern used here for the APKs).
  - **How it's served**: standalone Docker container (`docker run -d
    --name safesphere-downloads -p 8090:80 -v
    ~/safesphere-downloads:/usr/share/nginx/html:ro --restart
    unless-stopped nginx:alpine`) on myserver, deliberately NOT touching
    the box's existing native nginx (already serving n8n and gated by
    `sudo`, which isn't available non-interactively) — fully isolated,
    trivially removable (`docker rm -f safesphere-downloads`).
  - **To update the APKs after further code changes**: rebuild
    (`flutter build apk --debug` in each app dir), `scp` the two files to
    `myserver:~/safesphere-downloads/` under the same filenames — the
    running container picks up the new files immediately (bind-mounted
    directory, no rebuild/restart needed).
- No weather/flood-risk widget — deliberately descoped in the Flatline
  Mesh pivot (see `project/docs/third-party-apis.md`); only add back if
  the team decides to reintroduce it.
