#!/usr/bin/env bash
# READ-ONLY export of the hosted project's sign-in sessions for auth-sync-apply.sh (switch-over only).
#   auth-sync-export.sh <out-dir>     (credentials from .env.production; read-only transaction)
set -euo pipefail
umask 077
OUT="$1"; mkdir -p "$OUT"
REF=lgoirbfyspuflqekrcgp
export PGPASSWORD="$(grep -E '^PROD_DB_PASSWORD=' .env.production | cut -d= -f2-)" PGHOST="$(grep -E '^PROD_POOLER_HOST=' .env.production | cut -d= -f2-)"
export PGPORT=5432 PGUSER="postgres.$REF" PGDATABASE=postgres PGSSLMODE=require PGOPTIONS='-c default_transaction_read_only=on'
q () { psql -XAtq -v ON_ERROR_STOP=1 -c "\\copy ($1) to '$OUT/$2' with (format csv)"; }
q "select id, user_id, created_at, updated_at, factor_id, aal, not_after, refreshed_at, user_agent, ip, tag, oauth_client_id, refresh_token_hmac_key, refresh_token_counter, scopes from auth.sessions" sessions.csv
q "select instance_id, token, user_id, revoked, created_at, updated_at, parent, session_id from auth.refresh_tokens" refresh_tokens.csv
q "select session_id, created_at, updated_at, authentication_method, id from auth.mfa_amr_claims" mfa_amr_claims.csv
wc -l "$OUT"/*.csv | sed 's#.*/##'
