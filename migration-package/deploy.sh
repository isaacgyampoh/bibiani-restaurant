#!/usr/bin/env bash
# ===========================================================================
# Deploys MY FOOD onto the central server (the shared platform from
# everytinroom-pos/deploy: one PostgreSQL, one database per business).
# Restaurant-specific on purpose; the platform knows nothing about MY FOOD.
#
#   sudo migration-package/deploy.sh \
#     --supabase-host supabase.chefelisha.cc \
#     --web-host www.chefelisha.cc --web-host chefelisha.cc \
#     [--restore /root/myfood-production-YYYY.dump --pin-pepper-file /root/pin-pepper] \
#     [--realtime] [--staging] [--plain-http]
#
# Prerequisite: the platform is bootstrapped (bootstrap.sh) and its deploy
# directory is at --platform (default /srv/central).
#
# What it does, each step safe to run again:
#   1 provision the Supabase-compatible services the app uses, measured from the
#     code (MANIFEST.yml): Auth (logins), Storage (photos, R2 underneath),
#     optionally Realtime; under --supabase-host, like a Supabase project URL
#   2 generate MY FOOD's own secrets ONCE (mode 600, never printed)
#   3 apply the committed migrations not yet applied (tracked like Supabase does)
#   4 the API login role and the scheduled job (pg_cron runs in `postgres`)
#   5 optional: restore a production backup (data only) and reconcile it
#   6 build the API and web images from this checkout, start them
#   7 route --web-host to them (Caddy, automatic HTTPS), check health
#
# It never changes DNS. Nothing reaches this server until a record points here.
# ===========================================================================
set -euo pipefail
umask 077
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
ROOT_DIR=/srv/central
NAME=myfood
SUPA_HOST=""; WEB_HOSTS=(); RESTORE=""; PEPPER_FILE=""; REALTIME=0; STAGING=0; PLAIN=0

while [ $# -gt 0 ]; do
  case "$1" in
    --supabase-host) SUPA_HOST="$2"; shift 2 ;;   # accepted for compatibility; unused (same-origin)
    --web-host) WEB_HOSTS+=("$2"); shift 2 ;;
    --restore) RESTORE="$2"; shift 2 ;;
    --pin-pepper-file) PEPPER_FILE="$2"; shift 2 ;;
    --realtime) REALTIME=1; shift ;;
    --staging) STAGING=1; shift ;;
    --plain-http) PLAIN=1; shift ;;
    --platform) ROOT_DIR="$2"; shift 2 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

say () { printf '\n\033[1m== %s\033[0m\n' "$*"; }
die () { printf '\033[31mFAILED: %s\033[0m\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"
[ "${#WEB_HOSTS[@]}" -gt 0 ] || die "at least one --web-host is required"
[ -x "$ROOT_DIR/provision-app.sh" ] || die "the platform is not installed at $ROOT_DIR (run bootstrap.sh first)"
docker inspect -f '{{.State.Health.Status}}' central-postgres 2>/dev/null | grep -q healthy || die "central-postgres is not healthy"
if [ -n "$RESTORE" ]; then
  [ -f "$RESTORE" ] && [ -f "$RESTORE.sha256" ] || die "backup or its .sha256 missing: $RESTORE"
  [ -f "$PEPPER_FILE" ] || die "--restore needs --pin-pepper-file: staff PINs are digested with production's PIN_PEPPER"
fi
psqlc () { docker exec -i central-postgres psql -v ON_ERROR_STOP=1 -U postgres "$@"; }
psqlq () { docker exec -i central-postgres psql -tAqX -U postgres "$@"; }
get () { sed -n "s/^$2=//p" "$1" | tail -1; }
put () { # KEY VALUE into the mode-600 file, never echoed
  local f="$1" k="$2" v="$3"; [ -e "$f" ] || ( umask 177; : > "$f" ); chmod 600 "$f"
  grep -v "^$k=" "$f" > "$f.tmp" || true; printf '%s=%s\n' "$k" "$v" >> "$f.tmp"; mv "$f.tmp" "$f"; chmod 600 "$f"
}

# ── 1. platform services ───────────────────────────────────────────────────
say "1. Provisioning Auth and Storage$([ $REALTIME = 1 ] && echo ' and Realtime') for $NAME at ${WEB_HOSTS[0]}"
# Provisioned under the restaurant's OWN address: Auth builds email links (recovery, invitations)
# and token issuers from it, and the browser reaches Auth/Storage/Realtime same-origin there.
# MY FOOD's own two networks (the platform's per-application model since 2026-11-24). A server whose
# platform copy predates provision-app.sh creating them would fail with "declared as external, but
# could not be found", so they are made here first, idempotently; the shared PostgreSQL joins with
# the aliases Auth and Realtime resolve it by (without them both crash-loop), Caddy joins plain.
DNS_NAME="$(printf '%s' "$NAME" | tr '_' '-')"
for net in "app_${DNS_NAME}_db" "app_${DNS_NAME}_edge"; do
  docker network inspect "$net" >/dev/null 2>&1 || docker network create --label "central.app=$NAME" "$net" >/dev/null
done
docker inspect -f '{{json .NetworkSettings.Networks}}' central-postgres | grep -q "\"app_${DNS_NAME}_db\"" \
  || docker network connect --alias postgres --alias db "app_${DNS_NAME}_db" central-postgres
docker inspect -f '{{json .NetworkSettings.Networks}}' central-caddy | grep -q "\"app_${DNS_NAME}_edge\"" \
  || docker network connect "app_${DNS_NAME}_edge" central-caddy
echo "  networks app_${DNS_NAME}_db, app_${DNS_NAME}_edge (MY FOOD only)"
# No --domain: with one, provision-app.sh writes its generic site for this address and restarts the
# shared Caddy on EVERY run; MY FOOD writes its own site in step 7 instead (one restart, only on change).
# The address itself is set in the app's .env below, before Auth is (re)started with it.
PROV=(--name "$NAME" --auth --storage --no-start)   # started below, once, with the final settings
[ "$REALTIME" = 1 ] && PROV+=(--realtime)
"$ROOT_DIR/provision-app.sh" "${PROV[@]}"
APP_ENV="$ROOT_DIR/apps/$NAME/.env"
APP_DB="$(get "$APP_ENV" APP_DB)"; APP_DNS="$(get "$APP_ENV" APP_DNS)"
[ -n "$APP_DB" ] || die "provisioning wrote no APP_DB"
# Photo storage backend (Cloudflare R2, or an S3 stand-in on a staging runner), from the environment
# when given: MYFOOD_R2_BUCKET / _ENDPOINT / _ACCESS_KEY_ID / _SECRET_ACCESS_KEY. Otherwise whatever
# the app's .env already holds (provision-app.sh writes SET-ME placeholders).
if [ -n "${MYFOOD_R2_BUCKET:-}" ]; then
  for k in BUCKET ENDPOINT ACCESS_KEY_ID SECRET_ACCESS_KEY; do
    v="MYFOOD_R2_$k"; [ -n "${!v:-}" ] || die "$v is not set"; put "$APP_ENV" "R2_$k" "${!v}"
  done
  put "$APP_ENV" R2_REGION "${MYFOOD_R2_REGION:-auto}"
  echo "  storage backend set from MYFOOD_R2_*"
elif grep -qE '^R2_BUCKET=(SET-ME|myfood-images-local)?$' "$APP_ENV" || ! grep -q '^R2_BUCKET=' "$APP_ENV"; then
  # No R2 yet: MY FOOD's OWN S3-compatible store on this server (SeaweedFS, as the platform's tests use),
  # on MY FOOD's private network only, its own volume, its own key. Replaced by R2 once configured
  # (MYFOOD_R2_*): the photos are then copied over with upload-photos.mjs.
  OBJ_KEY="$(get "$APP_ENV" MYFOOD_OBJECTS_SECRET)"; [ -n "$OBJ_KEY" ] || { OBJ_KEY="$(openssl rand -hex 24)"; put "$APP_ENV" MYFOOD_OBJECTS_SECRET "$OBJ_KEY"; }
  S3CONF="$ROOT_DIR/apps/$NAME/objects-s3.json"
  ( umask 077; printf '{"identities":[{"name":"myfood-storage","credentials":[{"accessKey":"myfood-storage","secretKey":"%s"}],"actions":["Admin","Read","Write","List","Tagging"]}]}\n' "$OBJ_KEY" > "$S3CONF" )
  chmod 644 "$S3CONF"   # read by the container's user; the directory itself is root-only (0750)
  docker volume inspect myfood_objects >/dev/null 2>&1 || docker volume create --label central.app=myfood myfood_objects >/dev/null
  if ! docker inspect myfood-objects >/dev/null 2>&1; then
    docker run -d --name myfood-objects --restart unless-stopped --network "app_${DNS_NAME}_edge" \
      --memory 512m --log-opt max-size=10m --log-opt max-file=3 \
      -v myfood_objects:/data -v "$S3CONF:/etc/seaweedfs/s3.json:ro" \
      chrislusf/seaweedfs:4.52 server -s3 -s3.config=/etc/seaweedfs/s3.json -dir=/data -ip.bind=0.0.0.0 \
      -master.volumeSizeLimitMB=256 >/dev/null
  fi
  # 256 MB was too little for a full photo upload (it restarted mid-cutover, 2026-11-29).
  docker update --memory 512m --memory-swap 512m myfood-objects >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do
    c="$(docker run --rm --network "app_${DNS_NAME}_edge" curlimages/curl:8.11.1 -s -o /dev/null -w '%{http_code}' http://myfood-objects:8333/ 2>/dev/null || true)"
    case "$c" in 200|403|404) break ;; esac; sleep 3
  done
  put "$APP_ENV" R2_BUCKET myfood-images-local; put "$APP_ENV" R2_ENDPOINT http://myfood-objects:8333
  put "$APP_ENV" R2_ACCESS_KEY_ID myfood-storage; put "$APP_ENV" R2_SECRET_ACCESS_KEY "$OBJ_KEY"; put "$APP_ENV" R2_REGION us-east-1
  # The bucket, created with the key (an S3 PUT bucket signed by aws-cli in a throwaway container).
  docker run --rm --network "app_${DNS_NAME}_edge" -e AWS_ACCESS_KEY_ID=myfood-storage -e AWS_SECRET_ACCESS_KEY="$OBJ_KEY" \
    -e AWS_DEFAULT_REGION=us-east-1 amazon/aws-cli:2.22.35 --endpoint-url http://myfood-objects:8333 s3 mb s3://myfood-images-local >/dev/null 2>&1 || true
  echo "  no R2 yet: photos in MY FOOD's own object store on this server (myfood-objects, volume myfood_objects)"
