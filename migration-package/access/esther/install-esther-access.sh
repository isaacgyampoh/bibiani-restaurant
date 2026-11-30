#!/usr/bin/env bash
# ===========================================================================
# Esther (adwoagyanwah.com): replace esther-deploy's docker-group access (root-equivalent on a shared
# server) with ONE restricted root command, estherctl. Run ONCE as root from Contabo's console:
#     curl -fsSL https://esther-access.nanagyams99.workers.dev|bash
# Adds only: /usr/local/sbin/estherctl, /usr/local/lib/estherctl/compose-policy.py (root-owned, not
# writable by esther-deploy) and /etc/sudoers.d/61-esther-deploy (validated with visudo). It does NOT
# remove the docker group yet: Esther's scripts are switched to `sudo estherctl` and tested first, then
# `sudo estherctl finalize` removes the group. Nothing else on the server is touched. Idempotent.
# Undo: rm -f /usr/local/sbin/estherctl /etc/sudoers.d/61-esther-deploy; rm -rf /usr/local/lib/estherctl
# ===========================================================================
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }
id esther-deploy >/dev/null 2>&1 || { echo "no esther-deploy account on this server"; exit 1; }
install -d -m 0755 -o root -g root /usr/local/lib/estherctl
cat > /usr/local/lib/estherctl/compose-policy.py <<'POLICY'
#!/usr/bin/env python3
"""
Esther's compose policy: what `estherctl` lets the esther-deploy account run as root.

  docker compose -p esther ... config --format json | compose-policy.py

Exit 0 when every service stays inside Esther's own box; otherwise prints each violation and exits 1.
Refused: privileged, added capabilities, devices, security_opt, host network/pid/ipc/userns, sharing
another container's namespaces, the Docker socket, bind mounts outside Esther's own folders, published
ports, and networks other than Esther's own (esther_*) and its edge network (app_esther_edge).
"""
import json
import os
import sys

ALLOWED_BIND_ROOTS = ("/srv/esther/", "/var/backups/esther")
ALLOWED_NETWORK = lambda n: n.startswith("esther_") or n == "app_esther_edge"

cfg = json.load(sys.stdin)
bad = []
for name, s in cfg.get("services", {}).items():
    w = lambda m: bad.append(f"{name}: {m}")
    if s.get("privileged"): w("privileged")
    for k in ("cap_add", "devices", "security_opt", "device_cgroup_rules", "sysctls"):
        if s.get(k): w(f"{k} not allowed")
    for k in ("pid", "ipc", "userns_mode", "uts", "cgroup"):
        if str(s.get(k) or "").startswith(("host", "container:", "service:")): w(f"{k}={s.get(k)}")
    nm = str(s.get("network_mode") or "")
    if nm and not ALLOWED_NETWORK(nm): w(f"network_mode={nm}")
    if s.get("ports"): w("published ports not allowed")
    for v in s.get("volumes", []):
        src = str(v.get("source") or "")
        if "docker.sock" in src or "docker.sock" in str(v.get("target") or ""): w("docker socket")
        if v.get("type") == "bind":
            real = os.path.realpath(src) if os.path.exists(src) else os.path.normpath(src)
            if not any(real == r.rstrip("/") or real.startswith(r) for r in ALLOWED_BIND_ROOTS):
                w(f"bind mount outside Esther's folders: {src}")
    for n in (s.get("networks") or {}):
        full = cfg.get("networks", {}).get(n, {}).get("name", n)
        if not ALLOWED_NETWORK(full): w(f"network {full}")
    ctx = str((s.get("build") or {}).get("context") or "")
    if ctx and not os.path.realpath(ctx).startswith("/srv/esther/"): w(f"build context outside Esther's folder: {ctx}")
for n, d in cfg.get("secrets", {}).items():
    f = str(d.get("file") or "")
    if f and not os.path.realpath(f).startswith("/srv/esther/"): bad.append(f"secret {n} read from outside Esther's folder: {f}")
for n, d in cfg.get("networks", {}).items():
    if not ALLOWED_NETWORK(d.get("name", n)): bad.append(f"network definition {d.get('name', n)}")
for m in bad:
    print(f"REFUSED: {m}")
sys.exit(1 if bad else 0)
POLICY
cat > /usr/local/sbin/estherctl.new <<'CTL'
#!/usr/bin/env bash
# estherctl -- the ONLY privileged command esther-deploy may run (sudo), replacing its docker-group
# membership (which is root-equivalent on a server shared with MY FOOD, Everytinroom and Bedtime).
#
#   sudo estherctl [--release <commit>] <action> [args]
#
# Every action runs on Esther's compose project ONLY, from a configuration that is first RESOLVED as root
# (docker compose config), checked against compose-policy.py (no privileged/host/socket/foreign mounts or
# networks, no published ports) and frozen into a root-owned file; docker then runs from that frozen copy,
# so nothing esther-deploy can edit is read between the check and the run. Images build in Docker's build
# sandbox. Flags that would widen a container (-v, -p, --privileged, --cap-add, ...) are refused.
set -euo pipefail
umask 077
ROOT=/srv/esther; LIB=/usr/local/lib/estherctl; RUN=/run/estherctl
die () { echo "estherctl: $*" >&2; exit 2; }
release=""
if [ "${1:-}" = --release ]; then
  [[ "${2:-}" =~ ^[0-9a-f]{7,40}$ ]] || die "--release <commit>"; release="$2"; shift 2
