#!/usr/bin/env python3
"""Parse Verilator coverage.dat, union across runs (hierarchy ignored),
report v_line and v_branch points for target files."""
import re, sys, glob, os
from collections import defaultdict

TARGETS = ["rtl/i2s_top.sv", "rtl/slip_xfade.sv", "sim/hil/jitter_monitor.sv"]
SRCROOT = os.environ.get("SRCROOT", os.path.expanduser("~/workspace/pcm56"))

def parse(path):
    pts = {}
    for raw in open(path, errors="replace"):
        m = re.match(r"C '(.*)' (\d+)\s*$", raw.rstrip("\n"))
        if not m:
            continue
        kv = {}
        for tok in m.group(1).split("\x01"):
            if "\x02" in tok:
                k, v = tok.split("\x02", 1)
                kv[k] = v
        f = kv.get("f", "?")
        if f not in TARGETS:
            continue
        page = kv.get("page", "").split("/")[0]  # v_line / v_branch / v_toggle...
        key = (f, int(kv.get("l", "0")), page, kv.get("o", ""), kv.get("S", ""))
        pts[key] = pts.get(key, 0) + int(m.group(2))
    return pts

def main():
    dats = sys.argv[1:] or sorted(glob.glob("/tmp/cov/dat/*.dat"))
    union, per_run = {}, {}
    for d in dats:
        p = parse(d)
        per_run[os.path.basename(d)] = p
        for k, v in p.items():
            union[k] = union.get(k, 0) + v
    print(f"runs={len(dats)}: {', '.join(os.path.basename(d) for d in dats)}")
    for tgt in TARGETS:
        src = open(os.path.join(SRCROOT, tgt)).read().splitlines()
        print(f"\n== {tgt} (src {len(src)} lines)")
        for page in ("v_line", "v_branch"):
            pts = {k: v for k, v in union.items() if k[0] == tgt and k[2] == page}
            if not pts:
                continue
            hit = sum(1 for v in pts.values() if v > 0)
            lines = defaultdict(list)
            for (f, l, pg, o, s), v in pts.items():
                lines[l].append(v)
            hit_lines = sum(1 for vs in lines.values() if any(v > 0 for v in vs))
            print(f"[{page}] points {hit}/{len(pts)} = {100*hit/len(pts):.2f}%"
                  f" | distinct lines any-hit {hit_lines}/{len(lines)}"
                  f" = {100*hit_lines/len(lines):.2f}%")
            unc = sorted((l, o, s) for (f, l, pg, o, s), v in pts.items() if v == 0)
            print(f"  uncovered points ({len(unc)}):")
            for l, o, s in unc:
                txt = src[l-1].strip()[:100] if 1 <= l <= len(src) else "??"
                print(f"    L{l} {o} span={s}: {txt}")
    print("\n== per-run target points (line+branch hit/total in that build)")
    for name, p in per_run.items():
        row = []
        for tgt in TARGETS:
            pts = [v for (f, l, pg, o, s), v in p.items() if f == tgt]
            if pts:
                row.append(f"{tgt.split('/')[-1]} {sum(1 for v in pts if v>0)}/{len(pts)}")
        print(f"  {name}: {'; '.join(row)}")

if __name__ == "__main__":
    main()