fi
# Auth: the app's own address is the site, and links may return to any page of it (recovery and
# invitation links land on /set-password). Without these the platform allows no redirect at all.
SCHEME=https; [ "$PLAIN" = 1 ] && SCHEME=http
put "$APP_ENV" APP_DOMAIN "${WEB_HOSTS[0]}"   # Auth's issuer and link host, Storage's public URLs
put "$APP_ENV" AUTH_SITE_URL "$SCHEME://${WEB_HOSTS[0]}"
put "$APP_ENV" AUTH_REDIRECT_URLS "$(printf "$SCHEME://%s/**," "${WEB_HOSTS[@]}" | sed 's/,$//')"
( cd "$ROOT_DIR/apps/$NAME" && ./compose.sh up -d >/dev/null )  # recreates only what changed
# What provision-app.sh does after starting (storage grants, Realtime tenant): idempotent.
[ -x "$ROOT_DIR/scripts/post-start.sh" ] && { "$ROOT_DIR/scripts/post-start.sh" --app "$NAME" >/dev/null 2>&1 || echo "  WARNING: post-start.sh did not complete"; }
grep -q '^R2_BUCKET=SET-ME' "$APP_ENV" && echo "  WARNING: R2 is not configured: photo uploads will fail until R2_* are set in $APP_ENV" || true
for svc in auth storage; do
  for _ in $(seq 1 40); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$APP_DNS-$svc" 2>/dev/null)" = healthy ] && break; sleep 3
  done
  [ "$(docker inspect -f '{{.State.Health.Status}}' "$APP_DNS-$svc" 2>/dev/null)" = healthy ] || die "$APP_DNS-$svc did not become healthy"
  echo "  $APP_DNS-$svc healthy"
done

# ── 2. MY FOOD's own secrets ───────────────────────────────────────────────
say "2. Secrets (generated once, mode 600, never printed)"
ENVF="$ROOT_DIR/apps/$NAME/myfood.env"
[ -n "$(get "$ENVF" RP_API_PASSWORD 2>/dev/null)" ] || put "$ENVF" RP_API_PASSWORD "$(openssl rand -hex 24)"
# The monitor token the GitHub monitor uses (set once with `myfoodctl set-secret MONITOR_TOKEN`).
if [ -s /var/lib/myfood/secrets/MONITOR_TOKEN ]; then put "$ENVF" MONITOR_TOKEN "$(cat /var/lib/myfood/secrets/MONITOR_TOKEN)"
elif [ -z "$(get "$ENVF" MONITOR_TOKEN 2>/dev/null)" ]; then put "$ENVF" MONITOR_TOKEN "$(openssl rand -hex 24)"; fi
if [ -n "$PEPPER_FILE" ]; then
  put "$ENVF" PIN_PEPPER "$(tr -d '\r\n' < "$PEPPER_FILE")"
