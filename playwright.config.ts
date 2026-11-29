import { defineConfig } from '@playwright/test';

// Browser end-to-end tests against the local API + web app, backed by hosted Supabase DEV.
// Prerequisite: a configured DEV restaurant (.dev-accounts.json from `pnpm dev:configure-demo`).
const remote = process.env.E2E_BASE_URL; // e.g. the deployed staging URL; no local servers then

export default defineConfig({
  testDir: 'e2e',
  // E2E_SUITE=1: only real tests. The picture generators and manual QA helpers (each skips itself
  // unless its own variable is set) are left out, so they never show up as "skipped" tests.
  testIgnore: process.env.E2E_SUITE
    ? [
        '**/zz-installer-guide.spec.ts',
        '**/zz-manual-screenshots.spec.ts',
        '**/zz-qa-a11y.spec.ts', // a report, not a check: run as its own step
        '**/zz-qa-audit.spec.ts',
        '**/zz-qa-final.spec.ts',
        '**/zz-qa-new-screens.spec.ts',
        '**/zz-qa-photos.spec.ts',
        '**/zz-qa-screens.spec.ts',
        '**/zz-qa-prod-readonly.spec.ts', // production only
      ]
    : undefined,
  timeout: 240_000,
  expect: { timeout: 30_000 },
  workers: 1,
  reporter: [['list']],
  use: {
    baseURL: remote ?? 'http://127.0.0.1:5173',
    viewport: { width: 1366, height: 900 },
    trace: 'retain-on-failure',
    // A plain-HTTP staging host (the throwaway server test) is not a secure context by default;
    // the app needs one (crypto.randomUUID, service worker). Only for an explicitly named test origin.
    ...(process.env.E2E_INSECURE_ORIGIN
      ? {
          // The full Chromium build: the default headless shell ignores this flag (checked 2026-11-28).
          channel: 'chromium',
          launchOptions: {
            args: [`--unsafely-treat-insecure-origin-as-secure=${process.env.E2E_INSECURE_ORIGIN}`],
          },
        }
      : {}),
  },
  webServer: remote
    ? undefined
    : [
        {
          command: 'pnpm --filter @rp/api exec tsx --env-file=../../.env src/main.ts',
          url: 'http://127.0.0.1:8787/health',
          reuseExistingServer: true,
          timeout: 60_000,
        },
        {
          command: 'pnpm --filter @rp/web exec vite --host 127.0.0.1 --port 5173 --strictPort',
          url: 'http://127.0.0.1:5173',
          reuseExistingServer: true,
          timeout: 60_000,
        },
      ],
});
