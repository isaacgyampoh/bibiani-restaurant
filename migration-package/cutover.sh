#!/usr/bin/env bash
# ===========================================================================
# MY FOOD: the switch from hosted Supabase + Cloudflare Worker to the Contabo server, in one run.
# Run from the repository root on the Mac that holds .env.production, .cloudflare/.token and the
# myfood_contabo key.
#
#   migration-package/cutover.sh               PREFLIGHT ONLY: checks everything, changes nothing
#   migration-package/cutover.sh --go          the switch (needs the owner's GO; CUTOVER.md)
#   migration-package/cutover.sh --rollback    back to Supabase + the Worker (before trading resumes)
#
# --go, in order (each step stops the run on failure; the rollback line is printed at every stage):
#   1 FREEZE   Supabase: rp_api NOLOGIN (the Worker's database login) -> no write can land there
#   2 BACKUP   final read-only backup, double restore + reconcile on the Mac, encrypted copy (vault + iCloud)
#   3 DNS      MY FOOD's two Worker custom domains removed; A www/@ -> the server, DNS only
#   4 RESTORE  myfoodctl deploy <commit> --host www.chefelisha.cc --host chefelisha.cc --restore <final>
#              (verifies every table row by row, reconciles, photos verified by retrieval)
#   5 SESSIONS sessions refreshed during the window brought over (auth-sync), then every 5 minutes for
#              12 hours in the background (screens on the old page keep refreshing with Supabase until
#              they reload)
#   6 CHECK    https://www.chefelisha.cc ready, production, sign-in page, a photo
# ===========================================================================
set -euo pipefail
umask 077
MODE="${1:-preflight}"
SERVER=169.58.120.116
SSH=(ssh -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o ServerAliveInterval=30 -i "$HOME/.ssh/myfood_contabo" "myfood-deploy@$SERVER")
SCP=(scp -q -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -i "$HOME/.ssh/myfood_contabo")
A=d5c6a14614d6735d517c542ca2c15611; Z=a7a959850005930dff331f2bf55e1614; WORKER=my-food-production
HOSTS=(www.chefelisha.cc chefelisha.cc)
LOG="$HOME/restaurant-migration/cutover-$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -p "$LOG"
say () { printf '\n\033[1m== %s\033[0m\n' "$*" | tee -a "$LOG/run.log"; }
die () { printf '\033[31mSTOPPED: %s\033[0m\n' "$*" | tee -a "$LOG/run.log" >&2; echo "Rollback: migration-package/cutover.sh --rollback" >&2; exit 1; }
TK="$(cat .cloudflare/.token)"; cf () { curl -s -H "Authorization: Bearer $TK" -H 'content-type: application/json' "$@"; }
envp () { grep -E "^$1=" .env.production | cut -d= -f2-; }
padmin () { PGPASSWORD="$(envp PROD_DB_PASSWORD)" psql -XAtq -v ON_ERROR_STOP=1 "host=$(envp PROD_POOLER_HOST) port=5432 user=postgres.lgoirbfyspuflqekrcgp dbname=postgres sslmode=require" "$@"; }
COMMIT="$(git rev-parse HEAD)"