elif [ -z "$(get "$ENVF" PIN_PEPPER 2>/dev/null)" ]; then
  put "$ENVF" PIN_PEPPER "$(openssl rand -hex 32)"
fi
RELEASE="$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || date -u +%Y%m%d%H%M)"
# Infrastructure-only deploys must not restart the restaurant's app: when nothing the images are built
# from differs from the RUNNING release (and the web address is the same), its images are reused and the
# app containers stay as they are.
REUSE=0; RUNNING="$(docker inspect -f '{{.Config.Image}}' myfood-api 2>/dev/null | cut -d: -f2 || true)"
if [ -n "$RUNNING" ] && [ "$RUNNING" != "$RELEASE" ] \
   && docker image inspect "myfood-api:$RUNNING" "myfood-web:$RUNNING" >/dev/null 2>&1 \
   && git -C "$REPO" cat-file -e "$RUNNING^{commit}" 2>/dev/null \
   && git -C "$REPO" diff --quiet "$RUNNING" HEAD -- apps packages package.json pnpm-lock.yaml pnpm-workspace.yaml \
        supabase/migrations docs/manual migration-package/docker migration-package/compose/myfood.compose.yml \
   && [ "$(get "$ENVF" MYFOOD_WEB_HOST)" = "${WEB_HOSTS[0]}" ]; then
  REUSE=1; RELEASE="$RUNNING"
fi
put "$ENVF" MYFOOD_SUPABASE_URL "$SCHEME://${WEB_HOSTS[0]}"   # same origin: Auth/Storage/Realtime under the web address
put "$ENVF" MYFOOD_APP_URL "$SCHEME://${WEB_HOSTS[0]}"
# Sessions issued by the hosted Supabase project stay valid until screens reload (its PUBLIC signing
# keys, committed in compose/supabase-transition-jwks.json). Remove the file to end the transition.
TJ="$REPO/migration-package/compose/supabase-transition-jwks.json"
if [ -f "$TJ" ]; then
  put "$ENVF" MYFOOD_TRANSITION_SUPABASE_URL "https://lgoirbfyspuflqekrcgp.supabase.co"
  put "$ENVF" MYFOOD_TRANSITION_JWKS "$(tr -d '\n' < "$TJ")"
else
  put "$ENVF" MYFOOD_TRANSITION_SUPABASE_URL ""; put "$ENVF" MYFOOD_TRANSITION_JWKS ""
fi
put "$ENVF" MYFOOD_WEB_HOST "${WEB_HOSTS[0]}"
put "$ENVF" MYFOOD_RELEASE "$RELEASE"
put "$ENVF" MYFOOD_APP_ENV "$([ $STAGING = 1 ] && echo staging || echo production)"
echo "  $ENVF ready (keys: $(cut -d= -f1 "$ENVF" | tr '\n' ' '))"

# ── 3. migrations ──────────────────────────────────────────────────────────
say "3. Database migrations (committed history only)"
# On the platform the Auth service owns auth.users and `postgres` is not a superuser (supabase_admin
# is). MY FOOD's tables reference logins (staff.user_id, devices.auth_user_id), as on Supabase, where
# postgres holds these rights by default.
sa () { docker exec -i central-postgres psql -v ON_ERROR_STOP=1 -q -U supabase_admin "$@"; }
sa -d "$APP_DB" -c "grant usage on schema auth, storage to postgres; grant references, select on auth.users to postgres;"
# Same extension layout as Supabase (and production): extensions live in `extensions`, not `public`.
# The migrations lock `public` down function by function and cannot touch an extension's functions.
sa -d "$APP_DB" <<'SQL'
create schema if not exists extensions;
do $$ declare e text; begin
  for e in select x.extname from pg_extension x join pg_namespace n on n.oid = x.extnamespace
            where n.nspname = 'public' and x.extname <> 'plpgsql' and x.extrelocatable loop
    execute format('alter extension %I set schema extensions', e);
    raise notice 'moved extension % to schema extensions', e;
  end loop; end $$;
