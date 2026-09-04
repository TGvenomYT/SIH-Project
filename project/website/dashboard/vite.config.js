import { defineConfig } from 'vite';

export default defineConfig({
  // Lets a production build be dropped at landing-page/public/dashboard/ and
  // served from that sub-path under the landing page's own origin — the
  // "Officer login" / "Open authority dashboard" links need this so they
  // resolve on whatever host the landing page itself is reachable at
  // (a cloudflared tunnel hostname included) instead of a hardcoded
  // localhost URL that only ever worked on the machine running the dev
  // server. Dev mode (`npm run dev`) is unaffected — base only changes
  // asset URLs, not the dev server's own port/host.
  base: '/dashboard/',
  server: {
    allowedHosts: true,
  },
});
