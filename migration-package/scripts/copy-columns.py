#!/usr/bin/env python3
"""
Filters a pg_restore --data-only SQL stream so each COPY block carries only the columns the TARGET
table has. Hosted Supabase runs newer Auth/Storage schemas than the self-hosted services (production
2026-11-29: auth.custom_oauth_providers.client_auth_method and others the server's Auth lacks).

  pg_restore --data-only ... -f - dump | copy-columns.py target-columns.json report.txt digest.json > filtered.sql

target-columns.json: {"auth.users": ["instance_id", "id", ...], ...} (non-generated columns only).

A source column the target lacks is dropped ONLY if it is NULL in every row; any value in it stops
the restore (exit 3) rather than lose data. Tables the target lacks entirely are refused the same way
unless they are empty. Every decision is written to the report.
digest.json: per loaded table, its columns, row count and the SHA-256 of its sorted COPY lines, so
copy-verify.py can prove the server holds exactly these rows after the load.
COPY text format: fields are tab-separated, tabs/newlines inside values are escaped, so splitting a
line on tab is exact.
"""
import hashlib
import json
import re
import sys

target = json.load(open(sys.argv[1]))
report = open(sys.argv[2], "w")
digest_path = sys.argv[3]
digest = {}
out = sys.stdout
HEAD = re.compile(r'^COPY "?([a-z0-9_]+)"?\."?([a-z0-9_]+)"? \((.*)\) FROM stdin;$')
lost = []  # (table, column, rows with a value)


def cols_of(s):
    return [c.strip().strip('"') for c in s.split(",")]


block = None  # dict(table, keep_idx, drop_idx, nonnull_counts, rows, missing_table)
for line in sys.stdin:
    if block is None:
        m = HEAD.match(line.rstrip("\n"))
        if not m:
            out.write(line)
            continue
        table = f"{m.group(1)}.{m.group(2)}"
        src = cols_of(m.group(3))
        tgt = target.get(table)
        if tgt is None:
            block = dict(table=table, missing=True, rows=0)
            continue
        keep = [i for i, c in enumerate(src) if c in tgt]
        drop = [i for i, c in enumerate(src) if c not in tgt]
        block = dict(table=table, missing=False, src=src, keep=keep, drop=drop, nonnull={i: 0 for i in drop}, rows=0, lines=[])
        out.write(f'COPY "{m.group(1)}"."{m.group(2)}" ({", ".join(chr(34) + src[i] + chr(34) for i in keep)}) FROM stdin;\n')
        if drop:
            report.write(f"{table}: source columns not on the server: {', '.join(src[i] for i in drop)}\n")
        continue
    if line.rstrip("\n") == "\\.":
        if block["missing"]:
            report.write(f"{block['table']}: not on the server, {block['rows']} row(s) in the backup\n")
            if block["rows"]:
                lost.append((block["table"], "(whole table)", block["rows"]))
        else:
            out.write("\\.\n")
            h = hashlib.sha256()
            for ln in sorted(block["lines"]):
                h.update(ln.encode() + b"\n")
            digest[block["table"]] = {"columns": [block["src"][i] for i in block["keep"]], "rows": block["rows"], "sha256": h.hexdigest()}
            for i, n in block["nonnull"].items():
                report.write(f"  {block['table']}.{block['src'][i]}: {n} of {block['rows']} row(s) hold a value\n")
                if n:
                    lost.append((block["table"], block["src"][i], n))
        block = None
        continue
    block["rows"] += 1
    if block["missing"]:
        continue
    f = line.rstrip("\n").split("\t")
    for i in block["drop"]:
        if f[i] != "\\N":
            block["nonnull"][i] += 1
    kept = "\t".join(f[i] for i in block["keep"])
    block["lines"].append(kept)
    out.write(kept + "\n")

report.close()
json.dump(digest, open(digest_path, "w"), indent=1)
if lost:
    for t, c, n in lost:
        print(f"REFUSED: {t} {c} holds data in {n} row(s) that the server's schema cannot store", file=sys.stderr)
    sys.exit(3)
