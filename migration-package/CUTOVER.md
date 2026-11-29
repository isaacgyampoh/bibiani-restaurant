# MY FOOD — cutover from Supabase to the central server

Target: the shared Contabo server **169.58.120.116** (Everytinroom, Bedtime and Esther already run
there; 6 cores, 12 GB RAM with 8.2 GB free, 168 GB disk free on 2026-11-29). MY FOOD gets its own
account (`myfood-deploy`, set up once from Contabo's console, `migration-package/access/`), its own
database, Auth, Storage, Realtime, networks and containers; everything is driven through
`sudo myfoodctl …`. Nothing here has been run against production.

## Rehearsed with production data (2026-11-29, disposable Linux VM on the Mac)

Backup of production (read-only) → `restore-and-reconcile.sh` → the platform at f3e8b61 → `deploy.sh
--restore` with production's PIN secret:

| Check | Result |
|---|---|
| backup reconciles (two restores, 1-pesewa control detected) | 94 tables, 95,527 rows, totals identical |
| server restore, row by row (`copy-verify.py`) | **91/91 tables, 95,321 rows identical** |
| Auth columns hosted Supabase has and the server lacks | 3, all empty in every row (nothing lost) |
| reconcile on the server | **RECONCILED**: totals (GHS 464,385.00 received) and invariants identical |
| PIN secret | identical to production's |
| live logins (4 staff, 14 paired devices) | **18/18**: real session refreshed, right person/device, right branch |
| photos | **330/330** stored and read back through the web address, SHA-256 identical |
| second deploy | 0 migrations, Caddy untouched, business data unchanged |
| time | full deploy with restore < 4 min; restore ≈ 1 min |

## What must not be lost

Orders, payments, kitchen tickets, stock, registers, customers, staff, logins, paired devices,
photos. The restaurant trades every day (2,615 orders and GHS 321,400 recorded by 2026-11-11),
so any copy is stale within the hour. The **final** copy is taken during a short write freeze.

## The order

### Before the day (repeatable, no effect on production)

1. **Server ready.** (The platform is already bootstrapped on 169.58.120.116.) Over SSH as
   `myfood-deploy`: `sudo myfoodctl set-secret PIN_PEPPER` and the `R2_*` values (stdin), then
   `sudo myfoodctl deploy <commit> --host myfood.169-58-120-116.sslip.io --staging` (a rehearsal name
   with its own certificate; production DNS untouched). It must end with *MY FOOD … is running*.
2. **Rehearsal with real data.** On the Mac: `backup-production.sh`, then
   `restore-and-reconcile.sh` (writes the backup's fingerprint). Copy the dump, `.sha256` and
   `.fingerprint.json` to the server and run `deploy.sh … --restore <dump> --pin-pepper-file <file>`.
   It must print **RECONCILED**. Sign in on a spare browser through the server address
   (hosts-file entry, no DNS change) as the owner and as a till PIN; open the kitchen screen.
3. **Photos.** `backup-photos.mjs` then `upload-photos.mjs` against the server's Storage:
   *330/330 verified by retrieval*. Photos change rarely; repeat in step 4 only if a product photo
   changed since.

### The window (≈10 minutes, outside service; business day ends 04:00 Accra)

4. **Freeze writes on Supabase** (needs explicit approval at the time):
   `alter role rp_api nologin; select pg_terminate_backend(pid) from pg_stat_activity where usename = 'rp_api';`
   The web POS then refuses changes ("try again"); nothing is half-written, every order is either in
   or not. (Undo: `alter role rp_api login;`.)
5. **Final backup → reconcile → restore** (the "final synchronisation": with an 8 MB database a full
   copy takes about a minute, so nothing written before the freeze can be missed and no change
   tracking is needed): `backup-production.sh`, `restore-and-reconcile.sh`, upload the three files to
   `/srv/myfood/incoming`, `sudo myfoodctl deploy <commit> … --restore <dump>`. Must print
   **VERIFIED** and **RECONCILED**.
6. **Auth delta, immediately before switching.** Paired tills refresh their session with Supabase
   about hourly; one that refreshes between step 5 and step 7 holds a token the server does not
   have and would ask to be paired again. Re-copy only `auth.sessions` and `auth.refresh_tokens`
   (seconds) right before step 7. A device that still drops to the pairing screen is re-paired in
   a minute (Devices & printing, *Enter code from device*).
7. **Switch.** `sudo myfoodctl deploy <commit> --host www.chefelisha.cc --host chefelisha.cc`
   (adds the real names to the server, data untouched). In Cloudflare: remove the two Worker custom
   domains, create `A www` and `A @` → 169.58.120.116 as **DNS only** (grey) so Caddy obtains its
   certificate on the first request (seconds), then switch them to **Proxied** with SSL **Full (strict)**. Devices keep their sign-in: the web app stores it
   under a fixed key (`rp.session`), not one derived from the Supabase address.
8. **Check**: `/health/ready` ready on both names; owner signs in; one till signs in with a PIN
   and opens an order; the kitchen screen receives it; MY FOOD Printing 1.1.2 prints (update the
   desktop apps' cloud address to the same name — it is already www.chefelisha.cc).

### After

9. Keep Supabase running and frozen (rp_api NOLOGIN) for at least two weeks. Do not cancel it.
10. Server backups: the platform's `backup.sh` (nightly + off-site R2) — check the first one restores.

## Downtime and staff impact

About **15 minutes** with no new orders or payments (steps 4–8), at a time the restaurant is closed.
Screens stay signed in (18/18 sessions carried over in the rehearsal); nobody re-enters a password
or PIN. A device that was off during the window may ask to be paired again (one minute each).

## Rollback

Until step 7 nothing changed for the restaurant: `alter role rp_api login;` on Supabase and carry on.
After step 7: point DNS back at the Cloudflare Worker (it still talks to Supabase), then re-enable
`rp_api`. Orders taken on the server in between would have to be re-entered — which is why step 8
is done within minutes and the window is outside service.
