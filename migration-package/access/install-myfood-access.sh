#!/usr/bin/env bash
# ===========================================================================
# MY FOOD (Chefelisha Restaurant): deployment access on the shared Contabo
# server, the same pattern as Bedtime's and Esther's accounts.
#
# Run ONCE as root ON THE SERVER, from Contabo's web console (VNC):
#
#     curl -fsSL https://myfood-access.nanagyams99.workers.dev|bash
#
# The Worker serves exactly this file (reviewable in git, with its SHA-256 in
# the response headers). It adds, and only adds:
#   * the system account  myfood-deploy  (no password, NO docker group)
#   * that account's own  ~/.ssh/authorized_keys  with ONE key (below)
#   * the root-owned wrapper  /usr/local/sbin/myfoodctl  -- the only thing the
#     account may run as root; a fixed verb list, MY FOOD's things only
#   * one sudoers drop-in naming only that wrapper, validated with visudo -c
#   * root-only state in /var/lib/myfood, upload and backup folders in /srv/myfood
#
# It does NOT, under any circumstance: open /root/.ssh/authorized_keys for
# writing, touch sshd, the firewall, packages, any other user, container,
# volume, network, database or Caddy site. It does not start MY FOOD either;
# that is `myfoodctl deploy`, run later over SSH as myfood-deploy.
#
# Revoke MY FOOD's access completely, and nothing else:
#   userdel -r myfood-deploy && rm -rf /etc/sudoers.d/60-myfood-deploy /usr/local/sbin/myfoodctl
#
# Idempotent: a second run changes nothing and says so.
# ===========================================================================
set -uo pipefail

PUBKEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHSSg3SLPZc8Hxw92ONROrC+8DayLJM1xADQvQoBqzb5 myfood-contabo-deploy'
USER_N=myfood-deploy
HOME_D=/srv/myfood
STATE=/var/lib/myfood
WRAP=/usr/local/sbin/myfoodctl
SUDOF=/etc/sudoers.d/60-myfood-deploy