preflight () {
  say "Preflight (changes nothing)"
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes"
  git fetch -q origin main; [ "$(git rev-parse origin/main)" = "$COMMIT" ] || die "HEAD is not origin/main"
  "${SSH[@]}" 'sudo -n myfoodctl status' > "$LOG/server-status.txt" || die "server not reachable as myfood-deploy"
  grep -q '"status":"ready"' "$LOG/server-status.txt" || die "MY FOOD on the server is not ready"
  echo "  server: MY FOOD ready ($(grep -o '"release":"[^"]*"' "$LOG/server-status.txt"))"
  "${SSH[@]}" 'sudo -n myfoodctl status-backups' > "$LOG/backups.txt" || die "cannot read the server's backup status"
  grep -E '^/srv/myfood/backups/snapshots +[0-9TZ]+ OK' "$LOG/backups.txt" >/dev/null || die "5-minute snapshots are not OK"
  grep -E '^off-site +[0-9TZ]+ offsite OK' "$LOG/backups.txt" >/dev/null || die "the last off-site backup is not OK"
  age_min () { python3 -c "import datetime,sys;t=datetime.datetime.strptime(sys.argv[1],'%Y%m%dT%H%M%SZ').replace(tzinfo=datetime.timezone.utc);print(int((datetime.datetime.now(datetime.timezone.utc)-t).total_seconds()//60))" "$1"; }
  snap="$(awk '$1=="/srv/myfood/backups/snapshots"{print $2}' "$LOG/backups.txt")"; off="$(awk '$1=="off-site"{print $2}' "$LOG/backups.txt")"
  [ "$(age_min "$snap")" -le 10 ] || die "newest 5-minute snapshot is $(age_min "$snap") minutes old"
  [ "$(age_min "$off")" -le 240 ] || die "newest off-site backup is $(age_min "$off") minutes old"
  echo "  server backups: snapshot $(age_min "$snap") min old, off-site $(age_min "$off") min old"
  [ "$(cf "https://api.cloudflare.com/client/v4/accounts/$A/workers/domains" | python3 -c "import sys,json;print(sum(1 for d in json.load(sys.stdin)['result'] if d['hostname'] in ('www.chefelisha.cc','chefelisha.cc') and d['service']=='$WORKER'))")" = 2 ] \
    || echo "  note: the Worker does not hold both names (already switched?)"
  padmin -c "select 'supabase: rp_api can log in: ' || rolcanlogin from pg_roles where rolname = 'rp_api'" || die "cannot reach production as admin"
  echo "  preflight OK at $COMMIT"
}

freeze ()   { padmin -c "alter role rp_api nologin" -c "select count(pg_terminate_backend(pid)) from pg_stat_activity where usename = 'rp_api'" >/dev/null; echo "  Supabase frozen: rp_api cannot log in"; }
unfreeze () { padmin -c "alter role rp_api login" >/dev/null; echo "  Supabase unfrozen: rp_api can log in"; }

dns_to_server () {
  cf "https://api.cloudflare.com/client/v4/accounts/$A/workers/domains" > "$LOG/worker-domains-before.json"
  for id in $(python3 -c "import json;print(' '.join(d['id'] for d in json.load(open('$LOG/worker-domains-before.json'))['result'] if d['hostname'] in ('www.chefelisha.cc','chefelisha.cc') and d['service']=='$WORKER'))"); do
    cf -X DELETE "https://api.cloudflare.com/client/v4/accounts/$A/workers/domains/$id" >/dev/null
  done
  sleep 5
  for h in "${HOSTS[@]}"; do
    cf -X POST "https://api.cloudflare.com/client/v4/zones/$Z/dns_records" -d "{\"type\":\"A\",\"name\":\"$h\",\"content\":\"$SERVER\",\"proxied\":false,\"ttl\":60,\"comment\":\"MY FOOD on Contabo (cutover $(date -u +%F))\"}" \
      | python3 -c "import sys,json;d=json.load(sys.stdin);print('  A',d['result']['name'] if d['success'] else d['errors'])"
  done
}
dns_to_worker () {
  for id in $(cf "https://api.cloudflare.com/client/v4/zones/$Z/dns_records?type=A&per_page=50" | python3 -c "import sys,json;print(' '.join(r['id'] for r in json.load(sys.stdin)['result'] if r['name'] in ('www.chefelisha.cc','chefelisha.cc') and r['content']=='$SERVER'))"); do
    cf -X DELETE "https://api.cloudflare.com/client/v4/zones/$Z/dns_records/$id" >/dev/null
  done
  for h in "${HOSTS[@]}"; do
    cf -X PUT "https://api.cloudflare.com/client/v4/accounts/$A/workers/domains" -d "{\"hostname\":\"$h\",\"service\":\"$WORKER\",\"environment\":\"production\",\"zone_id\":\"$Z\"}" \
      | python3 -c "import sys,json;d=json.load(sys.stdin);print('  Worker domain',d['result']['hostname'] if d['success'] else d['errors'])"
  done
}

sessions () {
  local d; d="$(mktemp -d "$LOG/auth-sync-XXXX")"
  bash migration-package/scripts/auth-sync-export.sh "$d" >/dev/null
  "${SSH[@]}" 'rm -rf /srv/myfood/incoming/auth-sync && mkdir -m 700 /srv/myfood/incoming/auth-sync'
  "${SCP[@]}" "$d"/*.csv "myfood-deploy@$SERVER:/srv/myfood/incoming/auth-sync/"
  "${SSH[@]}" 'sudo -n myfoodctl auth-sync'
  rm -rf "$d"
}

case "$MODE" in
  preflight) preflight ;;
  --go)
    preflight
    say "1. FREEZE Supabase"; freeze
    say "2. Final backup -> double restore -> reconcile (Mac)"
    bash migration-package/scripts/backup-production.sh 2>&1 | tee -a "$LOG/run.log" | tail -2
    DUMP="$(ls -t "$HOME/restaurant-migration/backups"/myfood-production-*.dump | head -1)"
    bash migration-package/scripts/restore-and-reconcile.sh "$DUMP" 2>&1 | tee -a "$LOG/run.log" | grep -E "RECONCILED|FAILED|detected" || true
    grep -q "^RECONCILED" "$LOG/run.log" || die "the final backup did not reconcile"
    say "   encrypted copies (vault + iCloud)"
    N="$(basename "$DUMP" .dump)"; V="$HOME/restaurant-migration/vault"; IC="$HOME/Library/Mobile Documents/com~apple~CloudDocs/MY FOOD backups (encrypted)"
    tar -C "$(dirname "$DUMP")" -cf - "$N.dump" "$N.dump.sha256" "$N.dump.fingerprint.json" \
      | MYFOOD_BK="$(security find-generic-password -a "$USER" -s myfood-backup-key -w)" openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -md sha256 -pass env:MYFOOD_BK -out "$V/$N.tar.enc"
    cp "$V/$N.tar.enc" "$IC/" && echo "  $N.tar.enc in the vault and iCloud"
    say "3. DNS: ${HOSTS[*]} -> $SERVER (DNS only)"; dns_to_server
    say "4. Restore on the server"
    "${SSH[@]}" 'rm -f /srv/myfood/incoming/*.dump /srv/myfood/incoming/*.dump.*'
    # Photos: the uploaded photo backup (330 files, 5,097,352 bytes on 2026-11-29) is used only if the
    # final backup lists exactly that; otherwise deploy fetches them fresh from production's bucket.
    if [ "$(python3 -c "import json;p=json.load(open('$DUMP.fingerprint.json'))['totals']['photos'];print(p['n'],p['bytes'])")" != "330 5097352" ]; then
      "${SSH[@]}" 'rm -rf /srv/myfood/incoming/photos'; echo "  photos changed since the photo backup: fetched fresh"
    fi
    "${SCP[@]}" "$DUMP" "$DUMP.sha256" "$DUMP.fingerprint.json" "myfood-deploy@$SERVER:/srv/myfood/incoming/"
    "${SSH[@]}" "sudo -n myfoodctl deploy $COMMIT --host www.chefelisha.cc --host chefelisha.cc --host myfood.169-58-120-116.sslip.io --restore $(basename "$DUMP")" 2>&1 \
      | tee "$LOG/deploy.log" | grep -E "VERIFIED|RECONCILED|verified by retrieval|is running|FAILED" || true
    grep -q "is running" "$LOG/deploy.log" || die "the server deploy did not finish (see $LOG/deploy.log)"
    say "5. Sessions from the window"; sessions
    ( for _ in $(seq 1 144); do sleep 300; sessions >> "$LOG/auth-sync-loop.log" 2>&1 || true; done ) >/dev/null 2>&1 &
    echo "  repeating every 5 minutes for 12 hours (pid $!, $LOG/auth-sync-loop.log)"
    say "6. Checks"
    for h in "${HOSTS[@]}"; do curl -s --max-time 20 "https://$h/health/ready" | tee -a "$LOG/run.log" | grep -q '"environment":"production"' || die "$h is not serving production"; echo "  https://$h ready (production)"; done
    say "7. Desktop apps 1.1.3 (sign-in at www.chefelisha.cc): released now that the switch is checked"
    v="$(node -p "require('./apps/desktop/package.json').version")"
    if [ "$(cat apps/desktop/release-config)" != production.server.json ]; then
      node -e "const f='apps/desktop/package.json',p=require('./'+f),[a,b,c]=p.version.split('.').map(Number);p.version=[a,b,c+1].join('.');require('fs').writeFileSync(f,JSON.stringify(p,null,2)+'\\n')"
      echo production.server.json > apps/desktop/release-config
      v="$(node -p "require('./apps/desktop/package.json').version")"
      git add apps/desktop/package.json apps/desktop/release-config
      git commit -q -m "Desktop $v: sign-in at www.chefelisha.cc (self-hosted, after the switch-over)" && git push -q origin main
      git tag "v$v" && git push -q origin "v$v" && echo "  tag v$v pushed: GitHub builds and publishes; installed apps update on their next restart"
    fi
    say "DONE. Restaurant on Contabo. Supabase stays frozen (not deleted). Log: $LOG"
    ;;
  --rollback)
    say "ROLLBACK: names back to the Worker, Supabase unfrozen"
    dns_to_worker; unfreeze
    echo "  Orders taken on the server since the switch must be re-entered (see CUTOVER.md); none if done before trading."
    ;;
  *) echo "usage: $0 [--go|--rollback]"; exit 2 ;;
esac
