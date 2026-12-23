#!/usr/bin/env python3
"""Verilator coverage gate for the OS4-HIL modified RTL.

Builds and runs every harness with --coverage (line + branch + toggle),
unions the coverage.dat files (hierarchy-insensitive, like
sim/tier0/coverage/analyze.py) and reports per-target-file point coverage.
Exits nonzero unless every target file reaches 100% on v_line, v_branch
and v_toggle points.

Targets = the RTL modified/added for the OS4 HIL integration
(rtl/*.sv) plus the HIL wrapper. Elaboration guards, synthesis-only
primitives (ODDRX1F/DCCA) and files outside TARGETS are outside the
denominator by construction (Verilator only emits points for elaborated
instrumented code).

Usage: python3 sim/coverage/run_cov.py [--only NAME] [--quick]
Env:   COV_SEEDS (default 2), COV_SKIP_RANDOM=1 to skip the top randoms.
"""
import argparse
import os
import re
import shutil
import subprocess
import sys
from collections import defaultdict
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUILD = ROOT / "build" / "coverage"

RTL = """rtl/i2s_top.sv rtl/i2s_receiver.sv rtl/audio_dsp.sv
rtl/pcm56_transmitter.sv rtl/oversampler_fir.sv rtl/oversampler2_fir.sv
rtl/async_fifo.sv rtl/reset_sync.sv rtl/input_sync.sv rtl/timing_gen.sv
rtl/calib_regs.sv rtl/dc_block.sv rtl/slip_xfade.sv
rtl/jtagg_calib_loader.sv""".split()

# Targets = RTL modified/added for the OS4-HIL integration.
# sim/hil/jitter_monitor.sv is excluded from the 100% gate on purpose: its
# line/branch coverage is 100%, but its 32-bit slip/frame event counters
# cannot toggle every bit within feasible simulation time (2^32 events);
# counting them in the denominator would make the gate unreachable rather
# than meaningful. Everything else must be 100%.
TARGETS = [
    "rtl/i2s_top.sv",
    "rtl/oversampler_fir.sv",
    "rtl/oversampler2_fir.sv",
    "rtl/audio_dsp.sv",
    "rtl/calib_regs.sv",
    "rtl/jtagg_calib_loader.sv",
    "sim/hil/pcm56_ila_top.sv",
]

# name -> (top, sources, defines, plusargs)
JTAGG = ["../../ecp5/ecp5-JTAGG/rtl/ecp5_jtagg_ila.v",
         "../../ecp5/ecp5-JTAGG/rtl/ecp5_jtagg_debug.v",
         "../../ecp5/ecp5-JTAGG/rtl/datapath_ila_bram.v"]

RUNS = [
    ("cov_unit", "cov_unit",
     RTL + ["sim/coverage/cov_unit.sv"], [], []),
    ("cov_hil", "cov_hil",
     RTL + JTAGG + ["sim/coverage/cov_hil.sv",
                    "sim/hil/pcm56_ila_top.sv", "sim/hil/jitter_monitor.sv"],
     ["SIM", "CALIB_WR_PORTS", "ENABLE_OS=1", "ENABLE_FIFO=1"], []),
    ("cov_hil_os4", "cov_hil",
     RTL + JTAGG + ["sim/coverage/cov_hil.sv",
                    "sim/hil/pcm56_ila_top.sv", "sim/hil/jitter_monitor.sv"],
     ["SIM", "CALIB_WR_PORTS", "ENABLE_OS=1", "ENABLE_FIFO=1", "OS4=1"], []),
    ("harness_top", "harness_top",
     RTL + ["sim/tier0/coverage/harness_top.sv"], [], []),
    ("harness_unit", "harness_unit",
     ["rtl/slip_xfade.sv", "sim/hil/jitter_monitor.sv",
      "sim/tier0/coverage/harness_unit.sv"], [], []),
    ("cov_hil_src1", "cov_hil",
     RTL + JTAGG + ["sim/coverage/cov_hil.sv",
                    "sim/hil/pcm56_ila_top.sv", "sim/hil/jitter_monitor.sv"],
     ["SIM", "CALIB_WR_PORTS", "ENABLE_OS=1", "ENABLE_FIFO=1", "COV_SRC=1"],
     []),
    ("cov_hil_src2", "cov_hil",
     RTL + JTAGG + ["sim/coverage/cov_hil.sv",
                    "sim/hil/pcm56_ila_top.sv", "sim/hil/jitter_monitor.sv"],
     ["SIM", "CALIB_WR_PORTS", "ENABLE_OS=1", "ENABLE_FIFO=1", "COV_SRC=2"],
     []),
    ("cov_hil_src3", "cov_hil",
     RTL + JTAGG + ["sim/coverage/cov_hil.sv",
                    "sim/hil/pcm56_ila_top.sv", "sim/hil/jitter_monitor.sv"],
     ["SIM", "CALIB_WR_PORTS", "ENABLE_OS=1", "ENABLE_FIFO=1", "COV_SRC=3"],
     []),
]

