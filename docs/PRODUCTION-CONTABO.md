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
  newest `myfood-*.sql.gz.age` and `myfood_files-*.sql.gz.age` (`myfoodctl offsite-fetch` shows how),
  decrypt with the owner's age key, create MY FOOD's roles (app_api, rp_api, myfood_auth,
  myfood_storage, myfood_realtime, supabase_realtime_admin), restore the database, the photo store and
  the configuration (RESTORE.txt inside the bundle), deploy, point DNS. ≈ 45–60 min once a server is
  available. **Rehearsed 2026-11-30 from the bucket copies**: database restored with 0 errors and
  reconciled with production (money totals, 22 logins, 14 devices identical); 330/330 photos
  byte-identical; all configuration and secrets present.

## 5. Monitoring

* **On the server, every 5 min** (`/usr/local/sbin/myfood-monitor`): readiness through the real
  address, MY FOOD's containers, the photo store (and its restarts), snapshot and off-site freshness,
  disk. A change of state is pushed to the private ntfy topic (subscribe once in the ntfy app; topic in
  `~/restaurant-migration/ntfy-topic.txt`, stored root-only on the server). `myfoodctl monitor` shows it.
* **GitHub `monitor.yml`**: readiness, error rates and printing health via `/v1/ops/health`
  (GitHub runs it irregularly; the server monitor is the primary).

## 5b. Printing protection

Print jobs not printed within `PRINT_JOB_MAX_AGE_MINUTES` (default 360) expire when an agent next asks
for work: status `cancelled`, reason `Expired: ...`, kept in the history. Authorised staff (print.manage)
can still print an expired job deliberately (Retry, audited). Duplicates are prevented by `dedupe_key`,
retries back off (2/5/15/30/60 s, 8 attempts, then `dead`), a possibly-repeated ticket is marked
POSSIBLE DUPLICATE. `myfoodctl print-audit` shows the queue; `myfoodctl print-expire <hours ≥ 24>` is the
owner-approved bulk clean-up (used 2026-11-30: 382 jobs from 4 Oct–27 Nov expired, 376 orders).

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
- [ ] session sync stopped (`SUPABASE_SYNC_DSN` deleted; it stops itself after 2026-12-02)
- [x] old-token acceptance ends by itself 2026-12-02 12:00 UTC (`AUTH_TRANSITION_UNTIL`)
- [ ] a final read-only full backup of Supabase kept (vault + off-site) — already taken 2026-11-29 22:50
- [ ] the Cloudflare Worker `my-food-production` and the GitHub `deploy-cloudflare.yml` removed (rollback ends)
- [ ] then the owner deletes the Supabase project in the dashboard

## 8. Open items

* **Printing**: the only print agent (PRINT-AGENT-01, 1.1.1) was last seen 5 Oct. Old jobs are expired
  (above), so starting it prints nothing stale.
* **R2**: needs *Workers R2 Storage: Edit* and *Account API Tokens: Edit* on the Cloudflare token.
* **Esther hardening** — ready, needs ONE root step. `esther-deploy` is in the docker group
  (root-equivalent). Replacement: `migration-package/access/esther/` — `estherctl` (root-owned; every
  action resolves Esther's compose config as root, checks it with `compose-policy.py` — no privileged,
  host namespaces, capabilities, devices, Docker socket, mounts outside /srv/esther and
  /var/backups/esther, published ports or foreign networks — freezes it into a root-owned file and runs
  docker from that copy; flags that widen a container are refused) and `install-esther-access.sh`.
  Tested in a disposable container with Esther's real resolved configuration (all Esther operations
  allowed; 10 policy attacks and 7 flag/argument attacks refused; wrapper not writable by esther-deploy).
  Steps: (1) owner, Contabo console as root: `curl -fsSL https://esther-access.nanagyams99.workers.dev|bash`
  (served bytes = commit, SHA-256 99108dbe…); (2) switch Esther's `deploy.sh`, `backup-and-ship.sh`,
  `monitor.sh` from `docker compose …` to `sudo estherctl …`, release Esther, test deploy, backup and
  monitor; (3) `sudo estherctl finalize` removes the docker group.
* **Key escrow**: the platform age key (it decrypts every off-site copy, which in turn contain the
  Mac/iCloud BACKUP_KEY) is now also in the Mac's login Keychain (`platform-age-backup-key`), proven to
  decrypt an off-site backup. The independent copy outside Mac and server must be made by the owner in
  Apple Passwords (iCloud Keychain); `~/Downloads/everytinroom-backup-key.txt` is kept until then.
* **Alerts**: MY FOOD's own ntfy at `https://alerts.chefelisha.cc`, topic `myfood-alerts`, deny-all;
  user `owner` (read-only; password in the Mac Keychain item "MY FOOD alerts …"), the monitor writes
  with its own write-only login. ntfy app: add server `https://alerts.chefelisha.cc`, log in, subscribe
  to `myfood-alerts`.
* **Infrastructure-only deploys** reuse the running app images (no app restart) when nothing they are
  built from changed since the running release.