ok   () { printf '  [ok]   %s\n' "$*"; }
no   () { printf '  [FAIL] %s\n' "$*" >&2; }
note () { printf '  -      %s\n' "$*"; }
head_() { printf '\n== %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { no "run this as root (you are $(id -un))"; exit 1; }
[ -d /srv/central ] || { no "/srv/central is missing: this is not the shared platform server"; exit 1; }

head_ "MY FOOD deployment access"
note "account : $USER_N    home: $HOME_D    wrapper: $WRAP"
note "key     : $(printf '%s' "$PUBKEY" | awk '{print $1, substr($2,1,24)"...", $3}')"

head_ "Account"
if id -u "$USER_N" >/dev/null 2>&1; then ok "$USER_N already exists -- left alone"
else useradd --system --create-home --home-dir "$HOME_D" --shell /bin/bash "$USER_N" || { no "could not create $USER_N"; exit 3; }; ok "created $USER_N"; fi
passwd -l "$USER_N" >/dev/null 2>&1 && ok "password login disabled (key only)"
install -d -m 0750 -o "$USER_N" -g "$USER_N" "$HOME_D"
install -d -m 0700 -o "$USER_N" -g "$USER_N" "$HOME_D/incoming"   # uploads: backups to restore
install -d -m 0750 -o root -g "$USER_N" "$HOME_D/backups"          # dumps, readable for checking
install -d -m 0700 -o root -g root "$STATE" "$STATE/secrets"       # code checkout, secrets: root only
ok "$HOME_D/{incoming,backups} and $STATE (root only)"

head_ "Authorized key (the account's own file)"
AK="$HOME_D/.ssh/authorized_keys"
install -d -m 0700 -o "$USER_N" -g "$USER_N" "$HOME_D/.ssh"; touch "$AK"
if grep -qxF "$PUBKEY" "$AK"; then ok "already authorized"; else printf '%s\n' "$PUBKEY" >> "$AK"; ok "key added"; fi
chown "$USER_N:$USER_N" "$AK"; chmod 600 "$AK"
[ -f /root/.ssh/authorized_keys ] && note "root's authorized_keys: $(grep -c . /root/.ssh/authorized_keys) key(s), not opened for writing"

head_ "Wrapper"
cat > "$WRAP" <<'WRAPPER'
#!/usr/bin/env bash
# myfoodctl -- the ONLY command myfood-deploy may run as root (installed by install-myfood-access.sh).
# Acts on MY FOOD alone: its compose project (myfood_app), its platform services (app_myfood),
# its database (myfood), its folders. Code is deployed only from commits on the main branch of the
# public repository github.com/isaacgyampoh/bibiani-restaurant, so this key cannot run arbitrary code.
set -euo pipefail
umask 077
REPO_URL=https://github.com/isaacgyampoh/bibiani-restaurant.git
STATE=/var/lib/myfood; SRC=$STATE/src; SEC=$STATE/secrets; HOME_D=/srv/myfood
ALLOWED_HOSTS=" myfood.169-58-120-116.sslip.io www.chefelisha.cc chefelisha.cc "
SECRET_NAMES=" PIN_PEPPER R2_BUCKET R2_ENDPOINT R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_REGION "
die () { echo "myfoodctl: $*" >&2; exit 2; }
git_ () { if command -v git >/dev/null; then git "$@"; else docker run --rm -v "$STATE:$STATE" -w "$PWD" alpine/git:v2.47.2 "$@"; fi; }
ours () { docker ps -a --format '{{.Names}}' | grep -E '^(myfood-|myfood\.)' || true; }

case "${1:-}" in
  status)
    docker ps -a --filter name=myfood --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}'
    curl -s --max-time 10 --resolve "myfood.169-58-120-116.sslip.io:443:127.0.0.1" https://myfood.169-58-120-116.sslip.io/health/ready 2>/dev/null || true; echo
    ;;
  audit)   # read-only server overview: capacity, names and sizes only, no other application's data
    echo "== host"; nproc; free -m; df -h / | tail -1; uptime
    echo "== containers"; docker ps -a --format '{{.Names}}\t{{.Status}}' | sort
    echo "== memory per container"; docker stats --no-stream --format '{{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}' | sort
    echo "== networks"; docker network ls --format '{{.Name}}' | sort | tr '\n' ' '; echo
    echo "== databases (size)"; docker exec central-postgres psql -U supabase_admin -d postgres -Atc \
      "select datname, pg_size_pretty(pg_database_size(datname)) from pg_database where not datistemplate order by 1"
    echo "== postgres"; docker exec central-postgres psql -U supabase_admin -d postgres -Atc "select version()"
    echo "== caddy"; docker exec central-caddy caddy version; ls /srv/central/compose/caddy-sites/
    docker exec central-caddy caddy list-modules 2>/dev/null | grep -c rate_limit | sed 's/^/rate_limit module: /'
    echo "== platform"; ls /srv/central/apps; ls /srv/central/scripts | tr '\n' ' '; echo
    echo "== backups"; ls -la /srv/central/backups 2>/dev/null | tail -8; [ -f /srv/central/backup-offsite.env ] && echo "off-site: configured" || echo "off-site: not configured"
    grep -h -v '^#' /etc/cron.d/central* 2>/dev/null | grep . || true
    echo "== firewall"; ufw status 2>/dev/null | head -8 || true
    ;;
  logs)
    case "${2:-}" in api|web) c="myfood-$2";; auth|storage) c="myfood-$2";; realtime) c="myfood.realtime";; *) die "logs {api|web|auth|storage|realtime} [lines]";; esac
    docker logs --tail "${3:-200}" "$c" 2>&1 ;;
  set-secret)   # value on stdin, never on the command line
    n="${2:-}"; case "$SECRET_NAMES" in *" $n "*) ;; *) die "set-secret one of:$SECRET_NAMES";; esac
    v="$(tr -d '\r\n')"; [ -n "$v" ] || die "empty value"; printf '%s' "$v" > "$SEC/$n"; chmod 600 "$SEC/$n"; echo "$n stored (root only)" ;;
  deploy)       # deploy <full commit on main> --host H [--host H] [--staging] [--restore <file in /srv/myfood/incoming>]
    sha="${2:-}"; [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || die "deploy needs a full 40-character commit"; shift 2
    args=(); hosts=0; restore=""
    while [ $# -gt 0 ]; do case "$1" in
      --host) case "$ALLOWED_HOSTS" in *" ${2:-x} "*) ;; *) die "host not allowed: ${2:-}";; esac; args+=(--web-host "$2"); hosts=1; shift 2;;
      --staging) args+=(--staging); shift;;
      --restore) f="$HOME_D/incoming/$(basename "${2:-}")"; if [ ! -f "$f" ] || [ -L "$f" ]; then die "no such upload: ${2:-}"; fi; restore="$f"; shift 2;;
      *) die "unknown option $1";; esac; done
    [ "$hosts" = 1 ] || die "at least one --host"
    [ -d "$SRC/.git" ] || git_ clone -q "$REPO_URL" "$SRC"
    cd "$SRC"; git_ fetch -q origin main
    git_ merge-base --is-ancestor "$sha" origin/main || die "$sha is not on main"
    git_ -c advice.detachedHead=false checkout -q --force "$sha"; echo "code at $(git_ rev-parse --short HEAD)"
    for n in R2_BUCKET R2_ENDPOINT R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_REGION; do
      if [ -f "$SEC/$n" ]; then export "MYFOOD_$n=$(cat "$SEC/$n")"; fi; done
    if [ -f "$SEC/PIN_PEPPER" ]; then args+=(--pin-pepper-file "$SEC/PIN_PEPPER"); fi
    if [ -n "$restore" ]; then
      for x in "" .sha256 .fingerprint.json; do if [ ! -f "$restore$x" ] || [ -L "$restore$x" ]; then die "missing $restore$x"; fi; done
      mkdir -p "$STATE/restore"; for x in "" .sha256 .fingerprint.json; do install -m 600 "$restore$x" "$STATE/restore/"; done
      args+=(--restore "$STATE/restore/$(basename "$restore")")
    fi
    exec "$SRC/migration-package/deploy.sh" --realtime "${args[@]}" ;;
  backup)       # dump of MY FOOD's database only, checksummed, readable by myfood-deploy for checking
    f="$HOME_D/backups/myfood-$(date -u +%Y%m%dT%H%M%SZ).dump"
    docker exec central-postgres pg_dump -U supabase_admin -d myfood -Fc > "$f"
    sha256sum "$f" | awk '{print $1}' > "$f.sha256"; chgrp myfood-deploy "$f" "$f.sha256"; chmod 640 "$f" "$f.sha256"
    ls -la "$f"; cat "$f.sha256" ;;
  stop|start)   # MY FOOD's own containers only
    for c in $(ours); do docker "$1" "$c" >/dev/null; echo "$1 $c"; done ;;
  *) echo "usage: myfoodctl {status|audit|logs|set-secret|deploy|backup|stop|start}"; exit 2 ;;
esac
WRAPPER
chown root:root "$WRAP"; chmod 0755 "$WRAP"
ok "installed $WRAP (root-owned, not writable by $USER_N)"

head_ "sudoers"
TMPS="$(mktemp)"
printf '%s ALL=(root) NOPASSWD: %s\nDefaults:%s !requiretty\n' "$USER_N" "$WRAP" "$USER_N" > "$TMPS"; chmod 0440 "$TMPS"
if visudo -cf "$TMPS" >/dev/null 2>&1; then install -m 0440 -o root -g root "$TMPS" "$SUDOF"; rm -f "$TMPS"; ok "validated and installed $SUDOF (one command only)"
else rm -f "$TMPS"; no "sudoers drop-in did not validate -- NOT installed, sudo untouched"; exit 4; fi

head_ "Verification"
ssh-keygen -lf "$AK" | sed 's/^/  key:   /'
sudo -l -U "$USER_N" | sed -n '/may run/,$p' | sed 's/^/  sudo:  /'
id "$USER_N" | sed 's/^/  id:    /'
note "expected key fingerprint: SHA256:FKav4bvBqdiQWYyoqs1AQhV4cxEA4p1TFQCMzA0V+a8"
head_ "Done -- nothing else on this server was changed"