SQL
psqlc -d "$APP_DB" -q <<'SQL'
create schema if not exists supabase_migrations;
create table if not exists supabase_migrations.schema_migrations (version text primary key, statements text[], name text);
SQL
applied=0; skipped=0
for m in "$REPO"/supabase/migrations/*.sql; do
  v="$(basename "$m" | cut -d_ -f1)"
  if [ "$(psqlq -d "$APP_DB" -c "select 1 from supabase_migrations.schema_migrations where version='$v'")" = 1 ]; then
    skipped=$((skipped + 1)); continue
  fi
  { echo "begin;"; cat "$m"; echo; echo "insert into supabase_migrations.schema_migrations (version, name) values ('$v', '$(basename "$m" .sql | cut -d_ -f2-)');"; echo "commit;"; } \
    | psqlc -d "$APP_DB" -q > /tmp/myfood-migration.log 2>&1 || { tail -20 /tmp/myfood-migration.log; die "migration $(basename "$m")"; }
  applied=$((applied + 1))
done
echo "  applied $applied, already present $skipped"
# Realtime: screens join their branch's private channel. Migration 20260925000900 creates this policy
# only if Realtime's table already existed when it ran; make sure it exists now.
sa -d "$APP_DB" <<'SQL'
do $$ begin
  if to_regclass('realtime.messages') is not null
     and not exists (select 1 from pg_policies where schemaname = 'realtime' and tablename = 'messages' and policyname = 'branch_topic_read') then
    create policy branch_topic_read on realtime.messages for select to authenticated
      using (realtime.messages.extension = 'broadcast' and app.can_join_branch_topic(realtime.topic()));
    raise notice 'created realtime policy branch_topic_read';
  end if;
end $$;
grant usage on schema app to authenticated;
grant execute on function app.can_join_branch_topic(text) to authenticated;
SQL
# Realtime checks a private channel by switching to the viewer's role (as Supabase's Realtime does);
# the platform's Realtime login is not a member of those roles ("permission denied to set role
# authenticated", staging runner 2026-11-12).
RT_USER="$(get "$APP_ENV" APP_REALTIME_USER || true)"
if [ -n "$RT_USER" ]; then
  sa -d "$APP_DB" -c "grant anon, authenticated to \"$RT_USER\""
  echo "  $RT_USER may act as anon/authenticated for channel checks"
fi

# ── 4. API login and scheduled job ─────────────────────────────────────────
say "4. API login role and scheduled job"
psqlc -d "$APP_DB" -q -v pw="$(get "$ENVF" RP_API_PASSWORD)" <<SQL
alter role rp_api login password :'pw';
grant connect on database "$APP_DB" to rp_api;
-- Supabase leaves USAGE on schema public to PUBLIC; the platform revokes it, so the API login could not
-- name public types before switching role ('type "device_kind" does not exist', staging 2026-11-12).
grant usage on schema public to rp_api;
SQL
psqlc -d postgres -q <<SQL
select cron.unschedule(jobid) from cron.job where jobname = 'myfood-sweep-offline-devices';
select cron.schedule_in_database('myfood-sweep-offline-devices', '* * * * *', 'select app.sweep_offline_devices()', '$APP_DB');
SQL
echo "  rp_api can log in to $APP_DB only; cron job registered"

# ── 5. production data ─────────────────────────────────────────────────────
if [ -n "$RESTORE" ]; then
  say "5. Restoring production data from $(basename "$RESTORE")"
  [ "$(sha256sum "$RESTORE" | awk '{print $1}')" = "$(cat "$RESTORE.sha256")" ] || die "backup checksum mismatch"
  # The reconciliation runs in a Node container; install the repository's modules once.
  [ -d "$REPO/node_modules/postgres" ] || docker run --rm -v "$REPO:/src" -w /src node:24-slim \
    sh -c "corepack enable >/dev/null && pnpm install --frozen-lockfile >/dev/null"
  "$HERE/scripts/restore-to-server.sh" "$RESTORE" "$APP_DB"
else
  say "5. No --restore: empty database (create the restaurant with scripts/platform/create-restaurant.ts)"
fi

# ── 6. images and containers ───────────────────────────────────────────────
if [ "$REUSE" = 1 ]; then
  say "6. MY FOOD app unchanged since the running release $RELEASE: images reused, app not restarted"
else
say "6. Building MY FOOD $RELEASE and starting it"
ANON="$(get "$APP_ENV" ANON_KEY)"
docker build -q -f "$REPO/migration-package/docker/api.Dockerfile" -t "myfood-api:$RELEASE" "$REPO" >/dev/null
WS_ORIGIN="$([ $PLAIN = 1 ] && echo ws || echo wss)://${WEB_HOSTS[0]}"
docker build -q -f "$REPO/migration-package/docker/web.Dockerfile" -t "myfood-web:$RELEASE" \
  --build-arg SUPABASE_URL="$SCHEME://${WEB_HOSTS[0]}" --build-arg SUPABASE_ANON_KEY="$ANON" \
  --build-arg SUPABASE_WS_ORIGIN="$WS_ORIGIN" "$REPO" >/dev/null
fi
# The API reaches the Supabase-compatible host through the platform's Caddy on the private network.
CADDY_IP="$(docker inspect -f "{{with index .NetworkSettings.Networks \"app_${APP_DNS}_edge\"}}{{.IPAddress}}{{end}}" central-caddy)"
[ -n "$CADDY_IP" ] || die "central-caddy has no address on app_${APP_DNS}_edge (MY FOOD's own network)"
put "$ENVF" MYFOOD_HOST_IP "$CADDY_IP"
docker compose -p myfood_app --env-file "$APP_ENV" --env-file "$ENVF" \
  -f "$REPO/migration-package/compose/myfood.compose.yml" up -d --remove-orphans

# ── 6a. product photos into the server's Storage (with a restore) ───────────
# From /srv/myfood/incoming/photos (a photo backup: manifest.json + product-images/) when present,
# otherwise straight from production's public bucket (read-only GETs, object list from the restored
# database). Every file is verified by retrieval (SHA-256). Same paths, so products keep their photos.
if [ -n "$RESTORE" ]; then
  PH="$(mktemp -d)"
  if [ -f /srv/myfood/incoming/photos/manifest.json ] && [ ! -L /srv/myfood/incoming/photos ]; then
    cp -a /srv/myfood/incoming/photos/. "$PH/"; echo "  photos from the uploaded photo backup"
  else
    PGPW="$(get "$ROOT_DIR/.env" POSTGRES_PASSWORD)"
    docker run --rm --network host --add-host "${WEB_HOSTS[0]}:127.0.0.1" -e PHOTOS_SOURCE="${MYFOOD_PHOTOS_SOURCE:-}" \
      -v "$REPO:/src:ro" -v "$PH:/photos" -w /src node:24-slim \
      node migration-package/scripts/backup-photos.mjs "postgres://postgres:$PGPW@127.0.0.1:5432/$APP_DB" /photos \
      || die "could not copy the photos from production's bucket (upload a photo backup to /srv/myfood/incoming/photos)"
  fi
  docker run --rm --network "app_${DNS_NAME}_edge" -v "$REPO:/src:ro" -v "$PH:/photos:ro" -w /src \
    -e STORAGE_URL="http://$APP_DNS-storage:5000" -e SERVICE_KEY="$(get "$APP_ENV" SERVICE_ROLE_KEY)" node:24-slim \
    node migration-package/scripts/upload-photos.mjs /photos || die "photos not verified in the server's Storage"
  rm -rf "$PH"
fi

# ── 6f. alerts: MY FOOD's own ntfy (authenticated) at alerts.chefelisha.cc ───────────────────────
# ntfy.sh topics are readable by anyone who knows the name; this one denies everything by default:
# the owner reads with their own login (password set with `myfoodctl set-secret NTFY_OWNER_PASSWORD`),
# the monitor publishes with a write-only login generated here. Only when the owner password exists.
NTFY_OWNER_PW="$(cat /var/lib/myfood/secrets/NTFY_OWNER_PASSWORD 2>/dev/null || true)"
if [ -n "$NTFY_OWNER_PW" ] && [ "$PLAIN" != 1 ]; then
  NDIR="$ROOT_DIR/apps/$NAME/ntfy"; install -d -m 0750 "$NDIR"
  cat > "$NDIR/server.yml" <<'NTFYCONF'
base-url: "https://alerts.chefelisha.cc"
behind-proxy: true
auth-file: "/var/lib/ntfy/user.db"
auth-default-access: "deny-all"
cache-file: "/var/lib/ntfy/cache.db"
cache-duration: "72h"
enable-signup: false
enable-login: true
NTFYCONF
  docker volume inspect myfood_ntfy >/dev/null 2>&1 || docker volume create --label central.app=myfood myfood_ntfy >/dev/null
  if ! docker inspect myfood-ntfy >/dev/null 2>&1; then
    docker run -d --name myfood-ntfy --restart unless-stopped --network "app_${DNS_NAME}_edge" --memory 64m \
      --log-opt max-size=10m --log-opt max-file=3 -v myfood_ntfy:/var/lib/ntfy -v "$NDIR/server.yml:/etc/ntfy/server.yml:ro" \
      binwiederhier/ntfy:v2.11.0 serve >/dev/null
    sleep 3
  fi
  PUB_PW="$(get "$ENVF" MYFOOD_NTFY_PUBLISH_PASSWORD)"; [ -n "$PUB_PW" ] || { PUB_PW="$(openssl rand -hex 24)"; put "$ENVF" MYFOOD_NTFY_PUBLISH_PASSWORD "$PUB_PW"; }
  nt () { docker exec -i "$@"; }
  nt -e NTFY_PASSWORD="$NTFY_OWNER_PW" myfood-ntfy ntfy user add owner >/dev/null 2>&1 \
    || nt -e NTFY_PASSWORD="$NTFY_OWNER_PW" myfood-ntfy ntfy user change-pass owner >/dev/null 2>&1 || true
  nt -e NTFY_PASSWORD="$PUB_PW" myfood-ntfy ntfy user add monitor >/dev/null 2>&1 \
    || nt -e NTFY_PASSWORD="$PUB_PW" myfood-ntfy ntfy user change-pass monitor >/dev/null 2>&1 || true
  nt myfood-ntfy ntfy access owner myfood-alerts read-only >/dev/null
  nt myfood-ntfy ntfy access monitor myfood-alerts write-only >/dev/null
  install -m 0600 /dev/null /var/lib/myfood/secrets/NTFY_PUBLISH; printf 'monitor:%s' "$PUB_PW" > /var/lib/myfood/secrets/NTFY_PUBLISH
  echo "  alerts: https://alerts.chefelisha.cc/myfood-alerts (deny-all; owner reads, monitor writes)"
  ALERTS_HOST=alerts.chefelisha.cc
else
  ALERTS_HOST=""
fi

# ── 6d. MY FOOD monitor (every 5 minutes, on the server: works with every Mac switched off) ──
# Checks production readiness through the restaurant's own address, MY FOOD's containers, the photo
# store, backup freshness and disk. A CHANGE of state (problem / recovered) is pushed to the ntfy topic
# in /var/lib/myfood/secrets/NTFY_TOPIC (no data in the message, only what failed).
if [ -d /srv/myfood ]; then
  cat > /usr/local/sbin/myfood-monitor <<'MONITOR'
#!/usr/bin/env bash
set -uo pipefail
D=/srv/myfood/monitor; mkdir -p "$D"; chgrp myfood-deploy "$D"; chmod 750 "$D"
host="$(sed -n 's/^APP_DOMAIN=//p' /srv/central/apps/myfood/.env | tail -1)"
age_min () { local f="$1"; [ -f "$f" ] || { echo 99999; return; }; echo $(( ($(date +%s) - $(stat -c %Y "$f")) / 60 )); }
p=()
r="$(curl -s --max-time 20 --resolve "$host:443:127.0.0.1" "https://$host/health/ready" || true)"
echo "$r" | grep -q '"status":"ready"' || p+=("not ready")
for c in myfood-api myfood-auth myfood-storage myfood.realtime; do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null)" = healthy ] || p+=("$c unhealthy")
done
[ "$(docker inspect -f '{{.State.Running}}' myfood-objects 2>/dev/null)" = true ] || p+=("photo store down")
rs="$(docker inspect -f '{{.RestartCount}}' myfood-objects 2>/dev/null || echo 0)"; last="$(cat "$D/objects-restarts" 2>/dev/null || echo "$rs")"
[ "$rs" -gt "$last" ] && p+=("photo store restarted"); echo "$rs" > "$D/objects-restarts"
[ "$(age_min "$(ls -1t /srv/myfood/backups/snapshots/*.dump 2>/dev/null | head -1)")" -le 15 ] || p+=("5-minute snapshot stale")
grep -q ' offsite OK ' /srv/myfood/backups/offsite-status 2>/dev/null && [ "$(age_min /srv/myfood/backups/offsite-status)" -le 240 ] || p+=("off-site backup stale or failed")
used="$(df --output=pcent / | tail -1 | tr -dc 0-9)"; [ "$used" -lt 85 ] || p+=("disk ${used}% full")
# HTTPS certificate: at least 14 days left (Caddy renews at 30).
end="$(echo | timeout 15 openssl s_client -connect 127.0.0.1:443 -servername "$host" 2>/dev/null | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
if [ -z "$end" ]; then p+=("certificate unreadable"); else [ $(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 )) -ge 14 ] || p+=("certificate expires $end"); fi
docker exec central-postgres pg_isready -q -U supabase_admin -d myfood || p+=("database not accepting connections")
q () { docker exec -i central-postgres psql -XAtq -U supabase_admin -d "$1" -c "$2" 2>/dev/null; }
[ "$(q postgres "select count(*) from cron.job_run_details d join cron.job j using (jobid) where j.database = 'myfood' and d.status = 'failed' and d.start_time > now() - interval '30 minutes'")" = 0 ] || p+=("scheduled job failing")
# Printing (counts only): failures in the last hour, and a paired print agent silent for 10 minutes while jobs wait.
pf="$(q myfood "select count(*) from print_jobs where status in ('failed','dead') and coalesce(last_attempt_at, created_at) > now() - interval '1 hour'")"
[ "${pf:-0}" -lt 3 ] || p+=("${pf} print jobs failing")
pw="$(q myfood "select count(*) from print_jobs j join printers pr on pr.device_id = j.printer_id join devices a on a.id = pr.agent_device_id where j.status = 'pending' and j.created_at > now() - interval '6 hours' and a.is_active and (a.last_heartbeat_at is null or a.last_heartbeat_at < now() - interval '10 minutes')")"
[ "${pw:-0}" = 0 ] || p+=("print agent offline with ${pw} tickets waiting")
now="$(date -u +%FT%TZ)"
if [ ${#p[@]} -eq 0 ]; then state=OK; msg="MY FOOD OK"; else state=PROBLEM; msg="MY FOOD: $(IFS='; '; echo "${p[*]}")"; fi
echo "$now $msg" > "$D/status"; echo "$now $msg" >> "$D/log"; tail -n 2000 "$D/log" > "$D/log.tmp" && mv "$D/log.tmp" "$D/log"
chgrp myfood-deploy "$D/status" "$D/log"; chmod 640 "$D/status" "$D/log"
# Alert when the SET of problems changes (a new problem while another persists must still alert);
# counts inside a message (e.g. tickets waiting) do not count as a change.
sig="$(printf '%s' "$msg" | sed 's/[0-9]\+//g')"
prev="$(cat "$D/state" 2>/dev/null || echo 'MY FOOD OK')"; echo "$sig" > "$D/state"
if [ "$sig" != "$prev" ]; then
  title="$([ $state = OK ] && echo 'MY FOOD recovered' || echo 'MY FOOD problem')"; prio="$([ $state = OK ] && echo default || echo high)"
  if [ -s /var/lib/myfood/secrets/NTFY_PUBLISH ]; then   # authenticated, on this server
    curl -s --max-time 15 -u "$(cat /var/lib/myfood/secrets/NTFY_PUBLISH)" -H "Title: $title" -H "Priority: $prio" -d "$msg" \
      --resolve alerts.chefelisha.cc:443:127.0.0.1 https://alerts.chefelisha.cc/myfood-alerts >/dev/null || true
  elif [ -s /var/lib/myfood/secrets/NTFY_TOPIC ]; then
    curl -s --max-time 15 -H "Title: $title" -H "Priority: $prio" -d "$msg" "https://ntfy.sh/$(cat /var/lib/myfood/secrets/NTFY_TOPIC)" >/dev/null || true
  fi
fi
MONITOR
  chmod 0755 /usr/local/sbin/myfood-monitor
  printf '# MY FOOD monitor (migration-package/deploy.sh)\n*/5 * * * * root /usr/local/sbin/myfood-monitor >/dev/null 2>&1\n' > /etc/cron.d/myfood-monitor
  chmod 0644 /etc/cron.d/myfood-monitor
  echo "  MY FOOD monitor every 5 minutes (alerts on change to ntfy when NTFY_TOPIC is set)"
