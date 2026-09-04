import { defineConfig } from 'vite';

export default defineConfig({
  // 'mpa' turns off Vite's SPA catch-all (serving root index.html for any
  // unmatched path) — without it, /dashboard/ was being swallowed by that
  // fallback instead of reaching the real static build at
  // public/dashboard/index.html.
  appType: 'mpa',
  server: {
    allowedHosts: true,
  },
});
