import { defineConfig } from 'vite';
import { VitePWA } from 'vite-plugin-pwa';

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
  plugins: [
    VitePWA({
      // Origin (nginx) is a residential home connection behind a tunnel -
      // service-worker precaching lets a repeat visit skip that hop
      // entirely instead of re-fetching JS/CSS every load.
      registerType: 'autoUpdate',
      injectRegister: 'auto',
      scope: '/dashboard/',
      base: '/dashboard/',
      manifest: false,
      workbox: {
        globPatterns: ['**/*.{js,css,html,svg,png,woff2}'],
        navigateFallback: '/dashboard/index.html',
        // never precache/serve a stale copy of the API or the landing page
        navigateFallbackDenylist: [/^\/(?!dashboard)/, /\/rest\/v1\//, /\/auth\/v1\//],
      },
    }),
  ],
});
