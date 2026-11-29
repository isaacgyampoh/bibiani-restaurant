#!/usr/bin/env bash
# ===========================================================================
# Loads a MY FOOD production backup into the server database that deploy.sh
# built from the committed migrations: DATA ONLY, into
#   public, app            business data (every row, RLS-protected included)
#   auth                   logins: users, identities, sessions, refresh tokens
#                          (password hashes are bcrypt, checked natively by the
#                          same Auth version the platform runs, v2.197.0)
#   storage                photo bucket + object records (the files themselves
#                          go to R2, see MANIFEST.yml media)
# Not loaded: auth.schema_migrations / storage.migrations (each service keeps
# its own), supabase_migrations (the server keeps its own applied history).
#
#   restore-to-server.sh <dump> <database>
#
# Refuses a backup whose schema version differs from the newest committed
# migration: a data-changing migration would otherwise be skipped. (Release
# rule: migrations reach production first, then the backup is taken.)
#
# Uses a postgres:18 client container (backups are written by pg_dump 18; the
# server's own tools are 17 and cannot read them), connecting as the database
# superuser over 127.0.0.1 (the only place the database listens).
# Then reconciles against <dump>.fingerprint.json (made by
# restore-and-reconcile.sh from the same backup). Exit 1 on any difference.
# ===========================================================================
set -euo pipefail
umask 077
DUMP="$1"; DB="$2"
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/../.." && pwd)"
PGPW="$(sed -n 's/^POSTGRES_PASSWORD=//p' /srv/central/.env | tail -1)"
[ -n "$PGPW" ] || { echo "no POSTGRES_PASSWORD in /srv/central/.env" >&2; exit 1; }
[ -f "$DUMP.fingerprint.json" ] || { echo "missing $DUMP.fingerprint.json (run restore-and-reconcile.sh on the backup first)" >&2; exit 1; }
DIR="$(dirname "$(readlink -f "$DUMP")")"; F="$(basename "$DUMP")"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
pg18 () { docker run --rm -i --network host -e PGPASSWORD="$PGPW" -v "$DIR:/dump:ro" -v "$WORK:/work" postgres:18-alpine "$@"; }

# Schema version of the backup vs the code.
dump_version="$(pg18 sh -c "pg_restore -a -n supabase_migrations -t schema_migrations -f - /dump/$F" \
  | awk '/^COPY .*schema_migrations/{c=1;next} /^\\\./{c=0} c{print $1}' | sort | tail -1)"
code_version="$(ls "$REPO"/supabase/migrations/*.sql | xargs -n1 basename | cut -c1-14 | sort | tail -1)"
echo "  backup schema $dump_version, code schema $code_version"
[ "$dump_version" = "$code_version" ] || { echo "REFUSED: apply migrations up to $code_version to production, take a new backup, then restore" >&2; exit 1; }

# The tables to load: every TABLE DATA entry of the four schemas, minus each service's own history.
pg18 pg_restore -l "/dump/$F" \
  | grep -E 'TABLE DATA (public|app|auth|storage) ' \
  | grep -vE 'TABLE DATA (auth schema_migrations|storage migrations) ' > "$WORK/restore.list"
tables="$(awk '{print $(NF-2)"."$(NF-1)}' "$WORK/restore.list" | sort -u)"
echo "  $(echo "$tables" | wc -l) tables to load"

# Empty them (migrations seed reference rows that production also has), then load. As supabase_admin
# (the image's superuser; auth/storage tables belong to their services): the pg_dump 18 archive is
# turned into SQL by the postgres:18 client and applied with triggers suspended (replica role), the
# equivalent of pg_restore --disable-triggers.
sa () { docker exec -i central-postgres psql -v ON_ERROR_STOP=1 -q -U supabase_admin -d "$DB" "$@"; }

# Nothing may write while the data is loaded and checked: MY FOOD's API (if a previous deploy left it
# running) is stopped, and the one scheduled job that updates rows (offline devices) is paused.
# deploy.sh starts the API again in its next step; the job is resumed below.
docker stop myfood-api >/dev/null 2>&1 && echo "  MY FOOD API stopped for the restore" || true
cron_active () { docker exec -i central-postgres psql -q -U supabase_admin -d postgres -tAc \
  "select cron.alter_job(jobid, active := $1) from cron.job where jobname = 'myfood-sweep-offline-devices'" >/dev/null; }
cron_active false; trap 'cron_active true; rm -rf "$WORK"' EXIT

# Hosted Supabase runs newer Auth/Storage schemas than the server's services. Each table is loaded with
# the columns BOTH have; a backup column the server lacks is dropped only when it is empty in every
# row (copy-columns.py refuses otherwise), and the load is checked row by row afterwards.
sa -tA > "$WORK/target-columns.json" <<'SQL'
select json_object_agg(t, cols) from (
  select table_schema || '.' || table_name t, json_agg(column_name::text order by ordinal_position) cols
  from information_schema.columns
  where table_schema in ('public', 'app', 'auth', 'storage') and is_generated = 'NEVER'
  group by 1) x;
