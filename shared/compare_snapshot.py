#!/usr/bin/env python3
"""Compare the desktop snapshot (library.json) with scan.py output (JSON lines).
Usage: compare_snapshot.py <library.json> <scan-output.jsonl>   (exit 1 on any difference)"""
import json, sys

FIELDS = ["title", "artist", "album", "folder", "duration", "lyrics"]

def norm(field, v):
    if field == "duration":
        return int(v) if v is not None else 0
    return v

def main():
    if len(sys.argv) != 3:
        print(__doc__); return 2
    snap = json.load(open(sys.argv[1], encoding="utf-8"))
    a = {}
    for t in snap["tracks"]:
        p = t.get("remotePath")
        if p is not None:
            a[p] = {f: norm(f, t.get(f)) for f in FIELDS}
    b = {}
    for line in open(sys.argv[2], encoding="utf-8"):
        line = line.strip()
        if not line: continue
        o = json.loads(line)
        b[o["p"]] = {f: norm(f, o.get(f)) for f in FIELDS}
    only_a = sorted(set(a) - set(b)); only_b = sorted(set(b) - set(a))
    common = sorted(set(a) & set(b))
    mism = []
    for p in common:
        for f in FIELDS:
            if a[p][f] != b[p][f]:
                mism.append((p, f, a[p][f], b[p][f]))
    print(f"snapshot remote tracks: {len(a)}\nscan output tracks:     {len(b)}\ncommon paths:           {len(common)}")
    print(f"field mismatches:       {len(mism)} (paths affected: {len({m[0] for m in mism})})")
    print(f"only in snapshot:       {len(only_a)}\nonly in scan:           {len(only_b)}")
    for m in mism[:200]:
        print(f"MISMATCH {m[0]} [{m[1]}] snapshot={m[2]!r} scan={m[3]!r}")
    if len(mism) > 200: print(f"... {len(mism)-200} more mismatches")
    for p in only_a[:200]: print("ONLY-SNAPSHOT", p)
    for p in only_b[:200]: print("ONLY-SCAN", p)
    return 1 if (mism or only_a or only_b) else 0

sys.exit(main())
