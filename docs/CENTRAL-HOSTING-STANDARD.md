# Central Contabo hosting — standard for every application

Server: Contabo VPS **169.58.120.116** (instance 203772835; Ubuntu 24.04; 6 vCPU, 12 GB RAM, 193 GB).
Platform: `/srv/central` from `isaacgyampoh/everytinroom-pos` → `deploy/` (private; CI reads it with a
read-only deploy key at a pinned commit). Applications on 2026-11-30: **Everytinroom**, **Bedtime**,
**Esther** (adwoagyanwah.com), **MY FOOD** (www.chefelisha.cc). MY FOOD is the reference implementation
of this standard: `migration-package/` in this repository.

## 1. What the platform gives every application

| Need | How |
|---|---|
| Database | own database in the shared `central-postgres` (Postgres 17.6), own roles; `provision-app.sh --name <app>` |
| Isolation | own networks `app_<app>_db` / `app_<app>_edge`; Caddy and Postgres join them, no other app does |
| HTTPS | shared `central-caddy` (Let's Encrypt), one site file per app in `/srv/central/compose/caddy-sites/` |
| Supabase-compatible services | optional per app: Auth (GoTrue), Storage, Realtime, PostgREST, functions (`--auth --storage --realtime …`) |
| Nightly encrypted off-site | `scripts/backup-nightly.sh` 02:15: every registered database → age (owner's key) → private R2 bucket, 90 days |
| Capacity / platform monitor | `capacity.sh` hourly; `monitor.py` (Everytinroom), `bedtime-monitor.py` |

## 2. The standard each application adds (MY FOOD's implementation)

| Area | Standard | MY FOOD |
|---|---|---|
| **Access** | own system account `<app>-deploy`, **no docker group**, one root-owned wrapper `<app>ctl` via a visudo-checked sudoers line; code deployed only from reviewed commits | `myfood-deploy` + `myfoodctl` (wrapper lives in the repo; reinstalled by each deploy) |
| **Deploy** | one idempotent script; never restarts the shared Caddy (validate, then graceful `SIGUSR1` reload, put back on failure); infrastructure-only deploys reuse running images; readiness with one overall deadline and a real certificate check | `migration-package/deploy.sh` |
| **Rollback** | previous images kept until the next successful deploy; database restore path verified row by row | `deploy.sh --restore` + `copy-verify.py` |
| **Resource limits** | memory limit on every container; logs rotated (10 MB × 3) | compose `deploy.resources.limits` |
| **Health / recovery** | healthchecks; `restart: unless-stopped` | all MY FOOD services |
| **Backups (local)** | database every 5 min (2 h), hourly (48 h), nightly db + media (14 d); verified (`pg_restore -l`), checksummed, one lock | `/usr/local/sbin/myfood-backup` |
| **Backups (off-site)** | every 3 h + nightly media and recovery-configuration bundle, **age-encrypted to the owner's key**, uploaded with the platform's uploader under the platform lock; retrieval checked byte for byte | `myfoodctl offsite-verify` |
| **Restore rehearsal** | decrypt with the owner key in an isolated container, restore, reconcile against the source, media by checksum | done for MY FOOD 2026-11-30 (`docs/PRODUCTION-CONTABO.md` §4) |
| **Monitoring** | every 5 min on the server: readiness, containers, storage, backup freshness, disk, certificate expiry, database, scheduled jobs, app-specific failures; alert on change only, no data in messages | `/usr/local/sbin/myfood-monitor` |
| **Alerts** | authenticated channel (self-hosted ntfy, deny-all, read-only subscriber, write-only publisher) | `https://alerts.chefelisha.cc` |
| **Tests before production** | CI + a throwaway-server run of the whole stack (bootstrap → deploy → browser suite → backup/restore/reconcile → repeat deploy restarts nothing → negative control) | `.github/workflows/vps-staging.yml` |

## 3. Adding a new application (checklist)

1. Owner, once, Contabo console as root: install `<app>-deploy` + `<app>ctl` (copy `migration-package/access/`).
2. `provision-app.sh --name <app> --no-start [--auth --storage --realtime]`; the app's deploy script creates
   its networks, starts its services with final settings, writes its Caddy site (validated, graceful reload).
3. Own containers on `app_<app>_*` networks only; memory limits; healthchecks; no published ports; no
   Docker socket; secrets in mode-600 env files outside the repository.
4. Copy MY FOOD's backup script and monitor (rename), register cron lines; set the app's alert login.
5. DNS: an A record to the server, **DNS only** (Caddy issues the certificate).
6. Before going live: throwaway-server run green, restore rehearsal from the off-site copy.

## 4. State of the other applications (2026-11-30)

| | Everytinroom | Bedtime | Esther |
|---|---|---|---|
| Restricted deploy account | none (root, owner) | `bedtime-deploy` + `bedtimectl` | `esther-deploy` **in docker group** → `estherctl` ready (needs one root step) |
| Nightly encrypted off-site DB | yes (platform) | yes (platform) | yes (own, encrypted, R2) |
| 5-min / hourly snapshots | no | no | no |
| Media off-site | platform/R2 | platform/R2 | own (media archive in nightly) |
| Server-side monitor | `monitor.py` | `bedtime-monitor.py` | own `monitor.sh` (5 min) |
| Restore rehearsed from off-site | per its own records | per its own records | per its own records |

Bringing the others up to §2 (snapshots, hourly, alerting, rehearsal) is a platform change: it needs
root on the server (owner, console) or each application's own maintenance window. MY FOOD's account is
deliberately unable to reach other applications' databases, cron or credentials.

## 5. Keys and credentials

* **Platform backup key (age identity)**: decrypts every off-site copy of every app. On the owner's Mac in
  the login Keychain (`platform-age-backup-key`) and a plaintext file in Downloads (to be removed once the
  owner has an independent copy, e.g. Apple Passwords / iCloud Keychain).
* Per-app secrets: `/srv/central/apps/<app>/.env` (root, 600); MY FOOD extra secrets
  `/var/lib/myfood/secrets` (root only), all also inside MY FOOD's encrypted off-site files bundle.
* Cloudflare: zone and Workers via the API token in the MY FOOD repo's `.cloudflare/.token` (git-ignored);
  R2 not permitted for that token.
