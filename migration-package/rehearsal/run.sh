#!/usr/bin/env bash
# Production-data rehearsal of the Contabo deployment, inside a disposable local Linux VM
# (colima profile "rehearsal"). Never on GitHub: the production backup only ever exists on this Mac
# and in this VM, which is deleted afterwards.
#
#   colima ssh -p rehearsal -- sudo bash ~/restaurant-migration/rehearsal/run.sh <dump> <myfood-commit>
set -euo pipefail
umask 077
DUMP="$1"; COMMIT="$2"
M=/Users/isaacgyampoh
WEB=www.chefelisha.rehearsal.test
W=/opt/rh; mkdir -p "$W"; cd "$W"
log () { printf '\n\033[1m### %s\033[0m\n' "$*"; }

log "platform at the reviewed commit f3e8b61 (a copy; the repository is not touched)"
rm -rf "$W/platform"; mkdir -p "$W/platform"
git -c safe.directory='*' -C "$M/everytinroom-pos" archive f3e8b61203fc735e29f108cd112a587d12ea46e1 deploy | tar -x -C "$W/platform"
chmod +x platform/deploy/*.sh platform/deploy/scripts/*.sh
# The same two fresh-bootstrap workarounds as the staging workflow (platform defects, new servers only).
sed -i "s|awk '/image: caddy:/|awk '!/^[[:space:]]*#/ \&\& /image: caddy:/|" platform/deploy/bootstrap.sh
docker image inspect central/caddy-ratelimit:2.11.9 >/dev/null 2>&1 || docker build -q -t central/caddy-ratelimit:2.11.9 platform/deploy/compose/caddy

if [ ! -f /srv/central/.env ]; then
  log "1. platform bootstrap"
  apt-get update -qq >/dev/null
  platform/deploy/bootstrap.sh --acme-email rehearsal@example.invalid --yes --no-firewall 2>&1 | tail -15
fi
grep -q "$WEB" /etc/hosts || echo "127.0.0.1 $WEB" >> /etc/hosts

log "MY FOOD at $COMMIT"
rm -rf "$W/myfood"; git -c safe.directory='*' clone -q "$M/bibiani-restaurant" "$W/myfood"
git -C "$W/myfood" -c advice.detachedHead=false checkout -q "$COMMIT"
cp -a "$M/bibiani-restaurant/node_modules" "$W/myfood/" 2>/dev/null || true

log "R2 stand-in (SeaweedFS) on MY FOOD's own network"
docker network inspect app_myfood_edge >/dev/null 2>&1 || docker network create --label central.app=myfood app_myfood_edge >/dev/null
if ! docker inspect rh-s3 >/dev/null 2>&1; then
  docker run -d --name rh-s3 --network app_myfood_edge chrislusf/seaweedfs:4.52 server -s3 -dir=/data -ip.bind=0.0.0.0 -master.volumeSizeLimitMB=64 >/dev/null
  for _ in $(seq 1 40); do c=$(docker run --rm --network app_myfood_edge curlimages/curl:8.11.1 -s -o /dev/null -w '%{http_code}' http://rh-s3:8333/ || true); case "$c" in 200|403|404) break;; esac; sleep 3; done
  docker run --rm --network app_myfood_edge curlimages/curl:8.11.1 -s -X PUT http://rh-s3:8333/myfood-images >/dev/null
fi

log "2. deploy MY FOOD with the PRODUCTION backup and production's PIN secret"
grep -E '^PIN_PEPPER=' "$M/bibiani-restaurant/.env.production" | cut -d= -f2- | tr -d '\r\n' > "$W/pepper"
mkdir -p "$W/restore"; cp "$DUMP" "$DUMP.sha256" "$DUMP.fingerprint.json" "$W/restore/"
export MYFOOD_R2_BUCKET=myfood-images MYFOOD_R2_ENDPOINT=http://rh-s3:8333 MYFOOD_R2_ACCESS_KEY_ID=rh MYFOOD_R2_SECRET_ACCESS_KEY=rh-secret MYFOOD_R2_REGION=us-east-1
"$W/myfood/migration-package/deploy.sh" --web-host "$WEB" --plain-http --realtime --staging \
  --restore "$W/restore/$(basename "$DUMP")" --pin-pepper-file "$W/pepper" 2>&1 | tee "$W/deploy-1.log" | grep -vE "Downloading|Extracting|Pull|Waiting|Verifying|Already exists"
echo "PIN secret identical to production's: $( [ "$(sha256sum < "$W/pepper")" = "$(grep -E '^PIN_PEPPER=' /srv/central/apps/myfood/myfood.env | cut -d= -f2- | tr -d '\r\n' | sha256sum)" ] && echo yes || echo NO)"

log "3. deploy again: must change nothing"
"$W/myfood/migration-package/deploy.sh" --web-host "$WEB" --plain-http --realtime --staging 2>&1 | tee "$W/deploy-2.log" | grep -E "applied|unchanged|restarted|ready|FAILED" || true
log "   data after the second deploy, against the backup's fingerprint"
PGPW="$(sed -n 's/^POSTGRES_PASSWORD=//p' /srv/central/.env | tail -1)"
docker run --rm --network host -e PGPASSWORD="$PGPW" -v "$W/myfood:/src:ro" -w /src node:24-slim \
  node migration-package/scripts/reconcile.mjs "postgres://postgres@127.0.0.1:5432/myfood" > "$W/after-redeploy.json"
docker run --rm -v "$W/myfood:/src:ro" -v "$W/restore:/dump:ro" -v "$W:/w" -w /src -e RECONCILE_SCOPE=restored node:24-slim \
  node migration-package/scripts/reconcile.mjs --compare "/dump/$(basename "$DUMP").fingerprint.json" /w/after-redeploy.json
echo "REHEARSAL DEPLOY DONE"
