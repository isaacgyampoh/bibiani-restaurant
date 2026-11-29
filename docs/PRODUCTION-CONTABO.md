# MY FOOD production — Contabo (since 29 Nov 2026)

Live at **https://www.chefelisha.cc** and **https://chefelisha.cc** since 2026-11-29 ≈ 23:00 UTC.
Previous hosting (Cloudflare Worker + hosted Supabase `lgoirbfyspuflqekrcgp`) is kept, frozen, for
rollback and retirement (§7). How the move was done: `migration-package/CUTOVER.md`.

## 1. Architecture

| Part | Where |
|---|---|
| Server | Contabo VPS 169.58.120.116 (instance 203772835), shared with Everytinroom, Bedtime, Esther; platform `/srv/central` from `everytinroom-pos/deploy` |
| DNS | Cloudflare zone chefelisha.cc: `A www` and `A @` → 169.58.120.116, **DNS only** |
| HTTPS | the shared `central-caddy`, Let's Encrypt; MY FOOD's site `/srv/central/compose/caddy-sites/myfood.caddy` |
| Database | shared `central-postgres` (Postgres 17.6), database `myfood`, API login `rp_api` |
| Sign-in | self-hosted Auth (GoTrue v2.197.0) `myfood-auth`, at `/auth/v1` on the restaurant's address |
| Photos | Storage `myfood-storage` (`/storage/v1`) over MY FOOD's own S3 store `myfood-objects` (SeaweedFS, volume `myfood_objects`, 512 MB) — R2 not yet |
| Live updates | Realtime `myfood.realtime` (`/realtime/v1`) |
| App | `myfood-api` (Hono) and `myfood-web` (static), compose project `myfood_app` |
| Isolation | MY FOOD's own networks `app_myfood_db` / `app_myfood_edge`; own database, credentials, volumes |

Everything the browser uses is same-origin under the restaurant's address; its security policy forbids
any other connection (Supabase included).

## 2. Access and deploying

Only through MY FOOD's own account (no root key exists, by design):

    ssh -i ~/.ssh/myfood_contabo myfood-deploy@169.58.120.116 'sudo -n myfoodctl <verb>'

