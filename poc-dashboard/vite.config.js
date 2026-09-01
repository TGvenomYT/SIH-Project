import { defineConfig } from 'vite';

// allowedHosts: true so the cloudflared quick-tunnel hostname (which changes
// every run) isn't blocked by Vite's Host-header check. Fine for a local demo
// tunnel shared with the team; don't carry this into a real deployment.
export default defineConfig({
  server: {
    allowedHosts: true,
  },
});