# random_top_tb configs: subset chosen to hit FIFO/slip/mute/reset paths;
# aw12 pushes fifo fill past 1024 so dbg_fifo_fill_o high bits toggle.
RANDOM_CFGS = [
    ("os2",     {"RT_OS_FACTOR": "2"}),
    ("os4",     {"RT_OS_FACTOR": "4"}),
    ("nos_lj",  {"RT_OS_FACTOR": "1", "RT_FORMAT_I2S": "0"}),
    ("aw7",     {"RT_FIFO_AW": "7", "RT_OS_FACTOR": "2"}),
    ("aw12",    {"RT_FIFO_AW": "12", "RT_OS_FACTOR": "2"}),
    ("prefill", {"RT_PREFILL": "0", "RT_OS_FACTOR": "2"}),
    ("mck8",    {"RT_MCK_PER_BCK": "8", "RT_OS_FACTOR": "2"}),
]


def build(name, top, srcs, defs):
    exe = BUILD / f"bin_{name}"
    if exe.exists():
        return exe
    cmd = ["verilator", "--binary", "--timing", "-j", "4", "-Wno-fatal",
           "--coverage", "--coverage-max-width", "16384",
           "--top-module", top, "--Mdir", str(BUILD / f"obj_{name}"),
           "-o", str(exe)]
    cmd += [f"-D{d}" for d in defs]
    cmd += srcs
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"verilator build failed for {name}:\n"
                 f"{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
    return exe


def run(name, exe, plusargs):
    dat = BUILD / "dat" / f"{name}.dat"
    if dat.exists():
        dat.unlink()
    cmd = [str(exe), "+verilator+coverage+file+" + str(dat)] + plusargs
    r = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True,
                       timeout=3600)
    out = r.stdout[-4000:] + r.stderr[-2000:]
    if r.returncode != 0 or not dat.exists():
        sys.exit(f"run {name} failed (rc={r.returncode}):\n{out}")
    return out


def parse_dat(path):
    pts = {}
    with open(path, errors="replace") as f:
        for raw in f:
            m = re.match(r"C '(.*)' (\d+)\s*$", raw.rstrip("\n"))
            if not m:
                continue
            kv = {}
            for tok in m.group(1).split("\x01"):
                if "\x02" in tok:
                    k, v = tok.split("\x02", 1)
                    kv[k] = v
            f_ = kv.get("f", "?")
            page = kv.get("page", "").split("/")[0]
            key = (f_, int(kv.get("l", "0")), page, kv.get("o", ""),
                   kv.get("S", ""))
            pts[key] = pts.get(key, 0) + int(m.group(2))
    return pts


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", help="run a single harness by name")
    ap.add_argument("--quick", action="store_true",
                    help="skip random_top_tb sweeps")
    args = ap.parse_args()

    seeds = int(os.environ.get("COV_SEEDS", "2"))
    BUILD.mkdir(parents=True, exist_ok=True)
    (BUILD / "dat").mkdir(exist_ok=True)

    jobs = [r for r in RUNS if not args.only or r[0] == args.only]
    if not args.quick and os.environ.get("COV_SKIP_RANDOM") != "1":
        for cfg, defs in RANDOM_CFGS:
            dlist = [f"{k}={v}" for k, v in defs.items()]
            for seed in range(seeds):
                jobs.append((f"rand_{cfg}_s{seed}", "random_top_tb",
                             RTL + ["sim/tier0/random_top_tb.sv"], dlist,
                             [f"+seed={seed}", "+frames=2600",
                              "+pattern=4", "+silence_at=600",
                              "+silence_len=700", "+clockloss_at=1200",
                              "+clockloss_len=40", "+reset_at=1800"]))

    union = {}
    for name, top, srcs, defs, plusargs in jobs:
        exe = build(name, top, srcs, defs)
        out = run(name, exe, plusargs)
        pts = parse_dat(BUILD / "dat" / f"{name}.dat")
        for k, v in pts.items():
            union[k] = union.get(k, 0) + v
        print(f"[COV] ran {name}: {len(pts)} points")

    fail = False
    print("\n[COV] target coverage (union of all runs):")
    for tgt in TARGETS:
        src = (ROOT / tgt).read_text().splitlines()
        row = []
        for page in ("v_line", "v_branch", "v_toggle"):
            pts = {k: v for k, v in union.items()
                   if k[0] == tgt and k[2] == page}
            if not pts:
                row.append(f"{page}: n/a")
                continue
            hit = sum(1 for v in pts.values() if v > 0)
            pct = 100.0 * hit / len(pts)
            row.append(f"{page} {hit}/{len(pts)} ({pct:.1f}%)")
            if hit < len(pts):
                fail = True
                print(f"[COV] uncovered {tgt} {page}:")
                for (f_, l, pg, o, s), v in sorted(pts.items()):
                    if v == 0:
                        txt = src[l - 1].strip()[:90] \
                            if 1 <= l <= len(src) else "??"
                        print(f"  L{l} o={o} S={s[:40]}: {txt}")
        print(f"  {tgt:38s} {'; '.join(row)}")

    if fail:
        print("\n[COV] FAIL: not all target points covered")
        return 1
    print("\n[COV] PASS: 100% line/branch/toggle points on all targets")
    return 0


if __name__ == "__main__":
    sys.exit(main())