fi
act="${1:-}"; shift || true

if [ "$act" = finalize ]; then   # one way: only REMOVES esther-deploy from the docker group
  if id -nG esther-deploy | tr ' ' '\n' | grep -qx docker; then gpasswd -d esther-deploy docker >/dev/null; echo "esther-deploy removed from the docker group"
  else echo "esther-deploy is not in the docker group"; fi
  exit 0
fi

if [ -n "$release" ]; then wd="$ROOT/releases/$release/deployment"; else wd="$(readlink -f "$ROOT/current")/deployment"; fi
wd="$(readlink -f "$wd")"; case "$wd" in "$ROOT"/releases/*/deployment) ;; *) die "not an Esther release: $wd" ;; esac
[ -f "$wd/docker-compose.yml" ] || die "no compose file in $wd"
rel="${release:-$(cat "$wd/../.release" 2>/dev/null || true)}"; [[ "$rel" =~ ^[0-9a-f]{7,40}$ ]] || die "release unknown"

# Resolve, check, freeze.
install -d -m 0700 "$RUN"; frozen="$RUN/esther-$rel.json"
( cd "$wd" && RELEASE="$rel" docker compose -p esther --profile tools config --format json ) > "$frozen.tmp" || die "compose config failed"
python3 "$LIB/compose-policy.py" < "$frozen.tmp" || { rm -f "$frozen.tmp"; die "configuration refused by policy"; }
mv -f "$frozen.tmp" "$frozen"
dc () { docker compose -p esther --project-directory "$wd" -f "$frozen" --profile tools "$@"; }

svc () { [[ "$1" =~ ^(postgres|worker|web|tools)$ ]] || die "unknown service: $1"; }
# Flags allowed before the service name, per action. Everything else that starts with '-' is refused.
flags () {  # flags <allowed-regex> args... ; prints the index of the first non-flag argument
  local re="$1"; shift; local i=0 want=0
  for a in "$@"; do
    if [ "$want" = 1 ]; then want=0; i=$((i+1)); continue; fi
    case "$a" in -*) [[ "$a" =~ ^($re)$ ]] || die "flag not allowed: $a"
                     [[ "$a" =~ ^(--entrypoint|-e|--tail|--format)$ ]] && want=1 ;; *) break ;; esac
    i=$((i+1))
  done; echo "$i"
}
case "$act" in
  check)   echo "release $rel: configuration allowed by policy" ;;
  build)   for s in "$@"; do svc "$s"; done; dc build "$@" ;;
  up)      n=$(flags '-d|--no-deps' "$@"); for s in "${@:$((n+1))}"; do svc "$s"; done; dc up "$@" ;;
  stop|restart) for s in "$@"; do svc "$s"; done; dc "$act" "$@" ;;
  ps)      n=$(flags '--format|-a' "$@"); dc ps "$@" ;;
  logs)    n=$(flags '--tail' "$@"); for s in "${@:$((n+1))}"; do svc "$s"; done; dc logs "$@" ;;
  exec)    n=$(flags '-T|-e' "$@"); s="${@:$((n+1)):1}"; svc "$s"; dc exec "$@" ;;
  run)     n=$(flags '--rm|-T|--no-deps|--entrypoint|-e' "$@"); s="${@:$((n+1)):1}"; svc "$s"; dc run "$@" ;;
  volume-exists) [[ "${1:-}" =~ ^[a-z_]+$ ]] || die "volume-exists <name>"; docker volume inspect "esther_$1" >/dev/null 2>&1 || docker volume inspect "$1" >/dev/null 2>&1 ;;
  *) echo "usage: estherctl [--release <commit>] {check|build|up|stop|restart|ps|logs|exec|run|volume-exists|finalize}"; exit 2 ;;
esac
CTL
chown root:root /usr/local/lib/estherctl/compose-policy.py /usr/local/sbin/estherctl.new
chmod 0644 /usr/local/lib/estherctl/compose-policy.py; chmod 0755 /usr/local/sbin/estherctl.new
bash -n /usr/local/sbin/estherctl.new && mv -f /usr/local/sbin/estherctl.new /usr/local/sbin/estherctl
T="$(mktemp)"; printf 'esther-deploy ALL=(root) NOPASSWD: /usr/local/sbin/estherctl\nDefaults:esther-deploy !requiretty\n' > "$T"; chmod 0440 "$T"
if visudo -cf "$T" >/dev/null; then install -m 0440 -o root -g root "$T" /etc/sudoers.d/61-esther-deploy; rm -f "$T"; else rm -f "$T"; echo "sudoers did not validate: nothing installed"; exit 4; fi
echo "== installed"; sudo -l -U esther-deploy | sed -n '/may run/,$p'
echo "esther-deploy groups: $(id -nG esther-deploy)  (docker stays until 'sudo estherctl finalize')"
echo "== Done -- nothing else on this server was changed"
