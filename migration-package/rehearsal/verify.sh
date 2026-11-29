#!/usr/bin/env bash
# Rehearsal checks with the production copy (inside the disposable VM): real sessions and identities,
# then all product photos into the server's Storage and back through the restaurant's address.
set -euo pipefail
umask 077
W=/opt/rh; WEB=www.chefelisha.rehearsal.test
A=/srv/central/apps/myfood/.env
get () { sed -n "s/^$2=//p" "$1" | tail -1; }
PGPW="$(get /srv/central/.env POSTGRES_PASSWORD)"
cp /Users/isaacgyampoh/restaurant-migration/rehearsal/identities.mjs "$W/myfood/rehearsal-identities.mjs"
node_ () { docker run --rm --network host --add-host "$WEB:127.0.0.1" -v "$W:$W" -w "$W/myfood" "$@"; }

echo "### real sessions and identities (rehearsal copy)"
# supabase_admin over the container's local socket is not reachable from another container; use a
# temporary superuser-equivalent read path: the postgres role with the auth grants deploy.sh gives.
node_ -e DB="postgres://postgres:$PGPW@127.0.0.1:5432/myfood" -e WEB="http://$WEB" -e ANON="$(get $A ANON_KEY)" \
  node:24-slim node rehearsal-identities.mjs || echo "IDENTITIES: FAILED"
rm -f "$W/myfood/rehearsal-identities.mjs"

echo "### photos: production's public bucket -> server Storage -> back through http://$WEB"
rm -rf "$W/photos"; mkdir -p "$W/photos"
node_ node:24-slim node migration-package/scripts/backup-photos.mjs "postgres://postgres:$PGPW@127.0.0.1:5432/myfood" "$W/photos"
node_ -e STORAGE_URL="http://$WEB/storage/v1" -e SERVICE_KEY="$(get $A SERVICE_ROLE_KEY)" \
  node:24-slim node migration-package/scripts/upload-photos.mjs "$W/photos"
echo "### the menu shows them: a product's photo through the web address"
P="$(docker exec central-postgres psql -U supabase_admin -d myfood -Atc "select image_path from public.products where image_path is not null limit 1")"
curl -s -o /dev/null -w "  GET /storage/v1/object/public/product-images/<one product photo>: HTTP %{http_code}, %{size_download} bytes, %{content_type}\n" \
  --resolve "$WEB:80:127.0.0.1" "http://$WEB/storage/v1/object/public/product-images/$P"
echo "VERIFY DONE"