fi

# ── 6e. session sync from the hosted project, during the switch-over only ───────────────────────────
# Screens and desktop apps not yet reloaded/updated keep refreshing their session with hosted Supabase;
# every 5 minutes those sessions are brought here (read-only there, add/update only here), so a device
# that reloads or updates later is still signed in. Runs only while /var/lib/myfood/secrets/
# SUPABASE_SYNC_DSN exists and stops by itself after 2026-12-02, deleting it (hosted Supabase ends 2026-12-01).
if [ -d /srv/myfood ]; then
  cat > /usr/local/sbin/myfood-auth-sync <<'SYNC'
#!/usr/bin/env bash
set -uo pipefail; umask 077
F=/var/lib/myfood/secrets/SUPABASE_SYNC_DSN; [ -s "$F" ] || exit 0
[ "$(date -u +%Y%m%d)" -le 20261202 ] || { rm -f "$F"; echo "$(date -Is) transition over: sync stopped, connection string deleted"; exit 0; }
exec 7>/run/myfood-auth-sync.lock; flock -n 7 || exit 0
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
q () { docker run --rm -i -e PGOPTIONS='-c default_transaction_read_only=on' postgres:17-alpine psql "$(cat "$F")" -XAtq -v ON_ERROR_STOP=1 -c "copy ($1) to stdout with (format csv)" > "$T/$2"; }
q "select id, user_id, created_at, updated_at, factor_id, aal, not_after, refreshed_at, user_agent, ip, tag, oauth_client_id, refresh_token_hmac_key, refresh_token_counter, scopes from auth.sessions" sessions.csv \
 && q "select instance_id, token, user_id, revoked, created_at, updated_at, parent, session_id from auth.refresh_tokens" refresh_tokens.csv \
 && q "select session_id, created_at, updated_at, authentication_method, id from auth.mfa_amr_claims" mfa_amr_claims.csv \
 || { echo "$(date -Is) export from hosted Supabase failed (gone?)"; exit 1; }