`myfoodctl` (source `migration-package/access/myfoodctl`, reinstalled by every deploy): `status`,
`report` (devices, versions, today's trading, printing, old sessions), `monitor`, `logs <svc>`,
`status-backups`, `backup-now <mode>`, `offsite-verify`, `cleanup [age]`, `set-secret <NAME>` (stdin),
`auth-sync`, `deploy`, `acceptance` (refused on the production names).

**Deploy a new release** (only commits on `main`, and only after CI and the VPS staging workflow pass;
outside service hours — the API restarts for a few seconds):

    sudo -n myfoodctl deploy <full commit> --host www.chefelisha.cc --host chefelisha.cc --host myfood.169-58-120-116.sslip.io

Never add `--restore` (it replaces the live data) or `--staging` on production. Caddy is reloaded
gracefully (SIGUSR1) only when MY FOOD's site changes; it is never restarted.

## 3. Backups

| What | When | Kept | Where |
|---|---|---|---|
| database snapshot | every 5 min | 2 h (24) | server `/srv/myfood/backups/snapshots` |
| database | hourly | 48 h | server `/srv/myfood/backups/hourly` |
| database + photo store | 02:05 UTC | 14 days | server `/srv/myfood/backups` |
| database (plain SQL, age-encrypted) | every 3 h | 90 days | platform off-site bucket, uploader `backup-offsite.py` |
| photos + recovery configuration (age-encrypted bundle `myfood_files-*`) | 02:05 UTC | 90 days | same off-site bucket (uploaded 02:15) |
| platform's own nightly | 02:15 | 90 days | same bucket (MY FOOD registered) |

Off-site copies are encrypted to the platform backup key **whose private half the owner holds** (the
same as Everytinroom's). `myfoodctl offsite-verify` downloads the newest copies back and compares them
byte for byte. Copies on the Mac (`~/restaurant-migration/vault`, iCloud Drive "MY FOOD backups
(encrypted)") use the Keychain key `myfood-backup-key`, also stored root-only on the server.

## 4. Recovery

* **Database damaged, server fine** (lose ≤ 5 min): take the newest snapshot, restore with
  `deploy.sh --restore` from a reviewed commit (it verifies every table and reconciles), ≈ 5–10 min.
* **Server lost** (lose ≤ 3 h): on any Ubuntu server with the platform bootstrapped, download the
  newest `myfood-*.sql.gz.age` and `myfood_files-*.sql.gz.age`, decrypt with the owner's age key,
  restore the database, the photo store and the configuration (RESTORE.txt inside the bundle), deploy,
  point DNS. ≈ 45–60 min once a server is available. Not yet rehearsed end to end with decryption
  (needs the owner's key).

## 5. Monitoring

* **On the server, every 5 min** (`/usr/local/sbin/myfood-monitor`): readiness through the real
  address, MY FOOD's containers, the photo store (and its restarts), snapshot and off-site freshness,
  disk. A change of state is pushed to the private ntfy topic (subscribe once in the ntfy app; topic in
  `~/restaurant-migration/ntfy-topic.txt`, stored root-only on the server). `myfoodctl monitor` shows it.
* **GitHub `monitor.yml`**: readiness, error rates and printing health via `/v1/ops/health`
  (GitHub runs it irregularly; the server monitor is the primary).

## 6. Desktop apps (MY FOOD Hub, MY FOOD Printing)

Released by pushing a tag `v<version>` matching `apps/desktop/package.json`; `release-config` selects
the public config (`production.server.json` since 1.1.3: everything at www.chefelisha.cc). Installed
apps update on restart (electron-updater; Hub channel `latest.yml`, Printing `printing.yml`). Before a
release: run the **Desktop upgrade test** workflow against the build. Installers are not code-signed.

1.1.3 SHA-256: Hub `3d1bacdb7cf3574e9572b15220e51a4087862e14c1947ebe202125a4d4f5be0b`,
Printing `70d0e9e32482a8670a41e81ebf0a8cafdf5ab9486e2bf5cff9bf1007cf966fa7`.

## 7. Retiring hosted Supabase (needs the owner's explicit approval)

Supabase is frozen (`rp_api` NOLOGIN), not deleted. Before deleting:

- [ ] `myfoodctl report` shows **no** logins still using a hosted session for 3 days running
- [ ] every active device reloaded / on 1.1.3 (`report` → version column)
- [ ] `compose/supabase-transition-jwks.json` removed and production redeployed (old sessions refused)
- [ ] session sync stopped (`SUPABASE_SYNC_DSN` deleted; it stops itself after 2026-12-03)
- [ ] a final read-only full backup of Supabase kept (vault + off-site) — already taken 2026-11-29 22:50
- [ ] the Cloudflare Worker `my-food-production` and the GitHub `deploy-cloudflare.yml` removed (rollback ends)
- [ ] then the owner deletes the Supabase project in the dashboard

## 8. Open items

* **Printing**: the only print agent (PRINT-AGENT-01, 1.1.1) was last seen 5 Oct; 397 print jobs are
  queued. Starting it would print them all: cancel old jobs first (owner's decision).
* **R2**: needs *Workers R2 Storage: Edit* and *Account API Tokens: Edit* on the Cloudflare token.
* **Esther hardening** (separate task, Esther's own maintenance window): `esther-deploy` is in the
  docker group (root-equivalent). Replace with a root-owned `estherctl` wrapper covering exactly what
  `deployment/deploy.sh`, `backup-and-ship.sh` and `migrate-staging-to-server.sh` run (compose build /
  up / run tools / logs / exec postgres), test a deploy, backup and rollback through it, then remove the
  group membership — following `BEDTIME-BEDDINGS-HOME/deploy/access/install-deploy-account.sh`.
* **Key escrow**: copy "MY FOOD backup encryption key" (Keychain) into the owner's password manager.
