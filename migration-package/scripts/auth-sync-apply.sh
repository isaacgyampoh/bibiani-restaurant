#!/usr/bin/env bash
# ===========================================================================
# Brings sign-in sessions from the hosted Supabase project into the server, during the switch-over:
# screens opened before the switch keep refreshing their session with the hosted project until they
# reload; when they do, the server must know their CURRENT refresh token, or they would have to be
# paired / signed in again.
#
#   auth-sync-apply.sh <dir>     (run by `myfoodctl auth-sync`; dir from auth-sync-export.sh)
#
# ONLY ADDS AND UPDATES, never deletes: sessions by id, refresh tokens by their unique token value (the
# numeric ids differ between the two systems), sign-in methods by id. Rows for logins the server does
# not have are skipped. Prints what changed.
# ===========================================================================
set -euo pipefail
D="$1"
for f in sessions.csv refresh_tokens.csv mfa_amr_claims.csv; do [ -f "$D/$f" ] && [ ! -L "$D/$f" ] || { echo "missing $D/$f" >&2; exit 1; }; done
sa () { docker exec -i central-postgres psql -v ON_ERROR_STOP=1 -q -U supabase_admin -d myfood "$@"; }
{
cat <<'SQL'
begin;
create temp table s_in (like auth.sessions including defaults) on commit drop;
create temp table r_in (instance_id uuid, token varchar(255), user_id varchar(255), revoked boolean, created_at timestamptz,
  updated_at timestamptz, parent varchar(255), session_id uuid) on commit drop;
create temp table m_in (like auth.mfa_amr_claims) on commit drop;
SQL
echo "copy s_in (id, user_id, created_at, updated_at, factor_id, aal, not_after, refreshed_at, user_agent, ip, tag, oauth_client_id, refresh_token_hmac_key, refresh_token_counter, scopes) from stdin with (format csv);"
cat "$D/sessions.csv"; echo '\.'
echo "copy r_in (instance_id, token, user_id, revoked, created_at, updated_at, parent, session_id) from stdin with (format csv);"
cat "$D/refresh_tokens.csv"; echo '\.'
echo "copy m_in (session_id, created_at, updated_at, authentication_method, id) from stdin with (format csv);"
cat "$D/mfa_amr_claims.csv"; echo '\.'
cat <<'SQL'
with x as (
  insert into auth.sessions select s.* from s_in s where exists (select 1 from auth.users u where u.id = s.user_id)
  on conflict (id) do update set updated_at = greatest(auth.sessions.updated_at, excluded.updated_at),
    refreshed_at = greatest(auth.sessions.refreshed_at, excluded.refreshed_at), not_after = excluded.not_after
  returning (xmax = 0) inserted)
select 'sessions: ' || count(*) filter (where inserted) || ' new, ' || count(*) filter (where not inserted) || ' updated' from x;
with x as (
  insert into auth.refresh_tokens (instance_id, token, user_id, revoked, created_at, updated_at, parent, session_id)
  select r.instance_id, r.token, r.user_id, r.revoked, r.created_at, r.updated_at, r.parent, r.session_id from r_in r
  where exists (select 1 from auth.sessions s where s.id = r.session_id)
  on conflict (token) do update set revoked = auth.refresh_tokens.revoked or excluded.revoked,
    updated_at = greatest(auth.refresh_tokens.updated_at, excluded.updated_at)
  returning (xmax = 0) inserted)
select 'refresh tokens: ' || count(*) filter (where inserted) || ' new, ' || count(*) filter (where not inserted) || ' updated' from x;
with x as (
  insert into auth.mfa_amr_claims select m.* from m_in m where exists (select 1 from auth.sessions s where s.id = m.session_id)
  on conflict do nothing returning 1)
select 'sign-in methods: ' || count(*) || ' new' from x;
commit;
SQL
} | sa -tA