SQL
pg18 pg_restore --data-only --no-owner -L /work/restore.list -f - "/dump/$F" \
  | python3 "$HERE/copy-columns.py" "$WORK/target-columns.json" "$WORK/columns-report.txt" "$WORK/digest.json" > "$WORK/data.sql" \
  || { cat "$WORK/columns-report.txt"; echo "RESTORE REFUSED: the backup holds data the server's schema cannot store" >&2; exit 1; }
grep -v ': 0 of' "$WORK/columns-report.txt" | sed 's/^/  /' || true
echo "  $(grep -c ' holds a value' "$WORK/columns-report.txt" || true) backup column(s) not on the server, all empty in every row: dropped"

# Empty the tables that will be loaded (migrations seed reference rows that production also has), then
# load as supabase_admin (auth/storage tables belong to their services) with triggers suspended.
list="$(python3 -c 'import json,sys; print(",".join(chr(34)+t.replace(".", chr(34)+"."+chr(34))+chr(34) for t in json.load(open(sys.argv[1]))))' "$WORK/digest.json")"
sa -c "truncate $list cascade"
{ echo "set session_replication_role = replica;"; cat "$WORK/data.sql"; echo "set session_replication_role = origin;"; } \
  | sa > "$WORK/restore.log" 2>&1 \
  || { grep -E 'ERROR' "$WORK/restore.log" | sort | uniq -c | head -20; echo "RESTORE FAILED" >&2; exit 1; }
python3 "$HERE/copy-verify.py" "$WORK/digest.json" docker exec -i central-postgres psql -U supabase_admin -d "$DB" \
  || { echo "RESTORE NOT VERIFIED" >&2; exit 1; }
cp "$WORK/columns-report.txt" "$WORK/digest.json" "$DIR/" 2>/dev/null || true
sa -c "grant select on all tables in schema auth, storage to postgres"
# The self-hosted Auth cannot read a NULL in these text columns ("converting NULL to string is
# unsupported" -> HTTP 500 on sign-in); hosted Supabase writes ''. Production had none on 2026-11-29;
# any that appear are set to '' (the same meaning to Auth), and the number is reported.
fixed="$(sa -tA <<'SQL'
set session_replication_role = replica;  -- as the load: no trigger fires for this repair
with u as (
  update auth.users set
    confirmation_token = coalesce(confirmation_token, ''), recovery_token = coalesce(recovery_token, ''),
    email_change_token_new = coalesce(email_change_token_new, ''), email_change = coalesce(email_change, ''),
    phone_change = coalesce(phone_change, ''), phone_change_token = coalesce(phone_change_token, ''),
    email_change_token_current = coalesce(email_change_token_current, ''),
    reauthentication_token = coalesce(reauthentication_token, '')
  where confirmation_token is null or recovery_token is null or email_change_token_new is null
     or email_change is null or phone_change is null or phone_change_token is null
     or email_change_token_current is null or reauthentication_token is null
  returning 1)
select count(*) from u;
SQL
)"
echo "  logins with NULL token columns set to '': ${fixed:-0}"
# Sequences follow the data (identity columns: audit_logs, events, ...).
sa <<'SQL'
do $$ declare r record; begin
  for r in select s.relname seq, n.nspname sch, t.relname tbl, a.attname col
    from pg_class s join pg_depend d on d.objid = s.oid and d.deptype in ('a','i')
    join pg_class t on t.oid = d.refobjid join pg_attribute a on a.attrelid = t.oid and a.attnum = d.refobjsubid
    join pg_namespace n on n.oid = t.relnamespace where s.relkind = 'S' and n.nspname in ('public','app','auth','storage') loop
    execute format('select setval(%L, coalesce((select max(%I) from %I.%I), 0) + 1, false)', r.sch||'.'||r.seq, r.col, r.sch, r.tbl);
  end loop; end $$;
SQL

# Reconcile the server copy against the backup's fingerprint (only what was loaded).
echo "  reconciling against $(basename "$DUMP").fingerprint.json"
docker run --rm --network host -e PGPASSWORD="$PGPW" -v "$REPO:/src:ro" -v "$DIR:/dump:ro" -w /src node:24-slim \
  node migration-package/scripts/reconcile.mjs "postgres://postgres@127.0.0.1:5432/$DB" > /tmp/myfood-server.json
docker run --rm -v "$REPO:/src:ro" -v "$DIR:/dump:ro" -v /tmp:/tmpx -w /src -e RECONCILE_SCOPE=restored node:24-slim \
  node migration-package/scripts/reconcile.mjs --compare "/dump/$F.fingerprint.json" /tmpx/myfood-server.json
