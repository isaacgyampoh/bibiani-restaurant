#!/usr/bin/env python3
"""
Proves the server holds exactly the rows copy-columns.py loaded: for every table in digest.json, the
server's rows (the same columns, read back with COPY in the text format pg_dump writes, under the
session settings pg_dump uses) must have the same count and the same SHA-256 of sorted lines.

  copy-verify.py digest.json psql-command...      e.g.  docker exec -i central-postgres psql -U supabase_admin -d myfood

Exit 1 on any difference. Prints one line per table that differs, and a summary.
"""
import hashlib
import json
import subprocess
import sys

digest = json.load(open(sys.argv[1]))
psql = sys.argv[2:]
SETTINGS = "set timezone='UTC'; set datestyle='ISO, YMD'; set intervalstyle='postgres'; set extra_float_digits=3; set bytea_output='hex';"
bad = 0
rows = 0
for table, d in sorted(digest.items()):
    schema, name = table.split(".", 1)
    cols = ", ".join(f'"{c}"' for c in d["columns"])
    sql = f'{SETTINGS} copy (select {cols} from "{schema}"."{name}") to stdout;'
    res = subprocess.run(psql + ["-qAtX", "-v", "ON_ERROR_STOP=1"], input=sql.encode(), capture_output=True)
    if res.returncode:
        print(f"DIFFERENT {table}: could not read back: {res.stderr.decode().strip()[:200]}")
        bad += 1
        continue
    lines = res.stdout.decode().split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    h = hashlib.sha256()
    for ln in sorted(lines):
        h.update(ln.encode() + b"\n")
    if len(lines) != d["rows"] or h.hexdigest() != d["sha256"]:
        print(f"DIFFERENT {table}: server {len(lines)} row(s), backup {d['rows']}; content {'same' if h.hexdigest() == d['sha256'] else 'differs'}")
        bad += 1
    rows += len(lines)
print(f"{'VERIFIED' if not bad else 'NOT VERIFIED'}: {len(digest) - bad} of {len(digest)} tables, {rows} rows identical to the backup (column by column, as loaded)")
sys.exit(1 if bad else 0)
