import { defineConfig } from 'vite';
import { resolve } from 'path';

export default defineConfig({
  // 'mpa' turns off Vite's SPA catch-all (serving root index.html for any
  // unmatched path) — without it, /dashboard/ was being swallowed by that
  // fallback instead of reaching the real static build at
  // public/dashboard/index.html.
  appType: 'mpa',
  server: {
    allowedHosts: true,
  },
  build: {
    // Two entry points: the citizen landing (/) and the authority page
    // (/authority → authority/index.html). Without listing them here Vite
    // only builds the root index.html and the authority page never ships.
    rollupOptions: {
      input: {
        main: resolve(__dirname, 'index.html'),
        authority: resolve(__dirname, 'authority/index.html'),
      },
    },
  },
});