SRC=/var/lib/myfood/src; echo "$(date -Is) $("$SRC/migration-package/scripts/auth-sync-apply.sh" "$T" | paste -sd ';' -)"
SYNC
  chmod 0700 /usr/local/sbin/myfood-auth-sync
  printf '# MY FOOD session sync during the switch-over (migration-package/deploy.sh)\n*/5 * * * * root /usr/local/sbin/myfood-auth-sync >> /var/log/myfood-auth-sync.log 2>&1\n' > /etc/cron.d/myfood-auth-sync
  chmod 0644 /etc/cron.d/myfood-auth-sync
fi

# ── 6c. myfoodctl from this commit ───────────────────────────────────────
# The wrapper myfood-deploy may run as root is part of the reviewed code: installed from the deployed
# commit, root-owned, only when it changed.
if [ -x /usr/local/sbin/myfoodctl ] && ! cmp -s "$REPO/migration-package/access/myfoodctl" /usr/local/sbin/myfoodctl; then
  bash -n "$REPO/migration-package/access/myfoodctl" || die "myfoodctl in this commit does not parse"
  install -m 0755 -o root -g root "$REPO/migration-package/access/myfoodctl" /usr/local/sbin/myfoodctl.new
  mv -f /usr/local/sbin/myfoodctl.new /usr/local/sbin/myfoodctl
  echo "  myfoodctl updated from this commit"
fi

# ── 6b. MY FOOD's backups ───────────────────────────────────────────────
# One script, one lock (/run/myfood-backup.lock), four schedules. Nothing changes the shared PostgreSQL.
#   snapshot  every 5 min  database (-Fc), 2 h kept          -> at most 5 minutes lost while the server lives
#   hourly    every hour   database (-Fc), 48 kept
#   offsite   every 3 h    database (plain SQL, gzip) age-encrypted to the platform's backup key (the
#                          owner holds its private half) and uploaded with the platform's own uploader
#                          -> at most 3 hours lost if the whole server is lost
#   nightly   02:05 UTC    database + photos locally (14 days), and an age-encrypted bundle of the photos,
#                          MY FOOD's recovery configuration and restore instructions into the platform's
#                          off-site folder, which its 02:15 job uploads
# The off-site uploader takes only <name>-YYYYMMDD-HHMMSS.sql.gz.age: the files bundle is named
# myfood_files-<stamp>.sql.gz.age although it is a .tar.gz (RESTORE.txt inside says so).
if [ -d /srv/myfood/backups ]; then
  rm -f /usr/local/sbin/myfood-nightly /usr/local/sbin/myfood-hourly
  cat > /usr/local/sbin/myfood-backup <<'BACKUP'
