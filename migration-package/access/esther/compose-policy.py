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