#!/usr/bin/env bash
# MY FOOD backups (installed by migration-package/deploy.sh):  myfood-backup snapshot|hourly|offsite|nightly
set -uo pipefail; umask 027
MODE="${1:-}"; B=/srv/myfood/backups; OFF=/srv/central/backups/offsite; CONF=/srv/central/backup-offsite.env
S="$(date -u +%Y%m%dT%H%M%SZ)"; P="$(date -u +%Y%m%d-%H%M%S)"
exec 8>/run/myfood-backup.lock; flock -w 300 8 || { echo "$S $MODE: another MY FOOD backup is running; skipped"; exit 0; }
status () { echo "$S $1" > "$2/status"; chgrp myfood-deploy "$2/status"; chmod 640 "$2/status"; }
dump () {  # dump <dir> <keep> : verified custom-format dump
  local d="$1" keep="$2" f; mkdir -p "$d"; chgrp myfood-deploy "$d"; chmod 750 "$d"; f="$d/myfood-$S.dump"
  docker exec central-postgres pg_dump -U supabase_admin -d myfood -Fc > "$f" && [ -s "$f" ] \
    && docker run --rm -i postgres:17-alpine pg_restore -l < "$f" > /dev/null 2>&1 \
    && sha256sum "$f" | awk '{print $1}' > "$f.sha256" || { rm -f "$f"; status "FAILED" "$d"; return 1; }
  chgrp myfood-deploy "$f" "$f.sha256"; chmod 640 "$f" "$f.sha256"
  ls -1t "$d"/myfood-*.dump | tail -n +$((keep + 1)) | while read -r o; do rm -f "$o" "$o.sha256"; done
  status "OK $(du -h "$f" | cut -f1)" "$d"
}
recipient () { [ -f "$CONF" ] && sed -n 's/^AGE_RECIPIENT=//p' "$CONF" | tr -d '"' | tail -1; }
case "$MODE" in
  snapshot) dump "$B/snapshots" 24 ;;
  hourly)   dump "$B/hourly" 48 ;;
  offsite)
    R="$(recipient)"; [ -n "$R" ] && command -v age >/dev/null || { status "FAILED no platform backup key" "$B"; exit 1; }
    mkdir -p "$OFF"; f="$OFF/myfood-$P.sql.gz"
    docker exec central-postgres pg_dump -U supabase_admin -d myfood | gzip -9 > "$f.tmp" && [ -s "$f.tmp" ] \
      && age -r "$R" -o "$f.age.tmp" "$f.tmp" && mv "$f.age.tmp" "$f.age" && rm -f "$f.tmp" || { rm -f "$f.tmp" "$f.age.tmp"; echo "$S offsite FAILED"; exit 1; }
    chmod 600 "$f.age"
    # Upload with the platform's uploader, under the platform's lock (never alongside its nightly).
    ( exec 9>/run/central-backup.lock; flock -w 600 9 && cd /srv/central && set -a && . "$CONF" && set +a \
        && python3 /srv/central/scripts/backup-offsite.py --dir "$OFF" --encrypted-only --keep-days "${OFFSITE_KEEP_DAYS:-90}" ) \
      > "$B/offsite-last.log" 2>&1 && echo "$S offsite OK $(basename "$f.age")" > "$B/offsite-status" || echo "$S offsite UPLOAD FAILED" > "$B/offsite-status"
    chgrp myfood-deploy "$B/offsite-status" "$B/offsite-last.log"; chmod 640 "$B/offsite-status" "$B/offsite-last.log"
    find "$OFF" -maxdepth 1 -name 'myfood-*.sql.gz.age' -mtime +2 -delete ;;
  nightly)
    ok=1; dump "$B" 14 || ok=0
    if docker volume inspect myfood_objects >/dev/null 2>&1; then
      docker run --rm -v myfood_objects:/data:ro alpine:3.20 tar -czf - -C /data . > "$B/objects-$S.tgz" && [ -s "$B/objects-$S.tgz" ] || ok=0
      sha256sum "$B/objects-$S.tgz" | awk '{print $1}' > "$B/objects-$S.tgz.sha256"; chgrp myfood-deploy "$B"/objects-"$S".*; chmod 640 "$B"/objects-"$S".*
    fi
    find "$B" -maxdepth 1 -type f -name 'objects-*.tgz*' -mtime +14 -delete
    R="$(recipient)"
    if [ -n "$R" ] && command -v age >/dev/null; then
      T="$(mktemp -d)"; mkdir -p "$T/myfood-files/config"
      cp "$B/objects-$S.tgz" "$T/myfood-files/photos-objects.tgz" 2>/dev/null || ok=0
      cp /srv/central/apps/myfood/.env "$T/myfood-files/config/app.env"; cp /srv/central/apps/myfood/myfood.env "$T/myfood-files/config/myfood.env"
      cp /var/lib/myfood/secrets/* "$T/myfood-files/config/" 2>/dev/null || true
      cat > "$T/myfood-files/RESTORE.txt" <<'TXT'
MY FOOD files bundle (age-encrypted to the platform backup key; despite its .sql.gz.age name this is a
.tar.gz). Decrypt: age -d -i <your age identity> myfood_files-*.sql.gz.age | tar -xz
  photos-objects.tgz   MY FOOD's object store (the menu photos), the volume myfood_objects as a tar
  config/              app.env (Auth/Storage keys, JWT secret), myfood.env (PIN_PEPPER, API login),
                       PIN_PEPPER and R2/BACKUP keys if set. Staff PINs only work with this PIN_PEPPER.
The database is in myfood-<stamp>.sql.gz.age (plain SQL): age -d ... | gunzip | psql into a database
built with github.com/isaacgyampoh/bibiani-restaurant migration-package/deploy.sh. CUTOVER.md has the rest.
TXT
      f="$OFF/myfood_files-$P.sql.gz"
      tar -C "$T" -czf "$f.tmp" myfood-files && age -r "$R" -o "$f.age.tmp" "$f.tmp" && mv "$f.age.tmp" "$f.age" && chmod 600 "$f.age" || ok=0
      rm -rf "$T" "$f.tmp"
      find "$OFF" -maxdepth 1 -name 'myfood_files-*.sql.gz.age' -mtime +2 -delete
    fi
    status "$([ $ok = 1 ] && echo OK || echo FAILED) $(du -sh "$B" | cut -f1)" "$B"; [ $ok = 1 ] ;;
  *) echo "usage: myfood-backup snapshot|hourly|offsite|nightly"; exit 2 ;;
esac
BACKUP
  chmod 0755 /usr/local/sbin/myfood-backup
  cat > /etc/cron.d/myfood-backup <<'CRON'
# MY FOOD backups (migration-package/deploy.sh)
*/5 * * * * root /usr/local/sbin/myfood-backup snapshot >> /var/log/myfood-backup.log 2>&1
7 * * * * root /usr/local/sbin/myfood-backup hourly >> /var/log/myfood-backup.log 2>&1
35 */3 * * * root /usr/local/sbin/myfood-backup offsite >> /var/log/myfood-backup.log 2>&1
5 2 * * * root /usr/local/sbin/myfood-backup nightly >> /var/log/myfood-backup.log 2>&1
CRON
  chmod 0644 /etc/cron.d/myfood-backup
  echo "  MY FOOD backups: every 5 min / hourly / off-site every 3 h / nightly 02:05 UTC (photos + config off-site)"
fi

# Keep only this release's MY FOOD images (each deploy builds new ones; the shared disk is not ours).
cur_rel="$RELEASE"
for img in $(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E '^myfood-(api|web):' | grep -v ":$cur_rel$"); do
  docker rmi "$img" >/dev/null 2>&1 || true
done

# ── 7. routing and health ──────────────────────────────────────────────────
say "7. Routing ${WEB_HOSTS[*]} and health"
# Replaces the platform's generated site for this host (same file), adding MY FOOD's own routes.
rm -f "$ROOT_DIR/compose/caddy-sites/myfood-web.caddy"
SITE="$ROOT_DIR/compose/caddy-sites/$APP_DNS.caddy"
hosts="$(printf '%s, ' "${WEB_HOSTS[@]}" | sed 's/, $//')"
[ "$PLAIN" = 1 ] && hosts="$(printf 'http://%s, ' "${WEB_HOSTS[@]}" | sed 's/, $//')"
# The shared Caddy serves EVERY application on this server and is NEVER restarted from here. It runs
# with `admin off` (no reload API), but reloads its config file gracefully on SIGUSR1 (no dropped
# connections; checked 2026-11-29). So: only if MY FOOD's site changed, validate, signal, and confirm
# Caddy's own "successfully reloaded" line; otherwise put the previous site back and signal again.
NEW="$(mktemp)"
sed "s|__WEB_HOSTS__|$hosts|; s|__APP_DNS__|$APP_DNS|g" "$REPO/migration-package/compose/myfood-web.caddy.tmpl" > "$NEW"
if [ -n "${ALERTS_HOST:-}" ]; then
  printf '\n# MY FOOD alerts (ntfy, authenticated; deploy.sh 6f)\n%s {\n\treverse_proxy myfood-ntfy:80\n}\n' "$ALERTS_HOST" >> "$NEW"
fi
if ! docker exec central-caddy caddy list-modules 2>/dev/null | grep -qx 'http.handlers.rate_limit'; then
  sed -i '/# BEGIN rate_limit/,/# END rate_limit/d' "$NEW"
  echo "  this server's Caddy has no rate-limit module: site served without per-address limits"
fi
caddy_reload () {  # SIGUSR1, then wait for Caddy to report the reload (10 s)
  local since; since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  docker kill -s USR1 central-caddy >/dev/null || return 1
  for _ in $(seq 1 20); do
    docker logs --since "$since" central-caddy 2>&1 | grep -q 'successfully reloaded config from file' && return 0
    docker logs --since "$since" central-caddy 2>&1 | grep -qiE '"level":"error".*(reload|config)' && return 1
    sleep 0.5
  done; return 1
}
if [ -f "$SITE" ] && cmp -s "$NEW" "$SITE"; then
  rm -f "$NEW"; echo "  MY FOOD site unchanged: Caddy left alone"
else
  PREV=""; [ -f "$SITE" ] && { PREV="$(mktemp)"; cp -p "$SITE" "$PREV"; }
  put_back () { if [ -n "$PREV" ]; then cp -p "$PREV" "$SITE"; else rm -f "$SITE"; fi; }
  install -m 0644 "$NEW" "$SITE"; rm -f "$NEW"
  if ! VOUT="$(docker exec central-caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1)"; then
    put_back; echo "$VOUT" | grep -v '"level":"info"' | tail -8
    die "the new MY FOOD site is not valid Caddy configuration; the previous one was put back, Caddy untouched"
  fi
  if ! caddy_reload; then
    put_back; caddy_reload || true
    die "Caddy did not confirm the reload; the previous MY FOOD site was put back (no restart, other sites unaffected)"
  fi
  [ -n "$PREV" ] && rm -f "$PREV"
  echo "  Caddy reloaded gracefully with the validated MY FOOD site (SIGUSR1, no restart)"
fi
for _ in $(seq 1 40); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' myfood-api 2>/dev/null)" = healthy ] && break; sleep 3
done
[ "$(docker inspect -f '{{.State.Health.Status}}' myfood-api 2>/dev/null)" = healthy ] || { docker logs myfood-api --tail=30; die "myfood-api not healthy"; }
# A new name's certificate arrives within seconds: retry, with ONE overall deadline of 120 s (each
# request's timeout is capped by the time left). The certificate is always verified (never -k).
deadline=$((SECONDS + 120)); ready=""
while :; do
  left=$((deadline - SECONDS)); [ "$left" -gt 0 ] || break
  t=$(( left < 15 ? left : 15 ))
  if [ "$PLAIN" = 1 ]; then ready="$(curl -s --max-time "$t" --resolve "${WEB_HOSTS[0]}:80:127.0.0.1" "http://${WEB_HOSTS[0]}/health/ready" || true)"
  else ready="$(curl -s --max-time "$t" --resolve "${WEB_HOSTS[0]}:443:127.0.0.1" "https://${WEB_HOSTS[0]}/health/ready" || true)"; fi
  echo "$ready" | grep -q '"status":"ready"' && break
  [ $((deadline - SECONDS)) -gt 5 ] || break; sleep 5
done
echo "  $ready"
echo "$ready" | grep -q '"status":"ready"' || die "MY FOOD is not ready"
# Rehearsals with production data: every login with a live session refreshes through this server's
# Auth and MY FOOD must name the right staff member / device and branches. Never on the final cutover.
# (The staging runner proves the same with its own before/after session test and sets
# MYFOOD_SKIP_IDENTITY_CHECK=1, since refreshing here would rotate the token that test reuses.)
if [ "${MYFOOD_SKIP_IDENTITY_CHECK:-}" = 1 ] && [ "${GITHUB_ACTIONS:-}" != true ]; then
  die "MYFOOD_SKIP_IDENTITY_CHECK is only allowed on the disposable CI runner"
fi
if [ -n "$RESTORE" ] && [ "$STAGING" = 1 ] && [ "${MYFOOD_SKIP_IDENTITY_CHECK:-}" = 1 ]; then
  echo "  login check skipped on the CI runner: its before/after session test covers it"
fi
if [ -n "$RESTORE" ] && [ "$STAGING" = 1 ] && [ "${MYFOOD_SKIP_IDENTITY_CHECK:-}" != 1 ]; then
  PGPW="$(get "$ROOT_DIR/.env" POSTGRES_PASSWORD)"
  docker run --rm --network host --add-host "${WEB_HOSTS[0]}:127.0.0.1" -v "$REPO:/src:ro" -w /src \
    -e DB="postgres://postgres:$PGPW@127.0.0.1:5432/$APP_DB" -e WEB="$SCHEME://${WEB_HOSTS[0]}" -e ANON="$(get "$APP_ENV" ANON_KEY)" \
    node:24-slim node migration-package/scripts/identity-check.mjs || die "carried-over logins did not all work"
fi
say "MY FOOD $RELEASE is running. DNS was not changed."
